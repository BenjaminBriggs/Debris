import DebrisModels
import Fluent
import Foundation
import SQLKit
import Vapor

/// Generates realistic demo data so the dashboard can be explored without a
/// live SDK feeding it. Opt-in only: run `App seed-demo`, or set `DEMO_SEED`
/// truthy in the environment to seed once on boot when the database is empty.
/// Never runs in production unless explicitly asked for.
///
/// Data is built as real wire DTOs and persisted through the same model
/// mappers ingest uses (`CrashReportModel(report:diagnostic:index:appID:)`,
/// `MetricsReportModel(report:appID:)`), so signatures, jsonb columns, and
/// aggregations behave exactly as they do for ingested data — only
/// `received_on` is back-dated to spread reports across the last 30 days.
/// Seeds demo data once on boot when `DEMO_SEED` is truthy and the database is
/// empty. Registered from `configure` only outside the test environment.
struct DemoSeeder: LifecycleHandler {
    func didBootAsync(_ app: Application) async throws {
        guard DemoData.isEnabled() else { return }
        do {
            try await DemoData.seed(on: app.db, force: false, logger: app.logger)
        } catch {
            // Seeding is a convenience; never let it take the server down.
            app.logger.error("DemoData: seeding failed: \(String(reflecting: error))")
        }
    }
}

enum DemoData {
    /// True when `DEMO_SEED` is set to a truthy value.
    static func isEnabled(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        guard let raw = environment["DEMO_SEED"]?.lowercased() else { return false }
        return ["1", "true", "yes", "on"].contains(raw)
    }

    /// Seeds the demo dataset. No-op (returns false) when apps already exist,
    /// unless `force` is set. Returns true when it actually seeded.
    @discardableResult
    static func seed(on db: Database, force: Bool = false, logger: Logger? = nil) async throws -> Bool {
        if force == false {
            let existing = try await AppModel.query(on: db).count()
            guard existing == 0 else {
                logger?.info("DemoData: apps already exist, skipping seed (use --force to override)")
                return false
            }
        }

        var rng = SystemRandomNumberGenerator()
        let today = UTCDay.today()
        func day(_ agoDays: Int) -> Date {
            UTCDay.adding(days: -agoDays, to: today)
        }

        for spec in appSpecs {
            let app = try await AppRegistration.register(name: spec.name, bundleID: spec.bundleID, on: db)
            guard let appID = app.id else { continue }
            // Registered before its oldest seeded report, as a real app must
            // be (ingest needs its key) — trends treat registration as the
            // start of an app's history.
            app.createdOn = day(30)
            try await app.save(on: db)
            logger?.info("DemoData: seeding \(spec.name)")

            // A pool of active install tokens (distinct devices). A small slice
            // are the "crashers", so crash-free users lands in the mid/high 90s.
            let activeTokens = (0..<spec.activeDevices).map { _ in UUID() }
            let crasherCount = max(1, Int(Double(spec.activeDevices) * 0.06))
            let crasherTokens = Array(activeTokens.prefix(crasherCount))

            // Crash reports, back-dated across 30 days with a rising trend.
            // Persisted through the same raw insert ingest uses (jsonb columns
            // via SQLJSONB), so demo rows are identical to ingested ones.
            var crashModels: [CrashReportModel] = []
            for agoDays in stride(from: 29, through: 0, by: -1) {
                let progress = Double(29 - agoDays) / 29.0            // 0 old → 1 recent
                let perDay = Int(Double(spec.baseDaily) * (0.55 + progress * spec.trendSlope))
                    + Int.random(in: 0...spec.dailyNoise, using: &rng)
                for _ in 0..<max(perDay, 0) {
                    let template = weightedTemplate(&rng)
                    let (version, build) = spec.weightedVersion(&rng)
                    let isBeta = version == spec.betaVersion?.0
                    let token = crasherTokens.randomElement(using: &rng)
                    let report = CrashReport(
                        reportID: UUID(),
                        installToken: token,
                        sampleRate: nil,
                        appBundleID: spec.bundleID,
                        appVersion: version,
                        buildNumber: build,
                        osVersion: osVersions.randomElement(using: &rng)!,
                        platform: spec.platform,
                        deviceModel: spec.devices.randomElement(using: &rng)!,
                        platformArchitecture: "arm64e",
                        isTestFlightApp: isBeta,
                        lowPowerModeEnabled: Bool.random(using: &rng),
                        windowStart: day(agoDays + 1),
                        windowEnd: day(agoDays),
                        diagnostics: [diagnostic(for: template)]
                    )
                    let model = CrashReportModel(
                        report: report, diagnostic: report.diagnostics[0], index: 0, appID: appID
                    )
                    model.receivedOn = day(agoDays)
                    crashModels.append(model)
                }
            }
            try await insertCrashes(crashModels, on: db)
            let crashCount = crashModels.count

            // Metrics reports: one per active device, carrying termination
            // counts (crash-free sessions) and histograms (metrics page).
            for token in activeTokens {
                let agoDays = Int.random(in: 0...20, using: &rng)
                let (version, build) = spec.weightedVersion(&rng)
                let isBeta = version == spec.betaVersion?.0
                let payload = metricsPayload(
                    normal: Int.random(in: 24...64, using: &rng),
                    abnormal: Int.random(in: 0...1, using: &rng),
                    memoryLimit: Int.random(in: 0...1, using: &rng),
                    &rng
                )
                let report = MetricsReport(
                    reportID: UUID(),
                    installToken: token,
                    windowStart: day(agoDays + 1),
                    windowEnd: day(agoDays),
                    appBundleID: spec.bundleID,
                    appVersion: version,
                    includesMultipleAppVersions: false,
                    buildNumber: build,
                    osVersion: osVersions.randomElement(using: &rng)!,
                    platform: spec.platform,
                    deviceModel: spec.devices.randomElement(using: &rng)!,
                    platformArchitecture: "arm64e",
                    isTestFlightApp: isBeta,
                    lowPowerModeEnabled: false,
                    metrics: payload
                )
                let model = MetricsReportModel(report: report, appID: appID)
                model.receivedOn = day(agoDays)
                try await model.create(on: db)
            }

            // Release markers: latest shipped a few days ago, older ones earlier.
            for (offset, versionBuild) in spec.versions.enumerated() {
                try await ReleaseMarkers.setManual(
                    appID: appID, appVersion: versionBuild.0,
                    releasedOn: day(3 + offset * 9), on: db
                )
            }

            // Triage a few groups: resolve one, ignore one, regress one.
            try await seedGroupStates(appID: appID, on: db)

            logger?.info("DemoData: \(spec.name) seeded \(crashCount) crashes, \(activeTokens.count) devices")
        }

        try await Summaries.rebuildEverything(on: db)
        logger?.notice("DemoData: seed complete (\(appSpecs.count) apps)")
        return true
    }

    /// Batched raw insert reusing ingest's column list and row builder, so the
    /// jsonb columns (call stack, diagnostic, breadcrumbs) land correctly.
    private static func insertCrashes(_ models: [CrashReportModel], on db: Database) async throws {
        guard models.isEmpty == false, let sql = db as? SQLDatabase else { return }
        let chunkSize = IngestController.insertChunkRows
        for start in stride(from: 0, to: models.count, by: chunkSize) {
            let chunk = models[start..<min(start + chunkSize, models.count)]
            var insert = sql.insert(into: "crash_reports").columns(IngestController.insertColumns)
            for model in chunk {
                insert = insert.values(try IngestController.insertRow(for: model))
            }
            try await insert.ignoringConflicts(with: ["app_id", "client_report_id", "diagnostic_index"]).run()
        }
    }

    // MARK: - App specs

    private struct AppSpec {
        let name: String
        let bundleID: String
        let platform: String
        let devices: [String]
        /// (version, build), newest first. The first is treated as "latest".
        let versions: [(String, String)]
        /// Which version (if any) is TestFlight-only beta.
        let betaVersion: (String, String)?
        let activeDevices: Int
        let baseDaily: Int
        let trendSlope: Double
        let dailyNoise: Int

        /// Picks a version, biased toward the latest.
        func weightedVersion(_ rng: inout SystemRandomNumberGenerator) -> (String, String) {
            let roll = Double.random(in: 0...1, using: &rng)
            if roll < 0.6 { return versions[0] }
            if versions.count > 1, roll < 0.85 { return versions[1] }
            return versions.randomElement(using: &rng) ?? versions[0]
        }
    }

    private static let appSpecs: [AppSpec] = [
        AppSpec(
            name: "Acme", bundleID: "io.acme.app", platform: "iOS",
            devices: ["iPhone17,2", "iPhone16,1", "iPhone15,3", "iPhone14,5", "iPad14,3"],
            versions: [("2.5.0", "415"), ("2.4.0", "410"), ("2.3.1", "402"), ("2.2.4", "388")],
            betaVersion: ("2.5.0", "415"),
            activeDevices: 90, baseDaily: 6, trendSlope: 1.1, dailyNoise: 3
        ),
        AppSpec(
            name: "Acme Lite", bundleID: "io.acme.lite", platform: "iOS",
            devices: ["iPhone16,1", "iPhone15,2", "iPhoneSE3,1"],
            versions: [("1.1.0", "94"), ("1.0.0", "90")],
            betaVersion: nil,
            activeDevices: 55, baseDaily: 3, trendSlope: 0.4, dailyNoise: 2
        ),
        AppSpec(
            name: "Acme TV", bundleID: "io.acme.tv", platform: "tvOS",
            devices: ["AppleTV14,1", "AppleTV11,1"],
            versions: [("3.0.1", "12"), ("3.0.0", "10")],
            betaVersion: nil,
            activeDevices: 30, baseDaily: 2, trendSlope: -0.2, dailyNoise: 1
        ),
    ]

    private static let osVersions = ["27.0", "26.1", "18.6"]

    // MARK: - Crash templates

    private struct Template {
        let kind: DiagnosticKind
        let exceptionType: Int?
        let signal: Int?
        let terminationReason: String?
        let terminationCategory: String?
        let objcExceptionName: String?
        let vmRegion: String?
        let hangSeconds: Double?
        let cpuSeconds: Double?
        let writesBytes: Double?
        let launchSeconds: Double?
        let frames: [(binary: String, offset: UInt64)]
        let breadcrumbs: [(Double, String)]
        let weight: Int
    }

    private static let templates: [Template] = [
        Template(
            kind: .crash, exceptionType: 0, signal: 6,
            terminationReason: "Namespace SIGNAL, Code 6", terminationCategory: nil,
            objcExceptionName: "NSInvalidArgumentException", vmRegion: nil,
            hangSeconds: nil, cpuSeconds: nil, writesBytes: nil, launchSeconds: nil,
            frames: [("Acme", 0x88), ("Acme", 0x1a04), ("UIKitCore", 0x2a11c), ("libdispatch", 0x1a08)],
            breadcrumbs: [(0, "app.launch"), (2.3, "user.tap checkout"), (2.4, "net.request /promo"), (2.4, "error discount:null")],
            weight: 34
        ),
        Template(
            kind: .crash, exceptionType: 1, signal: 11,
            terminationReason: "Namespace SIGNAL, Code 11", terminationCategory: "badAccess",
            objcExceptionName: nil, vmRegion: "__TEXT 0x1040 (unmapped)",
            hangSeconds: nil, cpuSeconds: nil, writesBytes: nil, launchSeconds: nil,
            frames: [("Acme", 0x1c4), ("Acme", 0x8f20), ("UIKitCore", 0x2a11c), ("libdispatch", 0x1a08)],
            breadcrumbs: [(0, "app.launch"), (1.1, "user.scroll feed")],
            weight: 24
        ),
        Template(
            kind: .hang, exceptionType: nil, signal: nil,
            terminationReason: nil, terminationCategory: nil, objcExceptionName: nil, vmRegion: nil,
            hangSeconds: 6.2, cpuSeconds: nil, writesBytes: nil, launchSeconds: nil,
            frames: [("Acme", 0x40), ("UIKitCore", 0x9110), ("CoreFoundation", 0x4a2)],
            breadcrumbs: [(0, "app.launch"), (3.0, "user.open feed")],
            weight: 16
        ),
        Template(
            kind: .cpuException, exceptionType: nil, signal: nil,
            terminationReason: nil, terminationCategory: nil, objcExceptionName: nil, vmRegion: nil,
            hangSeconds: nil, cpuSeconds: 182, writesBytes: nil, launchSeconds: nil,
            frames: [("Acme", 0x210), ("AVFoundation", 0x11c0)],
            breadcrumbs: [],
            weight: 10
        ),
        Template(
            kind: .diskWriteException, exceptionType: nil, signal: nil,
            terminationReason: nil, terminationCategory: nil, objcExceptionName: nil, vmRegion: nil,
            hangSeconds: nil, cpuSeconds: nil, writesBytes: 1_200_000_000, launchSeconds: nil,
            frames: [("Acme", 0x18), ("Foundation", 0x77a)],
            breadcrumbs: [],
            weight: 8
        ),
        Template(
            kind: .appLaunch, exceptionType: nil, signal: nil,
            terminationReason: nil, terminationCategory: nil, objcExceptionName: nil, vmRegion: nil,
            hangSeconds: nil, cpuSeconds: nil, writesBytes: nil, launchSeconds: 22.4,
            frames: [("Acme", 0x0c), ("UIKitCore", 0x3310)],
            breadcrumbs: [],
            weight: 4
        ),
        Template(
            kind: .memoryException, exceptionType: nil, signal: nil,
            terminationReason: nil, terminationCategory: "memoryResourceLimit",
            objcExceptionName: nil, vmRegion: nil,
            hangSeconds: nil, cpuSeconds: nil, writesBytes: nil, launchSeconds: nil,
            frames: [("Acme", 0x5d0), ("ImageIO", 0x22a)],
            breadcrumbs: [(0, "app.launch"), (8.0, "user.open gallery")],
            weight: 4
        ),
    ]

    private static func weightedTemplate(_ rng: inout SystemRandomNumberGenerator) -> Template {
        let total = templates.reduce(0) { $0 + $1.weight }
        var roll = Int.random(in: 0..<total, using: &rng)
        for template in templates {
            if roll < template.weight { return template }
            roll -= template.weight
        }
        return templates[0]
    }

    // MARK: - DTO builders

    private static func diagnostic(for template: Template) -> Diagnostic {
        Diagnostic(
            kind: template.kind,
            terminationReason: template.terminationReason,
            terminationCategory: template.terminationCategory,
            exceptionType: template.exceptionType,
            exceptionCode: template.exceptionType == nil ? nil : 0,
            signal: template.signal,
            virtualMemoryRegionInfo: template.vmRegion,
            objcExceptionName: template.objcExceptionName,
            objcExceptionClassName: template.objcExceptionName,
            hangDurationSeconds: template.hangSeconds,
            totalCPUTimeSeconds: template.cpuSeconds,
            totalSampledTimeSeconds: template.cpuSeconds.map { $0 * 1.1 },
            writesCausedBytes: template.writesBytes,
            launchDurationSeconds: template.launchSeconds,
            callStackTree: tree(template.frames),
            breadcrumbs: template.breadcrumbs.isEmpty ? nil
                : template.breadcrumbs.map { Breadcrumb(sessionOffsetSeconds: $0.0, message: $0.1) }
        )
    }

    /// A single attributed thread whose frames nest depth-first, matching how
    /// the SDK maps MetricKit's tree. Frame binaries key into `binaryInfo`.
    private static func tree(_ frames: [(binary: String, offset: UInt64)]) -> CallStackTree {
        func build(_ index: Int) -> [CallStackTree.Frame] {
            guard index < frames.count else { return [] }
            let frame = frames[index]
            let sub = build(index + 1)
            return [CallStackTree.Frame(
                binaryUUID: binaryUUID(frame.binary),
                offsetIntoBinaryTextSegment: frame.offset,
                sampleCount: nil,
                subFrames: sub.isEmpty ? nil : sub
            )]
        }
        let info = Dictionary(
            uniqueKeysWithValues: Set(frames.map(\.binary)).map {
                (binaryUUID($0), CallStackTree.BinaryInfo(name: $0))
            }
        )
        return CallStackTree(
            callStackPerThread: true,
            threads: [.init(threadAttributed: true, rootFrames: build(0))],
            binaryInfo: info
        )
    }

    /// A stable canonical-uppercase UUID string per binary name (FNV-1a → hex).
    private static func binaryUUID(_ name: String) -> String {
        var hash: UInt32 = 2_166_136_261
        for scalar in name.unicodeScalars {
            hash = (hash ^ (scalar.value & 0xFF)) &* 16_777_619
        }
        let hex = String(format: "%08X", hash)
        return "\(hex)-0000-4000-8000-000000000000"
    }

    private static func metricsPayload(
        normal: Int, abnormal: Int, memoryLimit: Int,
        _ rng: inout SystemRandomNumberGenerator
    ) -> MetricsPayload {
        MetricsPayload(
            hangTime: HistogramPayload(buckets: [
                .init(lower: 0.0, upper: 0.25, count: Int.random(in: 6...20, using: &rng)),
                .init(lower: 0.25, upper: 0.5, count: Int.random(in: 2...10, using: &rng)),
                .init(lower: 0.5, upper: 1.0, count: Int.random(in: 0...5, using: &rng)),
                .init(lower: 1.0, upper: 2.0, count: Int.random(in: 0...3, using: &rng)),
            ]),
            hitchTime: nil,
            scrollHitchTime: nil,
            applicationResumeTime: HistogramPayload(buckets: [
                .init(lower: 0.0, upper: 0.25, count: Int.random(in: 10...40, using: &rng)),
                .init(lower: 0.25, upper: 0.5, count: Int.random(in: 2...12, using: &rng)),
            ]),
            timeToFirstDraw: HistogramPayload(buckets: [
                .init(lower: 0.0, upper: 0.3, count: Int.random(in: 3...12, using: &rng)),
                .init(lower: 0.3, upper: 0.5, count: Int.random(in: 8...22, using: &rng)),
                .init(lower: 0.5, upper: 1.0, count: Int.random(in: 2...10, using: &rng)),
            ]),
            optimizedTimeToFirstDraw: HistogramPayload(buckets: [
                .init(lower: 0.25, upper: 0.5, count: Int.random(in: 4...14, using: &rng)),
            ]),
            extendedLaunch: HistogramPayload(buckets: [
                .init(lower: 1.0, upper: 2.0, count: Int.random(in: 0...3, using: &rng)),
            ]),
            foregroundTermination: ForegroundTerminationCounts(
                normalTerminationCount: normal,
                memoryLimitTerminationCount: memoryLimit,
                badAccessTerminationCount: Int.random(in: 0...1, using: &rng),
                abnormalTerminationCount: abnormal,
                illegalInstructionTerminationCount: 0,
                watchdogTerminationCount: Int.random(in: 0...1, using: &rng)
            ),
            backgroundTermination: BackgroundTerminationCounts(
                normalTerminationCount: Int.random(in: 8...24, using: &rng),
                memoryLimitTerminationCount: Int.random(in: 0...2, using: &rng),
                highCPUTerminationCount: 0,
                systemPressureTerminationCount: Int.random(in: 0...1, using: &rng),
                badAccessTerminationCount: 0,
                abnormalTerminationCount: Int.random(in: 0...1, using: &rng),
                illegalInstructionTerminationCount: 0,
                watchdogTerminationCount: 0,
                fileLockTerminationCount: 0,
                taskTimeoutTerminationCount: 0
            ),
            cpuTimeSeconds: 120.5,
            cpuInstructionsCount: 9_000_000,
            peakMemoryBytes: 512_000_000,
            suspendedMemoryBytes: nil,
            gpuTimeSeconds: nil,
            metalFrameRate: nil
        )
    }

    /// Marks a couple of the app's most-common groups as resolved / ignored /
    /// regressed so triage states are visible. Signatures are computed the same
    /// way ingest computes them, from the templates' diagnostics.
    private static func seedGroupStates(appID: UUID, on db: Database) async throws {
        // Latest version so a regressed group reads as "reappeared in a build".
        let states: [(Template, GroupState, String?)] = [
            (templates[4], .resolved, "2.3.2"),   // disk-write, fixed
            (templates[5], .ignored, nil),        // launch time, ignored
            (templates[0], .regressed, "2.3.2"),  // NSInvalidArgumentException, came back
        ]
        for (template, state, resolvedIn) in states {
            guard let signature = CrashSignature.compute(for: diagnostic(for: template)) else { continue }
            let row = GroupStateModel()
            row.$app.id = appID
            row.signature = signature
            row.state = state.rawValue
            row.resolvedInAppVersion = resolvedIn
            row.notes = state == .regressed
                ? "Server returns discount:null on expired promos — needs a nil guard in applyPromo."
                : nil
            row.updatedOn = Date()
            try await row.create(on: db)
        }
    }
}
