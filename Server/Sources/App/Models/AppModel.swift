import Fluent
import Vapor

/// A registered client app. The API key is a low-privilege ingest token bound
/// to one bundle ID; it is stored retrievably (not hashed) so the dashboard
/// can regenerate DebrisConfig.plist on demand, and rotatable via `rotate-key`.
final class AppModel: Model, @unchecked Sendable {
    static let schema = "apps"

    @ID(key: .id)
    var id: UUID?

    @Field(key: "name")
    var name: String

    @Field(key: "bundle_id")
    var bundleID: String

    @Field(key: "api_key")
    var apiKey: String

    @Field(key: "created_on")
    var createdOn: Date

    init() {}

    init(name: String, bundleID: String, apiKey: String = AppModel.generateAPIKey()) {
        self.name = name
        self.bundleID = bundleID
        self.apiKey = apiKey
        self.createdOn = Date()
    }

    static func generateAPIKey() -> String {
        "dbr_" + [UInt8].random(count: 24).base64URLEncodedString()
    }
}

extension Array where Element == UInt8 {
    func base64URLEncodedString() -> String {
        Data(self).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
