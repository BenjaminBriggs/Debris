import Fluent
import Vapor

/// Validation failures for app registration, shared by the dashboard
/// create-app form and the `register-app` CLI command so both surfaces
/// present the same messages.
enum AppRegistrationError: Error, Equatable {
    case emptyName
    case emptyBundleID
    case duplicateBundleID(String)

    var message: String {
        switch self {
        case .emptyName:
            "Name must not be empty."
        case .emptyBundleID:
            "Bundle ID must not be empty."
        case .duplicateBundleID(let bundleID):
            "An app with bundle ID \(bundleID) is already registered."
        }
    }
}

/// The one code path for registering apps and rotating their ingest keys —
/// used by both the dashboard (roadmap #10) and the CLI commands.
enum AppRegistration {
    /// Trims and validates the inputs, rejects duplicate bundle IDs, and
    /// creates the app with a fresh `dbr_` API key (see `AppModel`).
    static func register(name: String, bundleID: String, on db: Database) async throws -> AppModel {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let bundleID = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.isEmpty == false else { throw AppRegistrationError.emptyName }
        guard bundleID.isEmpty == false else { throw AppRegistrationError.emptyBundleID }
        // Check-then-insert is racy; the unique index on bundle_id backstops it.
        let existing = try await AppModel.query(on: db)
            .filter(\.$bundleID == bundleID)
            .first()
        guard existing == nil else { throw AppRegistrationError.duplicateBundleID(bundleID) }

        let app = AppModel(name: name, bundleID: bundleID)
        try await app.create(on: db)
        return app
    }

    /// Replaces the app's API key. The old key stops authenticating the
    /// moment the save lands; ingest resolves keys per request. The plaintext
    /// lands on `app.apiKey` for one-time display — only its digest persists.
    static func rotateKey(for app: AppModel, on db: Database) async throws {
        app.apiKey = AppModel.generateAPIKey()
        app.apiKeyDigest = AppModel.digest(app.apiKey)
        try await app.save(on: db)
    }

    /// Replaces (or first mints, for apps registered before the split) the
    /// symbols-upload key. Same show-once lifecycle as the ingest key.
    static func rotateSymbolsKey(for app: AppModel, on db: Database) async throws {
        app.symbolsKey = AppModel.generateSymbolsKey()
        app.symbolsKeyDigest = AppModel.digest(app.symbolsKey)
        try await app.save(on: db)
    }
}

extension AppRegistration {
    static func configPlist(for app: AppModel) -> String {
        configPlist(
            apiKey: app.apiKey, sampleRate: app.sampleRate, metricsSampleRate: app.metricsSampleRate)
    }

    /// DebrisConfig.plist contents: everything the
    /// client package needs. The sampling fraction is emitted only when the
    /// app sets one below 1, and the metrics one only when it differs —
    /// client-enforced, so they only affect builds that bundle this plist.
    static func configPlist(
        apiKey: String, sampleRate: Double = 1, metricsSampleRate: Double? = nil
    ) -> String {
        let endpoint = PublicBaseURL.current()
        func entry(_ key: String, _ rate: Double) -> String {
            """

                <key>\(key)</key>
                <real>\(rate)</real>
            """
        }
        var sampling = sampleRate < 1 ? entry("sample_rate", sampleRate) : ""
        if let metricsSampleRate, metricsSampleRate != sampleRate {
            sampling += entry("metrics_sample_rate", metricsSampleRate)
        }
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>endpoint_url</key>
            <string>\(endpoint)/api/v1/reports</string>
            <key>api_key</key>
            <string>\(apiKey)</string>
            <key>collects</key>
            <array>
                <string>crashes</string>
                <string>hangs</string>
                <string>memory_exceptions</string>
                <string>non_fatals</string>
                <string>metrics</string>
            </array>\(sampling)
            <!-- Optional: minimum seconds between upload drains (default
                 86400 — one drain per day; 0 uploads at every opportunity).
            <key>upload_interval</key>
            <integer>86400</integer>
            -->
            <!-- Optional: daily metrics wait a random time up to this many
                 seconds before they upload, so a big fleet doesn't arrive
                 all at once (default 300, 0 = send at once, at most 3600).
            <key>metrics_upload_spread</key>
            <integer>300</integer>
            -->

        </dict>
        </plist>
        """
    }
}
