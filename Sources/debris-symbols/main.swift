import Foundation

#if os(macOS)
import DebrisSymbolsKit

let usage = """
    usage: debris-symbols <path.dSYM|binary> [...] --app-version <v> --build-number <b> \\
               [--output symbols.json] [--upload <base-url> --api-key <key>] [--no-demangle]
    """

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
    exit(1)
}

var inputs: [String] = []
var appVersion: String?
var buildNumber: String?
var outputPath: String?
var uploadBase: String?
var apiKey: String?
var demangle = true

var arguments = CommandLine.arguments.dropFirst().makeIterator()

@MainActor
func value(for option: String) -> String {
    guard let value = arguments.next() else { fail("\(option) requires a value\n\(usage)") }
    return value
}

while let argument = arguments.next() {
    switch argument {
    case "--app-version": appVersion = value(for: argument)
    case "--build-number": buildNumber = value(for: argument)
    case "--output": outputPath = value(for: argument)
    case "--upload": uploadBase = value(for: argument)
    case "--api-key": apiKey = value(for: argument)
    case "--no-demangle": demangle = false
    case "--help", "-h":
        print(usage)
        exit(0)
    default:
        if argument.hasPrefix("-") { fail("unknown option \(argument)\n\(usage)") }
        inputs.append(argument)
    }
}

guard inputs.isEmpty == false else { fail("no inputs\n\(usage)") }
guard let appVersion else { fail("--app-version is required\n\(usage)") }
guard let buildNumber else { fail("--build-number is required\n\(usage)") }
guard outputPath != nil || uploadBase != nil else {
    fail("at least one of --output or --upload is required\n\(usage)")
}
if uploadBase != nil, apiKey == nil { fail("--upload requires --api-key\n\(usage)") }

do {
    let extractor = SymbolExtractor(runner: ProcessToolRunner())
    let payload = try extractor.extract(
        inputPaths: inputs,
        appVersion: appVersion,
        buildNumber: buildNumber,
        demangle: demangle
    )

    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let body = try encoder.encode(payload)

    if let outputPath {
        try body.write(to: URL(fileURLWithPath: outputPath))
        print("wrote \(payload.symbolMaps.count) symbol map(s) to \(outputPath)")
    }
    if let uploadBase, let apiKey {
        guard let baseURL = URL(string: uploadBase) else {
            fail("invalid upload URL: \(uploadBase)")
        }
        let response = try await Uploader.upload(body, to: baseURL, apiKey: apiKey)
        guard (200..<300).contains(response.status) else {
            fail("upload failed: HTTP \(response.status) \(response.body)")
        }
        print("uploaded \(payload.symbolMaps.count) symbol map(s): \(response.body)")
    }
} catch {
    fail("\(error)")
}
#else
FileHandle.standardError.write(Data("debris-symbols is only supported on macOS.\n".utf8))
exit(1)
#endif
