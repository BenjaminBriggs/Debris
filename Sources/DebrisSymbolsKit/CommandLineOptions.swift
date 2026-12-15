import Foundation

/// `debris-symbols` arguments, parsed and validated.
public struct CommandLineOptions: Equatable, Sendable {
    public var inputs: [String] = []
    /// Nil when an input is an `.xcarchive`, whose `Info.plist` supplies it
    /// (see `resolvedInputs()`).
    public var appVersion: String?
    public var buildNumber: String?
    /// Names of dSYMs (or binaries) to leave out, from `--exclude`; see
    /// `ResolvedInputs.excludableNames(of:)`.
    public var excludes: [String] = []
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
        usage: debris-symbols <MyApp.xcarchive|path.dSYM|binary> [...] \\
                   [--app-version <v>] [--build-number <b>] [--exclude <name>]... \\
                   [--output symbols.json] [--upload <base-url>] [--api-key <key>] \\
                   [--no-demangle] [--soft-fail] [--allow-insecure]

          An .xcarchive stands for every dSYM in it, and its Info.plist gives the app version
          and build number; --app-version and --build-number override those, and are required
          when no input is an archive.
          --exclude leaves out a dSYM by name (Kit, Kit.framework or Kit.framework.dSYM).
          --output without --upload shows exactly what would be sent, and sends nothing.
          The symbols key is read from $\(apiKeyVariable); --api-key is the fallback.
          --upload requires https unless the host is localhost or --allow-insecure is given.
          --soft-fail turns every failure into a warning and exit status 0.

        To read a crash on this machine instead, uploading nothing:
               debris-symbols symbolicate <crash.json> <MyApp.xcarchive>   (see --help there)
        """

    public struct UsageError: Error, CustomStringConvertible {
        public let description: String
    }

    public static func parse(_ arguments: [String], environment: [String: String]) throws -> CommandLineOptions {
        var options = CommandLineOptions()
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
            case "--app-version": options.appVersion = try value(for: argument)
            case "--build-number": options.buildNumber = try value(for: argument)
            case "--exclude": options.excludes.append(try value(for: argument))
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
        // An archive's Info.plist can stand in for either flag;
        // resolvedInputs() reads it.
        if options.inputs.contains(where: XcodeArchive.isArchive) == false {
            for (flag, value) in [("--app-version", options.appVersion), ("--build-number", options.buildNumber)] {
                guard value != nil else {
                    throw UsageError(description: "\(flag) is required unless an input is an .xcarchive")
                }
            }
        }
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
