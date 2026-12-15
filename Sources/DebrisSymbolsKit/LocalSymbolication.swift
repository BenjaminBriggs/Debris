import DebrisModels
import Foundation

// `debris-symbols symbolicate`: names a crash's frames on this machine,
// with file and line, from the build's dSYMs. Nothing is uploaded, so a
// team that keeps its symbols off the server can still read its stacks.

/// A crash's call stacks, read from the crash page's raw diagnostic JSON
/// (the wire `Diagnostic`) or from a bare `callStackTree`.
public struct CrashStacks: Sendable {
    public let tree: CallStackTree
    /// A non-fatal's captured stack holds return addresses throughout. In
    /// any other diagnostic, each thread's root frame is the faulting
    /// address and every frame below it a return address.
    public let allReturnAddresses: Bool

    public init(tree: CallStackTree, allReturnAddresses: Bool) {
        self.tree = tree
        self.allReturnAddresses = allReturnAddresses
    }

    public static func decode(_ data: Data) throws -> CrashStacks {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw ExtractionError(
                "not a crash's JSON: download it from the crash page (Download JSON), "
                    + "or copy its Raw diagnostic JSON")
        }
        let decoder = CrashReportCoding.decoder()
        do {
            if object["callStackTree"] != nil || object["kind"] != nil {
                let diagnostic = try decoder.decode(Diagnostic.self, from: data)
                return CrashStacks(tree: diagnostic.callStackTree, allReturnAddresses: diagnostic.kind == .nonFatal)
            }
            if object["threads"] != nil {
                return CrashStacks(
                    tree: try decoder.decode(CallStackTree.self, from: data), allReturnAddresses: false)
            }
        } catch {
            throw ExtractionError("the crash's JSON doesn't decode: \(error)")
        }
        throw ExtractionError(
            "the JSON has no call stacks: download it from the crash page (Download JSON), "
                + "or copy its Raw diagnostic JSON")
    }

    /// One thread's frames in display order, as the dashboard lists them.
    public struct Thread: Equatable, Sendable {
        public let title: String
        public let frames: [Frame]
    }

    public struct Frame: Equatable, Sendable {
        public let depth: Int
        /// Canonical (uppercase) UUID; nil when the frame names none.
        public let binaryUUID: String?
        public let binaryName: String?
        /// The offset into `__TEXT` the device reported.
        public let offset: UInt64?
        /// The offset to look up: one byte back for a return address, which
        /// may be the first byte of the next function when the call was the
        /// last instruction of its own (to `abort`, a Swift trap).
        public let lookupOffset: UInt64?
    }

    /// Mirrors the dashboard's `CallStackFormatter`: thread titles, a
    /// pre-order walk with depths, and the return-address rule.
    public var threads: [Thread] {
        tree.threads.enumerated().map { index, thread in
            var frames: [Frame] = []
            func walk(_ frame: CallStackTree.Frame, depth: Int) {
                let uuid = frame.binaryUUID.flatMap { UUID(uuidString: $0)?.uuidString }
                let isReturnAddress = allReturnAddresses || depth > 0
                frames.append(
                    Frame(
                        depth: depth,
                        binaryUUID: uuid,
                        binaryName: frame.binaryUUID.flatMap { tree.binaryInfo[$0]?.name },
                        offset: frame.offsetIntoBinaryTextSegment,
                        lookupOffset: frame.offsetIntoBinaryTextSegment.map {
                            isReturnAddress && $0 > 0 ? $0 - 1 : $0
                        }
                    ))
                for sub in frame.subFrames ?? [] {
                    walk(sub, depth: depth + 1)
                }
            }
            for root in thread.rootFrames {
                walk(root, depth: 0)
            }
            let title = thread.threadAttributed == true ? "Thread \(index) (attributed)" : "Thread \(index)"
            return Thread(title: title, frames: frames)
        }
    }
}

/// One architecture slice of a binary in a dSYM: what `atos` needs.
public struct DWARFSlice: Equatable, Sendable {
    /// The DWARF file inside the `.dSYM`.
    public let path: String
    public let arch: String
    /// The binary's name, which is the DWARF file's.
    public var name: String { URL(fileURLWithPath: path).lastPathComponent }
}

/// The dSYMs `symbolicate` was given, by binary UUID.
public struct DSYMIndex: Sendable {
    /// Canonical (uppercase) UUID → slice.
    public private(set) var slices: [String: DWARFSlice] = [:]

    public init(slices: [String: DWARFSlice]) {
        self.slices = slices
    }

    /// Indexes `.xcarchive`s (every dSYM in them), `.dSYM` bundles and DWARF
    /// files with `dwarfdump --uuid`.
    public init(inputs: [String], runner: any ToolRunning) throws {
        for input in inputs {
            let bundles = XcodeArchive.isArchive(input) ? try XcodeArchive(path: input).dSYMPaths : [input]
            for bundle in bundles {
                for binary in try SymbolExtractor.dwarfBinaries(at: bundle) {
                    let output = try runner.run("dwarfdump", ["--uuid", binary], stdin: nil)
                    for slice in DwarfdumpParser.parse(output) {
                        slices[slice.uuid.uuidString] = DWARFSlice(path: binary, arch: slice.arch)
                    }
                }
            }
        }
    }
}

/// Resolves frames with `atos`: one run per binary slice, its addresses on
/// stdin, against the `__TEXT` address `otool` reports, so an offset maps
/// to `vmaddr + offset` with no slide.
public struct LocalSymbolicator: Sendable {
    public struct Key: Hashable, Sendable {
        public let binaryUUID: String
        public let lookupOffset: UInt64
    }

    private let runner: any ToolRunning
    private let warn: @Sendable (String) -> Void

    public init(
        runner: any ToolRunning,
        warn: @escaping @Sendable (String) -> Void = { message in
            FileHandle.standardError.write(Data("warning: \(message)\n".utf8))
        }
    ) {
        self.runner = runner
        self.warn = warn
    }

    /// "function (File.swift:12)" for each frame `atos` could name.
    public func names(for stacks: CrashStacks, index: DSYMIndex) throws -> [Key: String] {
        var offsetsByBinary: [String: Set<UInt64>] = [:]
        for thread in stacks.threads {
            for frame in thread.frames {
                guard let uuid = frame.binaryUUID, let offset = frame.lookupOffset, index.slices[uuid] != nil
                else { continue }
                offsetsByBinary[uuid, default: []].insert(offset)
            }
        }

        var names: [Key: String] = [:]
        for (uuid, offsets) in offsetsByBinary.sorted(by: { $0.key < $1.key }) {
            guard let slice = index.slices[uuid] else { continue }
            let otool = try runner.run("otool", ["-l", "-arch", slice.arch, slice.path], stdin: nil)
            guard let vmaddr = OtoolParser.textSegmentVMAddr(otool) else {
                warn("no __TEXT segment in \(slice.path) (\(slice.arch)); leaving its frames unnamed")
                continue
            }
            var lookups: [(offset: UInt64, address: String)] = []
            for offset in offsets.sorted() {
                let (address, overflow) = vmaddr.addingReportingOverflow(offset)
                guard overflow == false else { continue }
                lookups.append((offset, "0x" + String(address, radix: 16)))
            }
            guard lookups.isEmpty == false else { continue }

            let output = try runner.run(
                "atos",
                ["-o", slice.path, "-arch", slice.arch, "-l", "0x" + String(vmaddr, radix: 16)],
                stdin: lookups.map(\.address).joined(separator: "\n") + "\n"
            )
            var lines = output.components(separatedBy: "\n")
            if lines.last == "" {
                lines.removeLast()
            }
            guard lines.count == lookups.count else {
                warn("atos returned \(lines.count) lines for \(lookups.count) addresses in \(slice.name); "
                    + "leaving its frames unnamed")
                continue
            }
            for (lookup, line) in zip(lookups, lines) {
                if let name = Self.name(fromAtos: line, binaryName: slice.name) {
                    names[Key(binaryUUID: uuid, lookupOffset: lookup.offset)] = name
                }
            }
        }
        return names
    }

    /// `fixtureHelper (in Fixture) (fixture.c:4)` → `fixtureHelper (fixture.c:4)`.
    /// atos answers an address it can't name with the address itself.
    static func name(fromAtos line: String, binaryName: String) -> String? {
        let name = line
            .replacingOccurrences(of: " (in \(binaryName))", with: "")
            .trimmingCharacters(in: .whitespaces)
        guard name.isEmpty == false, name.hasPrefix("0x") == false else { return nil }
        return name
    }

    /// The stacks as text: a title per thread, then a frame per line,
    /// indented by depth, its raw `binary + 0xoffset` followed by the name
    /// when there is one.
    public static func format(_ stacks: CrashStacks, names: [Key: String]) -> String {
        stacks.threads.map { thread in
            let lines = thread.frames.map { frame -> String in
                let offset = frame.offset.map { "0x" + String($0, radix: 16) } ?? "?"
                var line = String(repeating: "  ", count: min(frame.depth, 40) + 1)
                    + "\(frame.binaryName ?? "<unknown>") + \(offset)"
                if let uuid = frame.binaryUUID, let lookup = frame.lookupOffset,
                    let name = names[Key(binaryUUID: uuid, lookupOffset: lookup)]
                {
                    line += "  " + name
                }
                return line
            }
            return ([thread.title] + lines).joined(separator: "\n")
        }
        .joined(separator: "\n\n") + "\n"
    }

    /// Binaries the crash names that match a given dSYM by name but not by
    /// UUID: the dSYMs are from another build. "Name (crash UUID)", sorted.
    public static func otherBuilds(in stacks: CrashStacks, index: DSYMIndex) -> [String] {
        let indexedNames = Set(index.slices.values.map(\.name))
        var found: Set<String> = []
        for thread in stacks.threads {
            for frame in thread.frames {
                guard let uuid = frame.binaryUUID, let name = frame.binaryName,
                    index.slices[uuid] == nil, indexedNames.contains(name)
                else { continue }
                found.insert("\(name) (\(uuid))")
            }
        }
        return found.sorted()
    }
}

/// `debris-symbols symbolicate` arguments.
public struct SymbolicateOptions: Equatable, Sendable {
    /// A file, or `-` for stdin.
    public var crashPath: String
    public var dSYMInputs: [String]

    public static let usage = """
        usage: debris-symbols symbolicate <crash.json|-> <MyApp.xcarchive|path.dSYM> [...]

          Names a crash's frames, with file and line, from the build's dSYMs, on this
          machine: nothing is uploaded. crash.json is the crash page's Download JSON (or its
          Raw diagnostic JSON); - reads it from stdin.
        """

    public static func parse(_ arguments: [String]) throws -> SymbolicateOptions {
        var positional: [String] = []
        for argument in arguments {
            guard argument == "-" || argument.hasPrefix("-") == false else {
                throw CommandLineOptions.UsageError(description: "unknown option \(argument)")
            }
            positional.append(argument)
        }
        guard let crashPath = positional.first else {
            throw CommandLineOptions.UsageError(description: "no crash JSON")
        }
        let inputs = Array(positional.dropFirst())
        guard inputs.isEmpty == false else {
            throw CommandLineOptions.UsageError(
                description: "no dSYMs: pass the .xcarchive (or .dSYMs) of the build that crashed")
        }
        return SymbolicateOptions(crashPath: crashPath, dSYMInputs: inputs)
    }
}
