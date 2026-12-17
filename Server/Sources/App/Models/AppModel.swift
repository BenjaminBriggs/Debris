import Crypto
import Fluent
import Vapor

/// A registered client app. The API key is a low-privilege ingest token bound
/// to one bundle ID, stored hashed (SHA-256) so a database read doesn't yield
/// usable keys. The plaintext exists only on freshly created/rotated
/// instances and is shown once; losing it means rotating.
final class AppModel: Model, @unchecked Sendable {
    static let schema = "apps"

    @ID(key: .id)
    var id: UUID?

    @Field(key: "name")
    var name: String

    @Field(key: "bundle_id")
    var bundleID: String

    @Field(key: "api_key_digest")
    var apiKeyDigest: String

    /// Digest of the symbols-upload key — a CI/developer-machine secret that
    /// never ships in an app bundle, so extracting the bundled ingest key
    /// yields no authority over the symbol names the team reads during
    /// triage. Nil for apps registered before the split: symbol upload stays
    /// 401 until a symbols key is rotated into existence.
    @OptionalField(key: "symbols_key_digest")
    var symbolsKeyDigest: String?

    @Field(key: "created_on")
    var createdOn: Date

    /// Install-cohort sampling fraction ((0...1], default 1) baked into the
    /// generated DebrisConfig.plist. Client-enforced: changing it here only
    /// affects builds that bundle a newly issued plist.
    @Field(key: "sample_rate")
    var sampleRate: Double

    /// The same for daily metrics alone; nil = `sampleRate`. Crashes can stay
    /// at 100% while metrics, nine tenths of what a big app sends, are sampled.
    @OptionalField(key: "metrics_sample_rate")
    var metricsSampleRate: Double?

    /// Plaintext key, populated only when this instance generated it
    /// (registration or rotation). Empty on models loaded from the database —
    /// only the digest is persisted.
    var apiKey: String = ""

    /// Plaintext symbols key, same show-once lifecycle as `apiKey`.
    var symbolsKey: String = ""

    init() {}

    init(
        name: String, bundleID: String,
        apiKey: String = AppModel.generateAPIKey(),
        symbolsKey: String = AppModel.generateSymbolsKey()
    ) {
        self.name = name
        self.bundleID = bundleID
        self.apiKey = apiKey
        self.apiKeyDigest = AppModel.digest(apiKey)
        self.symbolsKey = symbolsKey
        self.symbolsKeyDigest = AppModel.digest(symbolsKey)
        self.createdOn = Date()
        self.sampleRate = 1
    }

    static func generateAPIKey() -> String {
        "dbr_" + [UInt8].random(count: 24).base64URLEncodedString()
    }

    /// The `dbrs_` prefix makes a symbols key visually distinct from the
    /// bundled `dbr_` ingest key, so it's obvious when the wrong one is
    /// pasted into CI.
    static func generateSymbolsKey() -> String {
        "dbrs_" + [UInt8].random(count: 24).base64URLEncodedString()
    }

    /// Plain SHA-256, not a password KDF: keys are 24 random bytes, so
    /// brute-forcing the digest is infeasible and ingest lookups stay cheap.
    static func digest(_ apiKey: String) -> String {
        SHA256.hash(data: Data(apiKey.utf8)).hexEncodedString()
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
