import DebrisModels
import Fluent
import SQLKit

/// The database half of the sample-rate contract (`SampleRateLimits.range`,
/// NULL = unsampled). Counts weight by 1/sample_rate, so a 0 divides by zero
/// and a 1e-300 overflows every aggregate; ingest validates, and the CHECK
/// makes sure nothing — a future code path, a hand-run INSERT — can store
/// one again. Rows outside the range could only have come from hostile
/// clients (the SDK clamps), so they are deleted rather than repaired.
struct ConstrainSampleRates: AsyncMigration {
    static let tables = ["crash_reports", "metrics_reports"]

    /// The range as SQL (DDL takes no bind parameters); compile-time
    /// constants from the shared model, never input.
    static let inRange =
        "sample_rate >= \(SampleRateLimits.range.lowerBound) AND sample_rate <= \(SampleRateLimits.range.upperBound)"

    func prepare(on database: Database) async throws {
        try await database.transaction { database in
            guard let sql = database as? SQLDatabase else { return }
            for table in Self.tables {
                try await sql.raw(
                    """
                    DELETE FROM \(ident: table)
                    WHERE sample_rate IS NOT NULL AND NOT (\(unsafeRaw: Self.inRange))
                    """
                ).run()
                try await sql.raw(
                    """
                    ALTER TABLE \(ident: table) ADD CONSTRAINT \(ident: "ck_\(table)_sample_rate")
                    CHECK (sample_rate IS NULL OR (\(unsafeRaw: Self.inRange)))
                    """
                ).run()
            }
        }
    }

    func revert(on database: Database) async throws {
        try await database.transaction { database in
            guard let sql = database as? SQLDatabase else { return }
            for table in Self.tables {
                try await sql.raw(
                    "ALTER TABLE \(ident: table) DROP CONSTRAINT \(ident: "ck_\(table)_sample_rate")"
                ).run()
            }
        }
    }
}
