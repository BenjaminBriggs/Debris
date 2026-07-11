import Foundation

public struct ExtractionError: Error, CustomStringConvertible {
    public let description: String

    public init(_ description: String) {
        self.description = description
    }
}

/// Orchestrates symbol-map extraction: per input binary or `.dSYM`, runs
/// `dwarfdump --uuid`, then per arch slice `otool -l` + `nm --defined-only -n`,
/// optionally piping all names through one batched `swift demangle` call.
///
/// Each arch slice has its own UUID and becomes its own symbol map. If two
/// inputs yield the same UUID (same dSYM passed twice), later ones are dropped
/// with a warning. Server caps are enforced client-side with clear errors.
public struct SymbolExtractor: Sendable {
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

    public func extract(
        inputPaths: [String],
        appVersion: String,
        buildNumber: String,
        demangle: Bool = true
    ) throws -> SymbolUploadPayload {
        guard SymbolUploadLimits.versionLength.contains(appVersion.count) else {
            throw ExtractionError("--app-version must be 1...64 characters")
        }
        guard SymbolUploadLimits.versionLength.contains(buildNumber.count) else {
            throw ExtractionError("--build-number must be 1...64 characters")
        }

        var seenUUIDs: Set<UUID> = []
        var maps: [SymbolMap] = []
        for inputPath in inputPaths {
            for binaryPath in try resolveBinaries(at: inputPath) {
                let binaryName = URL(fileURLWithPath: binaryPath).lastPathComponent
                guard SymbolUploadLimits.binaryNameLength.contains(binaryName.count) else {
                    throw ExtractionError(
                        "binary name '\(binaryName)' must be 1...256 characters"
                    )
                }

                let slices = DwarfdumpParser.parse(
                    try runner.run("dwarfdump", ["--uuid", binaryPath], stdin: nil)
                )
                guard slices.isEmpty == false else {
                    throw ExtractionError(
                        "no Mach-O UUID found in \(binaryPath) — is it a binary or dSYM?"
                    )
                }

                for slice in slices {
                    guard seenUUIDs.insert(slice.uuid).inserted else {
                        warn("dropping duplicate UUID \(slice.uuid.uuidString) (\(binaryPath))")
                        continue
                    }
                    maps.append(
                        try extractMap(
                            binaryPath: binaryPath, binaryName: binaryName, slice: slice
                        )
                    )
                }
            }
        }

        guard maps.isEmpty == false else {
            throw ExtractionError("no symbol maps extracted")
        }
        guard maps.count <= SymbolUploadLimits.maxSymbolMaps else {
            throw ExtractionError(
                "\(maps.count) symbol maps exceeds the limit of "
                    + "\(SymbolUploadLimits.maxSymbolMaps) per upload"
            )
        }

        if demangle {
            maps = demangled(maps)
        }
        try validateNames(maps)

        return SymbolUploadPayload(
            appVersion: appVersion, buildNumber: buildNumber, symbolMaps: maps
        )
    }

    private func extractMap(
        binaryPath: String, binaryName: String, slice: BinarySlice
    ) throws -> SymbolMap {
        let otoolOutput = try runner.run(
            "otool", ["-l", "-arch", slice.arch, binaryPath], stdin: nil
        )
        guard let vmaddr = OtoolParser.textSegmentVMAddr(otoolOutput) else {
            throw ExtractionError(
                "no __TEXT segment found in \(binaryPath) (\(slice.arch))"
            )
        }
        let nmOutput = try runner.run(
            "nm", ["--defined-only", "-n", "-arch", slice.arch, binaryPath], stdin: nil
        )
        let symbols = NMParser.parse(nmOutput, textSegmentVMAddr: vmaddr)
        guard symbols.count <= SymbolUploadLimits.maxSymbolsPerMap else {
            throw ExtractionError(
                "\(binaryName) (\(slice.arch)) has \(symbols.count) symbols, over the "
                    + "limit of \(SymbolUploadLimits.maxSymbolsPerMap) per map"
            )
        }
        return SymbolMap(
            binaryUUID: slice.uuid.uuidString, binaryName: binaryName, symbols: symbols
        )
    }

    /// Resolves a `.dSYM` bundle to its `Contents/Resources/DWARF/*` binaries;
    /// any other existing file is treated as a raw binary.
    private func resolveBinaries(at path: String) throws -> [String] {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: path) else {
            throw ExtractionError("no such file: \(path)")
        }
        guard path.hasSuffix(".dSYM") else { return [path] }

        let dwarfDirectory = URL(fileURLWithPath: path)
            .appendingPathComponent("Contents/Resources/DWARF")
        guard
            let contents = try? fileManager.contentsOfDirectory(
                at: dwarfDirectory, includingPropertiesForKeys: nil
            ),
            contents.isEmpty == false
        else {
            throw ExtractionError("no DWARF binaries in \(path)/Contents/Resources/DWARF")
        }
        return contents.map(\.path).sorted()
    }

    /// Pipes every symbol name through one batched `swift demangle -simplified`
    /// invocation. A missing tool (or any mismatch in output shape) falls back
    /// silently to mangled names.
    private func demangled(_ maps: [SymbolMap]) -> [SymbolMap] {
        let names = maps.flatMap { $0.symbols.map(\.name) }
        guard names.isEmpty == false else { return maps }
        guard
            let output = try? runner.run(
                "swift", ["demangle", "-simplified"],
                stdin: names.joined(separator: "\n") + "\n"
            )
        else { return maps }

        var lines = output.components(separatedBy: "\n")
        if lines.count == names.count + 1, lines.last == "" {
            lines.removeLast()
        }
        guard lines.count == names.count else { return maps }

        var index = 0
        return maps.map { map in
            var map = map
            map.symbols = map.symbols.map { symbol in
                defer { index += 1 }
                return Symbol(offset: symbol.offset, name: lines[index])
            }
            return map
        }
    }

    private func validateNames(_ maps: [SymbolMap]) throws {
        for map in maps {
            for symbol in map.symbols {
                guard symbol.name.isEmpty == false else {
                    throw ExtractionError(
                        "empty symbol name at offset \(symbol.offset) in \(map.binaryName)"
                    )
                }
                guard symbol.name.count <= SymbolUploadLimits.maxSymbolNameLength else {
                    throw ExtractionError(
                        "symbol name over \(SymbolUploadLimits.maxSymbolNameLength) "
                            + "characters in \(map.binaryName): \(symbol.name.prefix(80))…"
                    )
                }
            }
        }
    }
}
