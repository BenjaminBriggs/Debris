import DebrisModels
import Fluent
import Foundation
import SQLKit

/// The columns a list row needs — never the call stack or breadcrumbs, and
/// never a typed decode of `diagnostic_raw`. List pages used to load full
/// `CrashReportModel`s, so one row whose jsonb no longer decoded (an unknown
/// `DiagnosticKind` after a rollback, a pre-release wire shape) 500'd the
/// whole crashes list, groups list and digest. Every field here is a plain
/// column or a `->>` text extraction, so any stored row reads.
struct CrashSummary: Decodable {
    let id: UUID
    let appID: UUID
    let kind: String
    let appVersion: String
    let buildNumber: String
    let osVersion: String
    let deviceModel: String
    let receivedOn: Date
    let signal: Int?
    let terminationReason: String?
    let hangDurationSeconds: Double?
    let signature: String?
    let objcExceptionName: String?
    let nonFatalMessage: String?
    let launchDurationSeconds: Double?
    /// Binary name of the attributed thread's top frame.
    let topBinary: String?

    enum CodingKeys: String, CodingKey {
        case id
        case appID = "app_id"
        case kind
        case appVersion = "app_version"
        case buildNumber = "build_number"
        case osVersion = "os_version"
        case deviceModel = "device_model"
        case receivedOn = "received_on"
        case signal
        case terminationReason = "termination_reason"
        case hangDurationSeconds = "hang_duration_s"
        case signature
        case objcExceptionName = "objc_exception_name"
        case nonFatalMessage = "non_fatal_message"
        case launchDurationSeconds = "launch_duration_s"
        case topBinary = "top_binary"
    }

    /// The SELECT list. The top binary mirrors `CallStackTree.attributedThread`
    /// (first thread marked attributed, else the first) and
    /// `flattenedFrames.first` (the flat list's first entry is the root).
    /// Numeric jsonb casts go through a regex guard so junk text reads NULL
    /// instead of raising.
    static let columns: SQLQueryString = """
        cr.id, cr.app_id, cr.kind, cr.app_version, cr.build_number, cr.os_version,
        cr.device_model, cr.received_on, cr.signal, cr.termination_reason,
        cr.hang_duration_s, cr.signature,
        cr.diagnostic_raw->>'objcExceptionName' AS objc_exception_name,
        cr.diagnostic_raw->>'nonFatalMessage' AS non_fatal_message,
        CASE WHEN cr.diagnostic_raw->>'launchDurationSeconds' ~ '^-?[0-9.eE+-]+$'
             THEN (cr.diagnostic_raw->>'launchDurationSeconds')::float8 END AS launch_duration_s,
        (SELECT cr.diagnostic_raw->'callStackTree'->'binaryInfo'
                    ->(t.thread->'frames'->0->>'binaryUUID')->>'name'
         FROM jsonb_array_elements(
                  CASE jsonb_typeof(cr.diagnostic_raw->'callStackTree'->'threads')
                      WHEN 'array' THEN cr.diagnostic_raw->'callStackTree'->'threads'
                      ELSE '[]'::jsonb END
              ) WITH ORDINALITY AS t(thread, n)
         ORDER BY CASE WHEN t.thread->>'threadAttributed' = 'true' THEN 0 ELSE 1 END, t.n
         LIMIT 1) AS top_binary
        """

    /// Summaries for the given ids, in no particular order.
    static func fetch(ids: [UUID], on db: Database) async throws -> [CrashSummary] {
        guard ids.isEmpty == false, let sql = db as? SQLDatabase else { return [] }
        return try await sql.raw(
            "SELECT \(columns) FROM crash_reports cr WHERE cr.id = ANY(\(bind: ids))"
        ).all(decoding: CrashSummary.self)
    }
}

extension CrashSummary {
    /// The same summary from a fully loaded model (detail pages).
    init(_ model: CrashReportModel) {
        let raw = model.diagnosticRaw
        let tree = raw.callStackTree
        self.init(
            id: model.id ?? UUID(),
            appID: model.$app.id,
            kind: model.kind,
            appVersion: model.appVersion,
            buildNumber: model.buildNumber,
            osVersion: model.osVersion,
            deviceModel: model.deviceModel,
            receivedOn: model.receivedOn,
            signal: model.signal,
            terminationReason: model.terminationReason,
            hangDurationSeconds: model.hangDurationSeconds,
            signature: model.signature,
            objcExceptionName: raw.objcExceptionName,
            nonFatalMessage: raw.nonFatalMessage,
            launchDurationSeconds: raw.launchDurationSeconds,
            topBinary: tree.attributedThread?.flattenedFrames.first?.binaryUUID
                .flatMap { tree.binaryInfo[$0]?.name }
        )
    }
}

/// One keyset page of summaries under `conditions` (ANDed; each references
/// the `cr` alias), newest first. `after` pages toward older rows on
/// (received_on, id); `before` back toward newer ones — fetched
/// nearest-first and flipped, so the result always reads newest first.
struct CrashSummaryPage {
    let rows: [CrashSummary]
    let hasNewer: Bool
    let hasOlder: Bool

    static func fetch(
        where conditions: [SQLQueryString], after: CrashCursor?, before: CrashCursor?,
        size: Int, on db: Database
    ) async throws -> CrashSummaryPage {
        guard let sql = db as? SQLDatabase else {
            return CrashSummaryPage(rows: [], hasNewer: false, hasOlder: false)
        }
        var conditions = conditions
        let order: SQLQueryString
        if let after {
            conditions.append("(cr.received_on, cr.id) < (\(bind: after.receivedOn), \(bind: after.id))")
            order = "cr.received_on DESC, cr.id DESC"
        } else if let before {
            conditions.append("(cr.received_on, cr.id) > (\(bind: before.receivedOn), \(bind: before.id))")
            order = "cr.received_on ASC, cr.id ASC"
        } else {
            order = "cr.received_on DESC, cr.id DESC"
        }
        let whereClause = conditions.isEmpty ? "TRUE" : conditions.joined(separator: " AND ")
        let fetched = try await sql.raw(
            """
            SELECT \(CrashSummary.columns) FROM crash_reports cr
            WHERE \(whereClause)
            ORDER BY \(order)
            LIMIT \(literal: size + 1)
            """
        ).all(decoding: CrashSummary.self)
        let hasMore = fetched.count > size
        var rows = Array(fetched.prefix(size))
        if before != nil { rows.reverse() }
        // A `before` page always has an older side: the cursor row is on it.
        return CrashSummaryPage(
            rows: rows,
            hasNewer: before != nil ? hasMore : after != nil,
            hasOlder: before != nil ? true : hasMore
        )
    }

    /// "?before=…"/"?after=…" link queries for the page edges, with the
    /// caller's filter suffix appended ("" = no link).
    func links(filterQuery: String) -> (newer: String, older: String) {
        func query(_ direction: String, _ row: CrashSummary?) -> String {
            guard let row else { return "" }
            let cursor = CrashCursor(receivedOn: row.receivedOn, id: row.id)
            return "?\(direction)=\(cursor.encoded)\(filterQuery)"
        }
        return (
            hasNewer ? query("before", rows.first) : "",
            hasOlder ? query("after", rows.last) : ""
        )
    }
}
