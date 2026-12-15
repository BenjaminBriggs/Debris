import Foundation
import Testing

@testable import DebrisSymbolsKit

/// The crash page's raw diagnostic JSON for the published contract's
/// fixtures: the first diagnostic of `Spec/fixtures/reports/<name>.json`.
private func specDiagnostic(_ name: String) throws -> Data {
    let fixture = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // DebrisSymbolsKitTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // the repository
        .appending(path: "Spec/fixtures/reports/\(name).json")
    let body = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: fixture)) as? [String: Any])
    let reports = try #require(body["reports"] as? [[String: Any]])
    let diagnostics = try #require(reports.first?["diagnostics"] as? [[String: Any]])
    return try JSONSerialization.data(withJSONObject: try #require(diagnostics.first))
}

private let demoApp = "8EA6FE07-CD91-3D42-BB7A-4E3832AA9E5A"
private let kernel = "1C2D3E4F-5A6B-3C7D-8E9F-0A1B2C3D4E5F"

/// A crash in DemoApp: the faulting frame at 0x7b, called from 0x1c8 (a
/// return address), called from a system library with no dSYM.
private let crashJSON = """
    {"kind": "crash", "callStackTree": {"callStackPerThread": true,
      "binaryInfo": {"\(demoApp)": {"name": "DemoApp"}, "\(kernel)": {"name": "libsystem_kernel.dylib"}},
      "threads": [
        {"threadAttributed": true, "frames": [
          {"depth": 0, "binaryUUID": "\(demoApp)", "offsetIntoBinaryTextSegment": 123},
          {"depth": 1, "binaryUUID": "\(demoApp)", "offsetIntoBinaryTextSegment": 456},
          {"depth": 2, "binaryUUID": "\(kernel)", "offsetIntoBinaryTextSegment": 4624}]},
        {"frames": [{"depth": 0, "binaryUUID": "\(demoApp)", "offsetIntoBinaryTextSegment": 0}]}
      ]}}
    """

private let textSegment = """
    Load command 1
          cmd LC_SEGMENT_64
      cmdsize 552
      segname __TEXT
       vmaddr 0x0000000100000000
    """

private let demoAppSlice = DWARFSlice(path: "/build/DemoApp.app.dSYM/Contents/Resources/DWARF/DemoApp", arch: "arm64")

@Suite struct CrashStacksTests {
    @Test func readsTheCrashPagesRawDiagnosticJSON() throws {
        let stacks = try CrashStacks.decode(try specDiagnostic("crash"))
        #expect(stacks.allReturnAddresses == false)

        let threads = stacks.threads
        #expect(threads.map(\.title) == ["Thread 0 (attributed)", "Thread 1"])
        #expect(threads[0].frames.map(\.depth) == [0, 1, 2, 3])
        #expect(threads[0].frames[1].binaryName == "DemoApp")
        #expect(threads[0].frames[1].binaryUUID == demoApp)
    }

    @Test func aNonFatalsFramesAreAllReturnAddresses() throws {
        let stacks = try CrashStacks.decode(try specDiagnostic("non-fatal"))
        #expect(stacks.allReturnAddresses)
        let root = try #require(stacks.threads.first?.frames.first)
        #expect(root.offset == 70_000)
        #expect(root.lookupOffset == 69_999)
    }

    @Test func aCrashLooksUpReturnAddressesOneByteBack() throws {
        let frames = try CrashStacks.decode(Data(crashJSON.utf8)).threads.flatMap(\.frames)
        #expect(frames.map(\.offset) == [123, 456, 4624, 0])
        // The root is the faulting address; below it, return addresses. A
        // zero offset can't go back.
        #expect(frames.map(\.lookupOffset) == [123, 455, 4623, 0])
    }

    @Test func aBareCallStackTreeIsReadToo() throws {
        let object = try #require(try JSONSerialization.jsonObject(with: Data(crashJSON.utf8)) as? [String: Any])
        let tree = try JSONSerialization.data(withJSONObject: try #require(object["callStackTree"]))
        let stacks = try CrashStacks.decode(tree)
        #expect(stacks.allReturnAddresses == false)
        #expect(stacks.threads.count == 2)
    }

    @Test(arguments: ["not json", "[1, 2]", #"{"reports": []}"#, #"{"kind": "crash"}"#])
    func anythingElseIsRefused(json: String) {
        #expect(throws: ExtractionError.self) {
            try CrashStacks.decode(Data(json.utf8))
        }
    }
}

@Suite struct LocalSymbolicatorTests {
    private func runner(atos: @escaping @Sendable ([String], [String]) -> String, calls: Recorder? = nil)
        -> FakeToolRunner
    {
        FakeToolRunner { tool, arguments, stdin in
            calls?.append(([tool] + arguments).joined(separator: " "))
            switch tool {
            case "otool": return textSegment
            case "atos":
                var lines = (stdin ?? "").components(separatedBy: "\n")
                if lines.last == "" { lines.removeLast() }
                return atos(arguments, lines)
            default: throw ToolError(tool: tool, detail: "unexpected tool")
            }
        }
    }

    @Test func namesFramesWithOneAtosRunPerBinary() throws {
        let calls = Recorder()
        let addresses = Recorder()
        let stacks = try CrashStacks.decode(Data(crashJSON.utf8))
        let index = DSYMIndex(slices: [demoApp: demoAppSlice])
        let symbolicator = LocalSymbolicator(
            runner: runner(
                atos: { _, lines in
                    lines.forEach(addresses.append)
                    return [
                        "_mh_execute_header (in DemoApp)",
                        "crashy() (in DemoApp) (ContentView.swift:12)",
                        "0x00000001000001c7 (in DemoApp)",
                    ].joined(separator: "\n") + "\n"
                }, calls: calls),
            warn: { _ in })

        let names = try symbolicator.names(for: stacks, index: index)

        // Only DemoApp has a dSYM; its three distinct lookups go to atos at
        // __TEXT + offset, sorted, against the __TEXT address.
        #expect(calls.values == [
            "otool -l -arch arm64 \(demoAppSlice.path)",
            "atos -o \(demoAppSlice.path) -arch arm64 -l 0x100000000",
        ])
        #expect(addresses.values == ["0x100000000", "0x10000007b", "0x1000001c7"])
        #expect(names == [
            LocalSymbolicator.Key(binaryUUID: demoApp, lookupOffset: 0): "_mh_execute_header",
            LocalSymbolicator.Key(binaryUUID: demoApp, lookupOffset: 123): "crashy() (ContentView.swift:12)",
        ])

        #expect(LocalSymbolicator.format(stacks, names: names) == """
            Thread 0 (attributed)
              DemoApp + 0x7b  crashy() (ContentView.swift:12)
                DemoApp + 0x1c8
                  libsystem_kernel.dylib + 0x1210

            Thread 1
              DemoApp + 0x0  _mh_execute_header

            """)
    }

    @Test func atosOutputThatDoesntLineUpNamesNothing() throws {
        let warnings = Recorder()
        let stacks = try CrashStacks.decode(Data(crashJSON.utf8))
        let symbolicator = LocalSymbolicator(
            runner: runner(atos: { _, _ in "crashy() (in DemoApp)\n" }),
            warn: { warnings.append($0) })

        let names = try symbolicator.names(for: stacks, index: DSYMIndex(slices: [demoApp: demoAppSlice]))
        #expect(names.isEmpty)
        #expect(warnings.values.first?.contains("1 lines for 3 addresses") == true)
    }

    @Test func noMatchingDSYMRunsNoTools() throws {
        let calls = Recorder()
        let stacks = try CrashStacks.decode(Data(crashJSON.utf8))
        let other = DSYMIndex(slices: ["11111111-2222-3333-4444-555555555555": demoAppSlice])
        let names = try LocalSymbolicator(runner: runner(atos: { _, _ in "" }, calls: calls), warn: { _ in })
            .names(for: stacks, index: other)
        #expect(names.isEmpty)
        #expect(calls.values.isEmpty)
        // Same binary name, other UUID: the dSYMs are from another build.
        #expect(LocalSymbolicator.otherBuilds(in: stacks, index: other) == ["DemoApp (\(demoApp))"])
        #expect(LocalSymbolicator.otherBuilds(in: stacks, index: DSYMIndex(slices: [demoApp: demoAppSlice])).isEmpty)
    }

    @Test(arguments: [
        ("fixtureHelper (in Fixture) (fixture.c:4)", "fixtureHelper (fixture.c:4)"),
        ("fixtureHelper (in Fixture) + 8", "fixtureHelper + 8"),
        ("0x0000000100009999 (in Fixture)", nil),
        ("0x100009999", nil),
        ("", nil),
    ] as [(String, String?)])
    func atosLinesBecomeNames(line: String, name: String?) {
        #expect(LocalSymbolicator.name(fromAtos: line, binaryName: "Fixture") == name)
    }

    @Test func theIndexReadsEverySliceOfAnArchivesDSYMs() throws {
        let root = FileManager.default.temporaryDirectory
            .appending(component: "debris-symbolicate-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = root.appending(component: "MyApp.xcarchive")
        let dwarf = archive.appending(component: "dSYMs/MyApp.app.dSYM/Contents/Resources/DWARF")
        try FileManager.default.createDirectory(at: dwarf, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: dwarf.appending(component: "MyApp").path, contents: Data())

        let dwarfdump = try Fixture.text("dwarfdump-two-slices")
        let index = try DSYMIndex(
            inputs: [archive.path],
            runner: FakeToolRunner { tool, _, _ in
                guard tool == "dwarfdump" else { throw ToolError(tool: tool, detail: "unexpected tool") }
                return dwarfdump
            })

        #expect(index.slices.mapValues(\.arch) == [
            "9F0DA0DE-3C7B-3E4F-8F6E-0102030405AB": "arm64",
            "1A2B3C4D-5E6F-3A4B-8C9D-0E1F20304050": "x86_64",
        ])
        // The DWARF file inside the archive's dSYM (the temporary directory
        // may come back through /private).
        #expect(index.slices.values.allSatisfy {
            $0.path.hasSuffix("/MyApp.xcarchive/dSYMs/MyApp.app.dSYM/Contents/Resources/DWARF/MyApp")
                && $0.name == "MyApp"
        })
    }
}

@Suite struct SymbolicateOptionsTests {
    @Test func takesTheCrashThenTheDSYMs() throws {
        let options = try SymbolicateOptions.parse(["crash.json", "MyApp.xcarchive", "Kit.framework.dSYM"])
        #expect(options == SymbolicateOptions(crashPath: "crash.json", dSYMInputs: ["MyApp.xcarchive", "Kit.framework.dSYM"]))
        #expect(try SymbolicateOptions.parse(["-", "MyApp.xcarchive"]).crashPath == "-")
    }

    @Test(arguments: [[], ["crash.json"], ["crash.json", "MyApp.xcarchive", "--upload"]])
    func usageErrors(arguments: [String]) {
        #expect(throws: CommandLineOptions.UsageError.self) {
            try SymbolicateOptions.parse(arguments)
        }
    }
}
