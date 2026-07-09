import DebrisModels
import Foundation

/// Uploads pending reports as one `CrashReportSubmission` batch.
///
/// Outcome contract (matches the server's status codes):
/// - 2xx: accepted (duplicates count as accepted) → delete pending files.
/// - 429 or 5xx or network error: transient → keep files, retry later.
/// - other 4xx: permanently rejected, retrying is pointless → delete files.
actor ReportUploader {
    static let maxReportsPerBatch = 50
    private static let maxAttempts = 3

    private let configuration: DebrisConfiguration
    private let store: PendingReportStore
    private let session: URLSession

    init(
        configuration: DebrisConfiguration,
        store: PendingReportStore,
        sessionConfiguration: URLSessionConfiguration = .default
    ) {
        self.configuration = configuration
        self.store = store
        self.session = URLSession(configuration: sessionConfiguration)
    }

    func flush() async {
        let reports = await store.pendingReports()
        guard reports.isEmpty == false else { return }

        for batch in stride(from: 0, to: reports.count, by: Self.maxReportsPerBatch)
            .map({ Array(reports[$0..<min($0 + Self.maxReportsPerBatch, reports.count)]) }) {
            switch await upload(batch) {
            case .accepted, .permanentlyRejected:
                await store.remove(reportIDs: batch.map(\.reportID))
            case .transientFailure:
                return  // keep everything else pending; retry next launch
            }
        }
    }

    private enum Outcome {
        case accepted
        case permanentlyRejected
        case transientFailure
    }

    private func upload(_ reports: [CrashReport]) async -> Outcome {
        var request = URLRequest(url: configuration.endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(configuration.apiKey, forHTTPHeaderField: "X-API-Key")
        guard let body = try? CrashReportCoding.encoder()
            .encode(CrashReportSubmission(reports: reports)) else {
            return .permanentlyRejected
        }
        request.httpBody = body

        for attempt in 1...Self.maxAttempts {
            do {
                let (_, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else { return .transientFailure }
                switch http.statusCode {
                case 200...299:
                    return .accepted
                case 429, 500...599:
                    break  // retry
                default:
                    return .permanentlyRejected
                }
            } catch {
                // network error — retry
            }
            if attempt < Self.maxAttempts {
                let backoff = UInt64(1 << (attempt - 1)) * NSEC_PER_SEC
                try? await Task.sleep(nanoseconds: backoff)
            }
        }
        return .transientFailure
    }
}
