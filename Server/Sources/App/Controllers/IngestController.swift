import DebrisModels
import Fluent
import FluentPostgresDriver
import Vapor

struct IngestController: RouteCollection {
    static let maxReportsPerBatch = 50
    static let maxDiagnosticsPerReport = 100

    func boot(routes: RoutesBuilder) throws {
        let api = routes.grouped("api", "v1")
        api.get("health") { _ in ["status": "ok"] }
        api.grouped(APIKeyAuthenticator()).post("reports", use: ingest)
    }

    struct IngestResponse: Content {
        let accepted: Int
        let duplicates: Int
    }

    @Sendable
    func ingest(_ req: Request) async throws -> Response {
        guard let app = req.authenticatedApp else {
            throw Abort(.unauthorized)
        }

        let submission: CrashReportSubmission
        do {
            var body = req.body.data ?? ByteBuffer()
            let data = body.readData(length: body.readableBytes) ?? Data()
            submission = try CrashReportCoding.decoder().decode(CrashReportSubmission.self, from: data)
        } catch {
            throw Abort(.badRequest, reason: "Body is not a valid CrashReportSubmission")
        }

        guard submission.schemaVersion == CrashReportSchema.current else {
            throw Abort(.unprocessableEntity, reason: "Unsupported schemaVersion \(submission.schemaVersion)")
        }
        guard submission.reports.isEmpty == false else {
            throw Abort(.unprocessableEntity, reason: "Empty batch")
        }
        guard submission.reports.count <= Self.maxReportsPerBatch else {
            throw Abort(.unprocessableEntity, reason: "Batch exceeds \(Self.maxReportsPerBatch) reports")
        }
        guard submission.reports.allSatisfy({ $0.diagnostics.count <= Self.maxDiagnosticsPerReport }) else {
            throw Abort(.unprocessableEntity, reason: "Report exceeds \(Self.maxDiagnosticsPerReport) diagnostics")
        }
        // The key only permits submitting reports for its own bundle ID.
        guard submission.reports.allSatisfy({ $0.appBundleID == app.bundleID }) else {
            throw Abort(.forbidden, reason: "Bundle ID does not match API key")
        }

        var accepted = 0
        var duplicates = 0
        for report in submission.reports {
            for (index, diagnostic) in report.diagnostics.enumerated() {
                let model = CrashReportModel(
                    report: report, diagnostic: diagnostic, index: index, appID: app.id
                )
                do {
                    try await model.create(on: req.db)
                    accepted += 1
                } catch let error as DatabaseError where error.isConstraintFailure {
                    // Client retry of a batch whose 202 was lost — idempotent.
                    duplicates += 1
                }
            }
        }

        let response = Response(status: .accepted)
        try response.content.encode(IngestResponse(accepted: accepted, duplicates: duplicates))
        return response
    }
}
