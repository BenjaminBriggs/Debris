import Fluent
import Vapor

/// Triage state for one crash group within one app. Groups themselves are
/// derived from `crash_reports GROUP BY signature`; this table only overlays
/// state, so deleting a row (or a NULL state) reopens the group.
/// `updated_on` is day-coarse.
final class GroupStateModel: Model, @unchecked Sendable {
    static let schema = "group_states"

    @ID(key: .id)
    var id: UUID?

    @Parent(key: "app_id")
    var app: AppModel

    @Field(key: "signature")
    var signature: String

    /// 'resolved' | 'ignored' | 'regressed'; NULL = open with details kept
    /// (an assignee, notes or an issue link on a group nobody has resolved).
    @OptionalField(key: "state")
    var state: String?

    /// The app version the fix shipped in. When nil the group is resolved for
    /// good: no later version can flip it to regressed.
    @OptionalField(key: "resolved_in_app_version")
    var resolvedInAppVersion: String?

    @OptionalField(key: "notes")
    var notes: String?

    /// Free text — dashboard identities are OIDC emails, there is no user
    /// table to reference.
    @OptionalField(key: "assignee")
    var assignee: String?

    /// Validated https URL at POST; rendered as a plain anchor.
    @OptionalField(key: "issue_url")
    var issueURL: String?

    @Field(key: "updated_on")
    var updatedOn: Date

    init() {}
}

enum GroupState: String {
    case resolved
    case ignored
    case regressed
}
