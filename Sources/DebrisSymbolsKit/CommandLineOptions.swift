import Foundation

/// `debris-symbols` arguments, parsed and validated.
public struct CommandLineOptions: Equatable, Sendable {
    public var inputs: [String] = []
    public var appVersion = ""
    public var buildNumber = ""
    public var outputPath: String?
    public var uploadBase: URL?
    public var apiKey: String?
    public var demangle = true
    /// Failures print a warning and exit 0 — for Xcode build phases, where
    /// a server blip (or a machine without the key) must not fail the build.
    public var softFail = false

    /// The environment variable the symbols key is read from first. Keys on
    /// the command line show up in `ps` on shared runners and get committed
    /// with build-phase scripts.
    public static let apiKeyVariable = "DEBRIS_SYMBOLS_KEY"

    public static let usage = """
        usage: debris-symbols <path.dSYM|binary> [...] --app-version <v> --build-number <b> \\
                   [--output symbols.json] [--upload <base-url>] [--api-key <key>] \\
                   [--no-demangle] [--soft-fail] [--allow-insecure]

          The symbols key is read from $\(apiKeyVariable); --api-key is the fallback.
          --upload requires https unless the host is localhost or --allow-insecure is given.
          --soft-fail turns every failure into a warning and exit status 0.
        """

    public struct UsageError: Error, CustomStringConvertible {
        public let description: String
    }

    public static func parse(_ arguments: [String], environment: [String: String]) throws -> CommandLineOptions {
        var options = CommandLineOptions()
        var appVersion: String?
        var buildNumber: String?
        var upload: String?
        var flagKey: String?
        var allowInsecure = false

        var iterator = arguments.makeIterator()
        func value(for option: String) throws -> String {
            guard let value = iterator.next() else {
                throw UsageError(description: "\(option) requires a value")
            }
            return value
        }
        while let argument = iterator.next() {
            switch argument {
            case "--app-version": appVersion = try value(for: argument)
            case "--build-number": buildNumber = try value(for: argument)
            case "--output": options.outputPath = try value(for: argument)
            case "--upload": upload = try value(for: argument)
            case "--api-key": flagKey = try value(for: argument)
            case "--no-demangle": options.demangle = false
            case "--soft-fail": options.softFail = true
            case "--allow-insecure": allowInsecure = true
            default:
                guard argument.hasPrefix("-") == false else {
                    throw UsageError(description: "unknown option \(argument)")
                }
                options.inputs.append(argument)
            }
        }

        guard options.inputs.isEmpty == false else { throw UsageError(description: "no inputs") }
        guard let appVersion else { throw UsageError(description: "--app-version is required") }
        guard let buildNumber else { throw UsageError(description: "--build-number is required") }
        options.appVersion = appVersion
        options.buildNumber = buildNumber
        guard options.outputPath != nil || upload != nil else {
            throw UsageError(description: "at least one of --output or --upload is required")
        }

        if let upload {
            guard let url = URL(string: upload), url.host(percentEncoded: false)?.isEmpty == false else {
                throw UsageError(description: "invalid upload URL: \(upload)")
            }
            guard isSecure(url) || allowInsecure else {
                throw UsageError(description:
                    "--upload must be https (the key and symbols would travel in cleartext); "
                        + "pass --allow-insecure to override")
            }
            options.uploadBase = url
            let environmentKey = environment[apiKeyVariable].flatMap { $0.isEmpty ? nil : $0 }
            guard let key = environmentKey ?? flagKey else {
                throw UsageError(description: "--upload needs the symbols key in $\(apiKeyVariable) (or --api-key)")
            }
            options.apiKey = key
        }
        return options
    }

    /// https, or http to localhost for a local DebrisServer.
    static func isSecure(_ url: URL) -> Bool {
        switch url.scheme?.lowercased() {
        case "https": true
        case "http": ["localhost", "127.0.0.1", "::1"].contains(url.host(percentEncoded: false) ?? "")
        default: false
        }
    }
}
