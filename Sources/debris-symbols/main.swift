import Foundation

#if os(macOS)
import DebrisSymbolsKit

let arguments = Array(CommandLine.arguments.dropFirst())
// Known before parsing, so --soft-fail covers usage errors too (a build
// machine without the key in its environment).
let softFail = arguments.contains("--soft-fail")

func warn(_ message: String) {
    // stdout is buffered when piped, as in CI logs; flush it so a warning
    // lands after the lines printed before it.
    fflush(stdout)
    FileHandle.standardError.write(Data("warning: \(message)\n".utf8))
}

func fail(_ message: String) -> Never {
    if softFail {
        warn("debris-symbols: \(message) (--soft-fail: not failing the build)")
        exit(0)
    }
    fflush(stdout)
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
    exit(1)
}

if arguments.contains("--help") || arguments.contains("-h") {
    print(CommandLineOptions.usage)
    exit(0)
}

let options: CommandLineOptions
do {
    options = try CommandLineOptions.parse(arguments, environment: ProcessInfo.processInfo.environment)
} catch {
    fail("\(error)\n\(CommandLineOptions.usage)")
}

do {
    let inputs = try options.resolvedInputs()
    for archive in inputs.archives {
        print("\(archive.path): \(archive.dSYMPaths.count) dSYM(s)")
    }
    for path in inputs.excluded {
        print("excluded \(path)")
    }
    for name in inputs.unmatchedExcludes {
        warn("--exclude \(name) matched no input")
    }
    print("app version \(inputs.appVersion), build \(inputs.buildNumber)")

    let extractor = SymbolExtractor(runner: ProcessToolRunner())
    let payload = try extractor.extract(
        inputPaths: inputs.paths,
        appVersion: inputs.appVersion,
        buildNumber: inputs.buildNumber,
        demangle: options.demangle
    )

    if let outputPath = options.outputPath {
        try SymbolUploadPayload.encoder().encode(payload).write(to: URL(fileURLWithPath: outputPath))
        print("wrote \(payload.symbolMaps.count) symbol map(s) to \(outputPath)")
    }
    if let uploadBase = options.uploadBase, let apiKey = options.apiKey {
        let requests = try SymbolUploadPlanner.requests(for: payload)
        for (index, request) in requests.enumerated() {
            let result = try await Uploader.upload(request, to: uploadBase, apiKey: apiKey)
            print("""
                uploaded \(request.symbolMaps.count) symbol map(s) \
                (request \(index + 1)/\(requests.count)): \
                \(result.accepted) new, \(result.updated) replaced
                """)
            if let kept = result.kept, kept > 0 {
                warn("""
                    the server kept \(kept) existing map(s) that have more symbols than this \
                    upload — was a stripped binary passed instead of its dSYM?
                    """)
            }
        }
    }
} catch {
    fail("\(error)")
}
#else
FileHandle.standardError.write(Data("debris-symbols is only supported on macOS.\n".utf8))
exit(1)
#endif
