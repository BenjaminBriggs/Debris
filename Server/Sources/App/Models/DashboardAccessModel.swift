import Fluent
import Vapor

enum DashboardRole: String, Codable, CaseIterable {
    case admin
    case member
}

/// One dashboard access-list entry (Bunting's pattern): a lowercased full
/// email address, or a whole domain written as `@domain.com`. The role is
/// what a matching sign-in gets — admins additionally manage the access list
/// and app registration/key rotation.
final class DashboardAccessModel: Model, @unchecked Sendable {
    static let schema = "dashboard_access"

    @ID(key: .id)
    var id: UUID?

    @Field(key: "entry")
    var entry: String

    @Field(key: "role")
    var role: String

    @Field(key: "created_on")
    var createdOn: Date

    init() {}

    init(entry: String, role: DashboardRole) {
        self.entry = entry
        self.role = role.rawValue
        self.createdOn = Date()
    }
}
