import DebrisModels
import Foundation
import NIOConcurrencyHelpers
import Vapor

/// Two ways an operator can store less without shipping an app update. Both
/// are off unless set, and neither changes what the phone is told: the
/// report was accepted, so it is deleted from the queue.
enum IngestThinning {
    // MARK: - Daily metrics

    /// `INGEST_METRICS_SAMPLE_RATE`: the share of devices whose daily metrics
    /// are stored, 0.001 to 1. Crashes are never thinned.
    static func metricsRate(
        _ raw: String? = Environment.get("INGEST_METRICS_SAMPLE_RATE")
    ) -> Double {
        guard let raw, let rate = Double(raw.trimmingCharacters(in: .whitespaces)),
              SampleRateLimits.range.contains(rate)
        else { return 1 }
        return rate
    }

    enum Verdict: Equatable {
        case drop
        /// The sample rate to store with the report; nil = unsampled.
        case keep(rate: Double?)
    }

    /// Devices are kept or dropped whole, by install token, so one counted
    /// today is counted tomorrow. The stored rate is the phone's own times
    /// this one, and never below the floor both ends accept.
    static func verdict(
        clientRate: Double?, token: UUID?, reportID: UUID, serverRate: Double
    ) -> Verdict {
        let floor = SampleRateLimits.range.lowerBound
        let client = clientRate ?? 1
        let rate = max(serverRate, floor / client)
        guard rate < 1 else { return .keep(rate: clientRate) }
        guard position(of: token ?? reportID) < rate else { return .drop }
        return .keep(rate: max(client * rate, floor))
    }

    /// Where an ID falls in 0..<1. Tokens are random, so their first 48 bits
    /// (all before the UUID version) are a fair roll.
    static func position(of id: UUID) -> Double {
        let bytes = id.uuid
        let value = [bytes.0, bytes.1, bytes.2, bytes.3, bytes.4, bytes.5]
            .reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        return Double(value) / Double(UInt64(1) << 48)
    }
}

/// `STACKS_PER_GROUP_PER_DAY`: how many call stacks one group and app version
/// keep a day (0 or unset = all). A crash hitting a hundred thousand phones
/// sends the same stack a hundred thousand times, and the stack is nearly all
/// of what a report takes up. Later reports are stored without theirs and
/// count as before.
///
/// Counted in memory, per process, once a report is stored: exact counts
/// would cost a query per upload, and a few extra stacks cost nothing.
final class StackLimiter: Sendable {
    static func limit(_ raw: String? = Environment.get("STACKS_PER_GROUP_PER_DAY")) -> Int {
        guard let raw, let value = Int(raw.trimmingCharacters(in: .whitespaces)), value > 0 else {
            return 0
        }
        return value
    }

    private struct Key: Hashable {
        let appID: UUID
        let signature: String
        let appVersion: String
    }

    private struct Day {
        var start = Date.distantPast
        var kept: [Key: Int] = [:]
    }

    /// An attacker with the public key can make up groups; past this many,
    /// new ones simply keep their stacks.
    static let maxTrackedGroups = 100_000

    private let limit: Int
    private let day = NIOLockedValueBox(Day())

    init(limit: Int = StackLimiter.limit()) {
        self.limit = limit
    }

    private static func key(_ model: CrashReportModel) -> Key? {
        model.signature.map {
            Key(appID: model.$app.id, signature: $0, appVersion: model.appVersion)
        }
    }

    /// Takes the stack off a report whose group has enough of them today.
    func apply(to model: CrashReportModel) {
        guard limit > 0, let key = Self.key(model) else { return }
        let hasEnough = day.withLockedValue {
            $0.start == model.receivedOn && $0.kept[key, default: 0] >= limit
        }
        guard hasEnough else { return }
        model.callStackTree = CallStackTree(
            callStackPerThread: model.callStackTree.callStackPerThread, threads: [], binaryInfo: [:])
        model.stackOmitted = true
    }

    /// Counts the stacks an upload stored. Not before: uploads that fail
    /// would otherwise use up a group's share with nothing to show for it.
    func count(_ stored: [CrashReportModel]) {
        guard limit > 0 else { return }
        day.withLockedValue { day in
            for model in stored where model.stackOmitted == false {
                guard let key = Self.key(model) else { continue }
                if day.start != model.receivedOn {
                    day = Day(start: model.receivedOn)
                }
                if day.kept[key] != nil || day.kept.count < Self.maxTrackedGroups {
                    day.kept[key, default: 0] += 1
                }
            }
        }
    }
}
