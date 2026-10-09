#if canImport(SwiftUI) && canImport(MetricKit)
import Debris
import DebrisModels
import SwiftUI

/// A local reporter status readout for host apps' debug menus: the latest
/// metric report's hang/resume histograms and termination counts, pending
/// upload queue depths, the last successful upload and outcome, and the
/// last local save failure (a full disk losing reports).
///
/// Plain SwiftUI, no Charts dependency — two static bar rows need no axes or
/// interactivity, and staying dependency-free keeps this embeddable in any
/// debug menu.
@available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
@available(tvOS, unavailable)
public struct DebrisStatusView: View {
    @State private var snapshot: DebrisStatusSnapshot? = nil

    public init() {}

    public var body: some View {
        List {
            if let snapshot {
                SnapshotSections(snapshot: snapshot)
            } else {
                Text("No Debris status yet — has the reporter started?")
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Debris")
        .task { snapshot = await DebrisReporter.shared.statusSnapshot() }
    }
}

@available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
@available(tvOS, unavailable)
private struct SnapshotSections: View {
    let snapshot: DebrisStatusSnapshot

    var body: some View {
        if let metrics = snapshot.latestMetrics {
            if let hangTime = metrics.metrics.hangTime {
                Section("Hang time (latest daily report)") {
                    HistogramRows(histogram: hangTime)
                }
            }
            if let resumeTime = metrics.metrics.applicationResumeTime {
                Section("Resume time (latest daily report)") {
                    HistogramRows(histogram: resumeTime)
                }
            }
            TerminationSections(metrics: metrics.metrics)
        } else {
            Section("Metrics") {
                Text("No metric report delivered yet")
                    .foregroundStyle(.secondary)
            }
        }
        Section("Uploads") {
            LabeledContent("Pending diagnostics", value: "\(snapshot.pendingDiagnostics)")
            LabeledContent("Pending metrics", value: "\(snapshot.pendingMetrics)")
            LabeledContent("Last successful upload") {
                if let lastUpload = snapshot.lastSuccessfulUpload {
                    Text(lastUpload, format: .relative(presentation: .named))
                } else {
                    Text("Never")
                }
            }
            LabeledContent("Last upload outcome") {
                if let outcome = snapshot.lastUploadOutcome {
                    OutcomeCell(outcome: outcome)
                } else {
                    Text("No uploads attempted yet")
                        .foregroundStyle(.secondary)
                }
            }
            if let failure = snapshot.lastSaveFailure {
                LabeledContent("Last save failure") {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text("\(failure.what) not saved")
                            .foregroundStyle(.red)
                        Text(failure.reason)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.trailing)
                    }
                }
            }
        }
    }
}

/// "Rejected (HTTP 401)" in red is the whole point of this row: a broken
/// `endpoint_url`/`api_key` silently discards reports, and this is where an
/// integrating developer finds out.
@available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
@available(tvOS, unavailable)
private struct OutcomeCell: View {
    let outcome: DebrisUploadOutcome

    var body: some View {
        VStack(alignment: .trailing, spacing: 2) {
            Text(outcome.displayLabel)
                .foregroundStyle(color)
            Text(outcome.date, format: .relative(presentation: .named))
                .font(.caption)
                .foregroundStyle(.secondary)
            if outcome.category == .rejected {
                Text("Server refused or discarded reports — check endpoint_url and api_key")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
            }
        }
    }

    private var color: Color {
        switch outcome.category {
        case .accepted: .primary
        case .rejected: .red
        case .transientFailure: .orange
        }
    }
}

/// One proportional bar per histogram bucket: label + Capsule in a Grid.
@available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
@available(tvOS, unavailable)
private struct HistogramRows: View {
    let histogram: HistogramPayload

    var body: some View {
        let maxCount = max(histogram.buckets.map(\.count).max() ?? 0, 1)
        Grid(alignment: .leading, verticalSpacing: 6) {
            ForEach(histogram.buckets, id: \.lower) { bucket in
                GridRow {
                    Text("\(bucket.lower.formatted())–\(bucket.upper.formatted()) s")
                        .font(.caption.monospacedDigit())
                        .gridColumnAlignment(.leading)
                    BucketBar(fraction: Double(bucket.count) / Double(maxCount))
                    Text("\(bucket.count)")
                        .font(.caption.monospacedDigit())
                        .gridColumnAlignment(.trailing)
                }
            }
        }
    }
}

@available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
@available(tvOS, unavailable)
private struct BucketBar: View {
    let fraction: Double

    var body: some View {
        GeometryReader { geometry in
            Capsule()
                .fill(.tint)
                .frame(width: max(geometry.size.width * fraction, 2))
        }
        .frame(height: 10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

@available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
@available(tvOS, unavailable)
private struct TerminationSections: View {
    let metrics: MetricsPayload

    var body: some View {
        if let foreground = metrics.foregroundTermination {
            Section("Foreground terminations") {
                CountRow(label: "Normal", count: foreground.normalTerminationCount)
                CountRow(label: "Memory limit (OOM)", count: foreground.memoryLimitTerminationCount)
                CountRow(label: "Bad access", count: foreground.badAccessTerminationCount)
                CountRow(label: "Abnormal", count: foreground.abnormalTerminationCount)
                CountRow(label: "Illegal instruction", count: foreground.illegalInstructionTerminationCount)
                CountRow(label: "Watchdog", count: foreground.watchdogTerminationCount)
            }
        }
        if let background = metrics.backgroundTermination {
            Section("Background terminations") {
                CountRow(label: "Normal", count: background.normalTerminationCount)
                CountRow(label: "Memory limit (OOM)", count: background.memoryLimitTerminationCount)
                CountRow(label: "High CPU", count: background.highCPUTerminationCount)
                CountRow(label: "System pressure", count: background.systemPressureTerminationCount)
                CountRow(label: "Bad access", count: background.badAccessTerminationCount)
                CountRow(label: "Abnormal", count: background.abnormalTerminationCount)
                CountRow(label: "Illegal instruction", count: background.illegalInstructionTerminationCount)
                CountRow(label: "Watchdog", count: background.watchdogTerminationCount)
                CountRow(label: "File lock", count: background.fileLockTerminationCount)
                CountRow(label: "Task timeout", count: background.taskTimeoutTerminationCount)
            }
        }
    }
}

@available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
@available(tvOS, unavailable)
private struct CountRow: View {
    let label: LocalizedStringKey
    let count: Int

    var body: some View {
        LabeledContent(label) {
            Text("\(count)")
                .monospacedDigit()
        }
    }
}
#endif
