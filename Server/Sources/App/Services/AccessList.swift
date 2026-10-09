import Fluent
import SQLKit
import Vapor

/// Validation failures for access-list management, surfaced verbatim by the
/// dashboard form.
enum AccessListError: Error, Equatable {
    case invalidEntry(String)
    case duplicateEntry(String)
    case lastAdmin

    var message: String {
        switch self {
        case .invalidEntry(let entry):
            "\"\(entry)\" is not a valid entry: use a full address or @domain.com."
        case .duplicateEntry(let entry):
            "\(entry) is already on the access list."
        case .lastAdmin:
            "Cannot remove the last admin entry — that would lock everyone out."
        }
    }
}

/// The DB-backed dashboard access list (roadmap #14), replacing the
/// `DASHBOARD_ALLOWED_EMAILS` env allowlist it was seeded from.
enum AccessList {
    /// The role a signed-in email gets, or nil when it isn't on the list.
    /// A full-address entry wins over its domain entry (more specific).
    static func role(for email: String, on db: Database) async throws -> DashboardRole? {
        let candidate = email.lowercased()
        if let match = try await DashboardAccessModel.query(on: db)
            .filter(\.$entry == candidate).first()
        {
            return DashboardRole(rawValue: match.role)
        }
        guard let at = candidate.lastIndex(of: "@") else { return nil }
        let domain = String(candidate[at...])
        guard let match = try await DashboardAccessModel.query(on: db)
            .filter(\.$entry == domain).first()
        else { return nil }
        return DashboardRole(rawValue: match.role)
    }

    /// Whether any `@domain` entry exists — while one does, sign-in demands
    /// `email_verified == true` (see `validateIDToken`).
    static func hasDomainEntries(on db: Database) async throws -> Bool {
        try await DashboardAccessModel.query(on: db).filter(\.$entry =~ "@").count() > 0
    }

    /// Trims, lowercases, and validates the entry (`a@b.com` or `@b.com`),
    /// rejecting duplicates. The unique index on `entry` backstops the
    /// check-then-insert race.
    static func add(entry rawEntry: String, role: DashboardRole, on db: Database) async throws {
        let entry = rawEntry.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard isValid(entry: entry) else { throw AccessListError.invalidEntry(entry) }
        let existing = try await DashboardAccessModel.query(on: db)
            .filter(\.$entry == entry).first()
        guard existing == nil else { throw AccessListError.duplicateEntry(entry) }
        try await DashboardAccessModel(entry: entry, role: role).create(on: db)
    }

    /// Deletes an entry, refusing to remove the last admin one: revocation is
    /// immediate (roles re-resolve per request), so that would lock every
    /// admin out with no way back in short of direct DB access. Removals are
    /// serialized by a transaction-scoped advisory lock — count-then-delete
    /// is otherwise a race in which two concurrent removals of the last two
    /// admins both count two and leave none (and an empty list re-opens the
    /// first-login bootstrap).
    static func remove(id: UUID, on db: Database) async throws {
        try await db.transaction { tx in
            try await remove(id: id, inTransaction: tx)
        }
    }

    /// The body of `remove`, for a caller already inside a transaction (the
    /// advisory lock is transaction-scoped and held until it commits).
    static func remove(id: UUID, inTransaction tx: Database) async throws {
        if let sql = tx as? SQLDatabase {
            try await sql.raw(
                "SELECT pg_advisory_xact_lock(hashtext('debris_access_removal'))"
            ).run()
        }
        guard let entry = try await DashboardAccessModel.find(id, on: tx) else { return }
        if entry.role == DashboardRole.admin.rawValue {
            let admins = try await DashboardAccessModel.query(on: tx)
                .filter(\.$role == DashboardRole.admin.rawValue).count()
            guard admins > 1 else { throw AccessListError.lastAdmin }
        }
        try await entry.delete(on: tx)
    }

    static func isEmpty(on db: Database) async throws -> Bool {
        try await DashboardAccessModel.query(on: db).count() == 0
    }

    /// Whether first-login-claims-admin may run. Outside production it always
    /// may (local dex, fresh dev databases). In production an empty list is
    /// as likely to be a forgotten seed or a restore as a fresh install, and
    /// on a public IdP whoever signs in first would own the dashboard — so
    /// the operator must opt in with `DASHBOARD_BOOTSTRAP=true` for the first
    /// sign-in and unset it afterwards.
    static func bootstrapPermitted(
        in environment: Environment, flag: String? = Environment.get("DASHBOARD_BOOTSTRAP")
    ) -> Bool {
        guard environment == .production else { return true }
        return ["1", "true", "yes", "on"].contains(flag?.lowercased() ?? "")
    }

    /// Fresh-install bootstrap: an empty access list means nobody could ever
    /// sign in, so the first authenticated identity claims admin (Bunting's
    /// rule) — in production only when `bootstrapPermitted`. The advisory lock keeps two concurrent first sign-ins from both
    /// observing "empty"; the unlocked pre-check keeps the steady state free.
    static func bootstrapFirstAdmin(email: String, on db: Database) async throws -> DashboardRole? {
        guard try await DashboardAccessModel.query(on: db).count() == 0 else { return nil }
        return try await db.transaction { tx in
            if let sql = tx as? SQLDatabase {
                try await sql.raw(
                    "SELECT pg_advisory_xact_lock(hashtext('debris_access_bootstrap'))"
                ).run()
            }
            guard try await DashboardAccessModel.query(on: tx).count() == 0 else { return nil }
            try await DashboardAccessModel(entry: email.lowercased(), role: .admin).create(on: tx)
            return .admin
        }
    }

    /// `@domain.com` (no second `@`) or `local@domain` with both parts
    /// non-empty. Deliberately loose beyond that — the IdP owns what a real
    /// address is; this list only has to match what the IdP asserts.
    static func isValid(entry: String) -> Bool {
        if entry.hasPrefix("@") {
            return entry.count > 1 && entry.dropFirst().contains("@") == false
        }
        guard let at = entry.lastIndex(of: "@") else { return false }
        return at != entry.startIndex && entry.index(after: at) != entry.endIndex
    }
}
