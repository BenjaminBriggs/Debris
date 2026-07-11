import Fluent
import Vapor

/// When a version shipped (roadmap: adoption/release date). Stamped
/// automatically by the first `debris-symbols` upload for the version — CI
/// runs that at release time — and settable/overridable from the dashboard.
/// One row per (app, version); `source` records which wrote it ("symbols"
/// never overwrites "manual").
final class ReleaseMarkerModel: Model, @unchecked Sendable {
    static let schema = "release_markers"

    enum Source: String {
        case symbols
        case manual
    }

    @ID(key: .id)
    var id: UUID?

    @Parent(key: "app_id")
    var app: AppModel

    @Field(key: "app_version")
    var appVersion: String

    /// Day-coarse, like every other date Debris stores.
    @Field(key: "released_on")
    var releasedOn: Date

    @Field(key: "source")
    var source: String

    init() {}

    init(appID: UUID, appVersion: String, releasedOn: Date, source: Source) {
        self.$app.id = appID
        self.appVersion = appVersion
        self.releasedOn = releasedOn
        self.source = source.rawValue
    }
}
