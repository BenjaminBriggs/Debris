import Foundation

/// Which MetricKit diagnostic kinds Debris collects.
public struct DiagnosticCollection: OptionSet, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let crashes = DiagnosticCollection(rawValue: 1 << 0)
    public static let hangs = DiagnosticCollection(rawValue: 1 << 1)
    public static let cpuExceptions = DiagnosticCollection(rawValue: 1 << 2)
    public static let diskWriteExceptions = DiagnosticCollection(rawValue: 1 << 3)
    public static let appLaunches = DiagnosticCollection(rawValue: 1 << 4)

    public static let `default`: DiagnosticCollection = [.crashes, .hangs]

    init(kindStrings: [String]) {
        var collection: DiagnosticCollection = []
        for string in kindStrings {
            switch string {
            case "crashes": collection.insert(.crashes)
            case "hangs": collection.insert(.hangs)
            case "cpu_exceptions": collection.insert(.cpuExceptions)
            case "disk_write_exceptions": collection.insert(.diskWriteExceptions)
            case "app_launches": collection.insert(.appLaunches)
            default: break
            }
        }
        self = collection
    }
}

public struct DebrisConfiguration: Sendable {
    public var endpoint: URL
    public var apiKey: String
    public var collects: DiagnosticCollection

    public init(endpoint: URL, apiKey: String, collects: DiagnosticCollection = .default) {
        self.endpoint = endpoint
        self.apiKey = apiKey
        self.collects = collects
    }
}

public enum DebrisError: Error {
    /// DebrisConfig.plist is missing from the main bundle or malformed.
    /// Download it from the Debris dashboard (app page) and add it to the target.
    case missingOrInvalidConfiguration
}

/// Bootstrap configuration loaded from DebrisConfig.plist (Bunting pattern):
/// the dashboard generates the plist; the app bundles it; no code-side config.
struct BootstrapConfig: Codable {
    let endpointURL: String
    let apiKey: String
    let collects: [String]?

    enum CodingKeys: String, CodingKey {
        case endpointURL = "endpoint_url"
        case apiKey = "api_key"
        case collects
    }

    static func load(from bundle: Bundle = .main) throws -> BootstrapConfig {
        guard let url = bundle.url(forResource: "DebrisConfig", withExtension: "plist") else {
            throw DebrisError.missingOrInvalidConfiguration
        }
        let data = try Data(contentsOf: url)
        return try PropertyListDecoder().decode(BootstrapConfig.self, from: data)
    }

    func configuration() throws -> DebrisConfiguration {
        guard let endpoint = URL(string: endpointURL), apiKey.isEmpty == false else {
            throw DebrisError.missingOrInvalidConfiguration
        }
        return DebrisConfiguration(
            endpoint: endpoint,
            apiKey: apiKey,
            collects: collects.map(DiagnosticCollection.init(kindStrings:)) ?? .default
        )
    }
}
