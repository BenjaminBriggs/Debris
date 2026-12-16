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
/// Each arch slice has its own UUID and becomes its own symbol map. dSYM
/// inputs are processed first, so when a dSYM and a binary share a UUID the
/// dSYM's full symbol table wins and the binary is skipped with a warning.
/// A binary outside a dSYM with no local text symbols is stripped and
/// rejected: its map would name every frame after the nearest export
/// (`main`). A dSYM is never stripped, so one with only exported functions
/// is complete and kept. Names over the
/// server's length cap are truncated rather than failing the upload.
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

        // dSYM-derived binaries first (stable within each group).
        let binaryPaths = try inputPaths.flatMap(resolveBinaries(at:))
        let ordered = binaryPaths.filter(Self.isInDSYM) + binaryPaths.filter { Self.isInDSYM($0) == false }

        var seenUUIDs: [UUID: String] = [:]
        var maps: [SymbolMap] = []
        for binaryPath in ordered {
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
                if let earlier = seenUUIDs[slice.uuid] {
                    warn("dropping duplicate UUID \(slice.uuid.uuidString) (\(binaryPath)); "
                        + "using \(earlier)")
                    continue
                }
                seenUUIDs[slice.uuid] = binaryPath
                maps.append(
                    try extractMap(
                        binaryPath: binaryPath, binaryName: binaryName, slice: slice
                    )
                )
            }
        }

        guard maps.isEmpty == false else {
            throw ExtractionError("no symbol maps extracted")
        }

        if demangle {
            maps = demangled(maps)
        }
        maps = Self.truncatingLongNames(maps)

        return SymbolUploadPayload(
            appVersion: appVersion, buildNumber: buildNumber, symbolMaps: maps
        )
    }

    /// The DWARF binary inside a `.dSYM` bundle, however it was named on the
    /// command line (the bundle, or the build-phase path to the DWARF file).
    static func isInDSYM(_ binaryPath: String) -> Bool {
        binaryPath.contains(".dSYM/Contents/Resources/DWARF/")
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
        // dsymutil keeps the linked binary's whole symbol table, so a dSYM
        // with no local symbols isn't stripped: its binary has only public
        // functions (a small C framework, say). Refusing it would fail an
        // archive's whole upload over one vendor dSYM.
        guard Self.isInDSYM(binaryPath) || NMParser.hasLocalTextSymbols(nmOutput) else {
            throw ExtractionError(
                "\(binaryPath) (\(slice.arch)) has no local symbols — it is stripped, and its "
                    + "map would name every frame after an exported symbol like main. "
                    + "Pass its .dSYM, or the whole .xcarchive, instead."
            )
        }
        let symbols = NMParser.parse(nmOutput, textSegmentVMAddr: vmaddr)
        guard symbols.count <= SymbolUploadLimits.maxSymbolsPerMap else {
            throw ExtractionError(
                "\(binaryName) (\(slice.arch)) has \(symbols.count) symbols, over the "
                    + "limit of \(SymbolUploadLimits.maxSymbolsPerMap) per map"
            )
        }
        return SymbolMap(
            binaryUUID: slice.uuid.uuidString,
            binaryName: binaryName,
            symbols: symbols,
            textSectionEnd: OtoolParser.textSectionEnd(otoolOutput, textSegmentVMAddr: vmaddr)
        )
    }

    /// Resolves a `.dSYM` bundle to its `Contents/Resources/DWARF/*` binaries;
    /// any other existing file is treated as a raw binary.
    private func resolveBinaries(at path: String) throws -> [String] {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: path) else {
            throw ExtractionError("no such file: \(path)")
        }
        let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
        guard trimmed.hasSuffix(".dSYM") else { return [path] }

        let dwarfDirectory = URL(fileURLWithPath: trimmed)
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
    /// invocation. A missing tool, or output that doesn't line up one name per
    /// line, falls back to mangled names — with a warning, so a broken
    /// toolchain doesn't silently degrade every upload.
    private func demangled(_ maps: [SymbolMap]) -> [SymbolMap] {
        let names = maps.flatMap { $0.symbols.map(\.name) }
        guard names.isEmpty == false else { return maps }
        let output: String
        do {
            output = try runner.run(
                "swift", ["demangle", "-simplified"],
                stdin: names.joined(separator: "\n") + "\n"
            )
        } catch {
            warn("swift demangle unavailable (\(error)); uploading mangled names")
            return maps
        }

        var lines = output.components(separatedBy: "\n")
        if lines.last == "" {
            lines.removeLast()
        }
        guard lines.count == names.count else {
            warn("swift demangle returned \(lines.count) lines for \(names.count) names; "
                + "uploading mangled names")
            return maps
        }

        var index = 0
        return maps.map { map in
            var map = map
            map.symbols = map.symbols.map { symbol in
                defer { index += 1 }
                // An empty demangling keeps the mangled name.
                let name = lines[index].isEmpty ? symbol.name : lines[index]
                return Symbol(offset: symbol.offset, name: name)
            }
            return map
        }
    }

    /// Long generic specializations demangle past the server's cap; one
    /// such name must not fail the whole upload.
    static func truncatingLongNames(_ maps: [SymbolMap]) -> [SymbolMap] {
        let limit = SymbolUploadLimits.maxSymbolNameLength
        return maps.map { map in
            var map = map
            map.symbols = map.symbols.map { symbol in
                symbol.name.count <= limit
                    ? symbol
                    : Symbol(offset: symbol.offset, name: String(symbol.name.prefix(limit - 1)) + "…")
            }
            return map
        }
    }
}
