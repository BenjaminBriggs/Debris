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
    /// DebrisConfig.plist contents (Bunting bootstrap pattern): everything the
    /// client package needs. The sampling fraction is emitted only when the
    /// app sets one below 1 — client-enforced, so it only affects builds that
    /// bundle this plist.
    static func configPlist(apiKey: String, sampleRate: Double = 1) -> String {
        let endpoint = Vapor.Environment.get("PUBLIC_BASE_URL") ?? "http://localhost:8080"
        let sampling = sampleRate < 1
            ? """

                <key>sample_rate</key>
                <real>\(sampleRate)</real>
            """
            : ""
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

        </dict>
        </plist>
        """
    }
}
