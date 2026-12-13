import Fluent
import SQLKit

/// Install-cohort sampling (the large-fleet bandwidth lever). Apps carry the
/// configured rate (baked into generated plists); report rows carry the rate
/// they were sampled under, so count aggregates can scale by 1/rate even
/// across rate changes. NULL on rows means unsampled (rate 1).
struct AddSampleRate: AsyncMigration {
    func prepare(on database: Database) async throws {
        try await database.transaction { database in
            guard let sql = database as? SQLDatabase else { return }
            try await sql.raw(
                "ALTER TABLE apps ADD COLUMN sample_rate double precision NOT NULL DEFAULT 1"
            ).run()
            try await sql.raw(
                "ALTER TABLE crash_reports ADD COLUMN sample_rate double precision"
            ).run()
            try await sql.raw(
                "ALTER TABLE metrics_reports ADD COLUMN sample_rate double precision"
            ).run()
        }
    }

    func revert(on database: Database) async throws {
        try await database.transaction { database in
            guard let sql = database as? SQLDatabase else { return }
            try await sql.raw("ALTER TABLE apps DROP COLUMN sample_rate").run()
            try await sql.raw("ALTER TABLE crash_reports DROP COLUMN sample_rate").run()
            try await sql.raw("ALTER TABLE metrics_reports DROP COLUMN sample_rate").run()
        }
    }
}
