import Fluent
import SQLKit

/// Metrics can be sampled apart from crashes: a daily metric report says
/// much the same on every phone, while a rare crash may happen on ten. NULL
/// means "the same as `sample_rate`", which is what every plist issued
/// before this says too.
struct AddMetricsSampling: AsyncMigration {
    func prepare(on database: Database) async throws {
        try await database.transaction { database in
            guard let sql = database as? SQLDatabase else { return }
            try await sql.raw("ALTER TABLE apps ADD COLUMN metrics_sample_rate double precision").run()
        }
    }

    func revert(on database: Database) async throws {
        try await database.transaction { database in
            guard let sql = database as? SQLDatabase else { return }
            try await sql.raw("ALTER TABLE apps DROP COLUMN metrics_sample_rate").run()
        }
    }
}
