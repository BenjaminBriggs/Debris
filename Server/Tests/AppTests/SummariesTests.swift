import DebrisModels
import Fluent
import PostgresNIO
import SQLKit
import XCTVapor

@testable import App

/// The daily summaries must say exactly what the raw reports say, and stay
/// right when days close, raw rows go and tokens are erased.
final class SummariesTests: DashboardTestCase {
    var sql: any SQLDatabase { app.db as! any SQLDatabase }

    struct Labelled: Decodable, Equatable {
        let label: String
        let count: Int
    }

    func rows(_ query: SQLQueryString) async throws -> [Labelled] {
        try await sql.raw("SELECT label, count FROM (\(query)) q ORDER BY label").all(decoding: Labelled.self)
    }

    func count(_ table: String, where condition: String = "TRUE") async throws -> Int {
        struct Row: Decodable { let count: Int }
        return try await sql.raw(
            "SELECT count(*)::int AS count FROM \(ident: table) WHERE \(unsafeRaw: condition)"
        ).first(decoding: Row.self)?.count ?? 0
    }

    /// Two apps, 45 days, every nullable column sometimes NULL, three sample
    /// rates, both channels.
    func insertVariedReports(reports: Int, metrics: Int, seed: UInt64 = 7) async throws -> AppModel {
        struct Generator: RandomNumberGenerator {
            var state: UInt64
            mutating func next() -> UInt64 {
                state &+= 0x9E37_79B9_7F4A_7C15
                var z = state
                z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
                z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
                return z ^ (z >> 31)
            }
        }
        var random = Generator(state: seed)
        let other = AppModel(name: "Other", bundleID: "com.example.other")
        try await other.create(on: app.db)
        let tokens = (0..<30).map { _ in UUID() }
        let rates: [Double?] = [nil, 0.1, 0.3]
        // One rate per token, as on a real phone.
        func rate(_ token: UUID?) -> Double? {
            token.flatMap { tokens.firstIndex(of: $0) }.flatMap { rates[$0 % 3] }
        }
        for _ in 0..<reports {
            let model = CrashReportModel()
            let token = Bool.random(using: &random) ? tokens.randomElement(using: &random) : nil
            model.clientReportID = UUID()
            model.diagnosticIndex = 0
            model.$app.id = Int.random(in: 0..<4, using: &random) == 0 ? other.id! : registeredApp.id!
            model.kind = DiagnosticKind.allCases.randomElement(using: &random)!.rawValue
            model.appVersion = ["1.0", "1.1", "2.0"].randomElement(using: &random)!
            model.buildNumber = ["1", "2"].randomElement(using: &random)!
            model.osVersion = ["26.4", "27.0", "27.1"].randomElement(using: &random)!
            model.platform = ["iOS", "tvOS", nil].randomElement(using: &random)!
            model.deviceModel = ["iPhone17,1", "iPad15,3"].randomElement(using: &random)!
            model.isTestFlightApp = [true, false, nil].randomElement(using: &random)!
            model.installToken = token
            model.sampleRate = rate(token)
            model.signature = ["A", "B", "C", "D", nil].randomElement(using: &random)!
            let day = TestFixtures.utcDay(daysAgo: Int.random(in: 0..<45, using: &random))
            (model.windowStart, model.windowEnd, model.receivedOn) = (day, day, day)
            model.diagnosticRaw = Diagnostic(kind: .crash, callStackTree: TestFixtures.emptyTree)
            try await model.create(on: app.db)
        }
        for _ in 0..<metrics {
            let token = Bool.random(using: &random) ? tokens.randomElement(using: &random) : nil
            var report = TestFixtures.metricsReport(
                installToken: token,
                metrics: TestFixtures.metricsPayload(
                    fgNormal: Int.random(in: 0..<20, using: &random), fgMemoryLimit: 1,
                    fgAbnormal: Int.random(in: 0..<3, using: &random)))
            report.sampleRate = rate(token)
            report.appVersion = ["1.0", "1.1", "2.0", nil].randomElement(using: &random)!
            report.isTestFlightApp = [true, false, nil].randomElement(using: &random)!
            let model = MetricsReportModel(
                report: report,
                appID: Int.random(in: 0..<4, using: &random) == 0 ? other.id! : registeredApp.id!)
            model.receivedOn = TestFixtures.utcDay(daysAgo: Int.random(in: 0..<45, using: &random))
            try await model.create(on: app.db)
        }
        return other
    }

    // MARK: - Same answers as the raw reports

    func testSummariesAnswerWhatTheRawReportsSay() async throws {
        let other = try await insertVariedReports(reports: 250, metrics: 120)
        try await Summaries.rebuildEverything(on: app.db)
        let weight = "round(sum(1.0 / COALESCE(sample_rate, 1)))::bigint"

        for appID in [registeredApp.id!, other.id!] {
            let day = Date.ISO8601FormatStyle(dateSeparator: .dash).year().month().day()
            let perDay = try await StatsQueries.crashesPerDay(on: app.db, appID: appID)
                .map { Labelled(label: $0.day.formatted(day), count: $0.count) }
            let rawPerDay = try await rows(
                """
                SELECT received_on::text AS label, \(unsafeRaw: weight) AS count FROM crash_reports
                WHERE app_id = \(bind: appID) AND received_on > CURRENT_DATE - 30 GROUP BY received_on
                """)
            XCTAssertEqual(perDay, rawPerDay)

            func labelled(_ counts: [StatsQueries.LabelCount]) -> [Labelled] {
                counts.map { Labelled(label: $0.label, count: $0.count) }.sorted { $0.label < $1.label }
            }
            let kinds = labelled(try await StatsQueries.countsByKind(on: app.db, appID: appID))
            let devices = labelled(try await StatsQueries.countsByDevice(on: app.db, appID: appID))
            let versions = labelled(try await StatsQueries.countsByVersion(on: app.db, appID: appID))
            let systems = labelled(try await StatsQueries.osVersionCounts(on: app.db, appID: appID, major: false))
            for (summarized, column) in [
                (kinds, "kind"), (devices, "device_model"), (versions, "app_version"),
                (systems, "COALESCE(platform, 'iOS') || ' ' || os_version"),
            ] {
                let raw = try await rows(
                    """
                    SELECT \(unsafeRaw: column) AS label, \(unsafeRaw: weight) AS count FROM crash_reports
                    WHERE app_id = \(bind: appID) GROUP BY \(unsafeRaw: column)
                    """)
                XCTAssertEqual(summarized, raw.sorted { $0.label < $1.label }, column)
            }

            let groups = try await StatsQueries.groups(on: app.db, filter: .all, appID: appID)
            let rawGroups = try await rows(
                """
                SELECT signature AS label, \(unsafeRaw: weight) AS count FROM crash_reports
                WHERE app_id = \(bind: appID) AND signature IS NOT NULL GROUP BY signature
                """)
            XCTAssertEqual(
                groups.map { Labelled(label: $0.signature, count: $0.count) }.sorted { $0.label < $1.label },
                rawGroups)

            let users = try await StatsQueries.usersPerGroup(
                on: app.db, signatures: groups.map(\.signature), appID: appID)
            let rawUsers = try await rows(
                """
                SELECT signature AS label, round(sum(w))::bigint AS count FROM (
                    SELECT signature, min(1.0 / COALESCE(sample_rate, 1)) AS w FROM crash_reports
                    WHERE app_id = \(bind: appID) AND signature IS NOT NULL AND install_token IS NOT NULL
                      AND received_on > CURRENT_DATE - 30 GROUP BY signature, install_token
                ) tokens GROUP BY signature
                """)
            XCTAssertEqual(
                users.map { Labelled(label: $0.key, count: $0.value.estimated) }.sorted { $0.label < $1.label },
                rawUsers)

            let sums = try await MetricsQueries.terminationSums(on: app.db, appID: appID)
            let rawSums = try await rows(
                """
                SELECT 'sessions' AS label, round(sum((
                    (payload#>>'{foregroundTermination,normalTerminationCount}')::bigint
                    + (payload#>>'{foregroundTermination,memoryLimitTerminationCount}')::bigint
                    + (payload#>>'{foregroundTermination,abnormalTerminationCount}')::bigint
                    + (payload#>>'{foregroundTermination,badAccessTerminationCount}')::bigint
                    + (payload#>>'{foregroundTermination,illegalInstructionTerminationCount}')::bigint
                    + (payload#>>'{foregroundTermination,watchdogTerminationCount}')::bigint
                ) / COALESCE(sample_rate, 1)))::bigint AS count
                FROM metrics_reports
                WHERE app_id = \(bind: appID) AND COALESCE(is_testflight_app, FALSE) = FALSE
                  AND received_on > CURRENT_DATE - 30
                """)
            XCTAssertEqual([Labelled(label: "sessions", count: sums.sessions)], rawSums)
        }

        let people = try await StatsQueries.userCounts(on: app.db)
        let rawPeople = try await rows(
            """
            SELECT app_id::text AS label, round(sum(w))::bigint AS count FROM (
                SELECT app_id, install_token, min(w) AS w FROM (
                    SELECT app_id, install_token, 1.0 / COALESCE(sample_rate, 1) AS w FROM metrics_reports
                    WHERE install_token IS NOT NULL AND COALESCE(is_testflight_app, FALSE) = FALSE
                      AND received_on > CURRENT_DATE - 30
                ) seen GROUP BY app_id, install_token
            ) tokens GROUP BY app_id
            """)
        for row in rawPeople {
            let counted = try XCTUnwrap(people[XCTUnwrap(UUID(uuidString: row.label))])
            // The union adds crash-only devices, so it is never the smaller.
            XCTAssertGreaterThanOrEqual(counted.active, row.count)
            XCTAssertLessThanOrEqual(counted.crashed, counted.active)
        }
    }

    /// Rebuilding a day replaces its figures; it never adds to them.
    func testRebuildingTwiceChangesNothing() async throws {
        _ = try await insertVariedReports(reports: 60, metrics: 30)
        try await Summaries.rebuildEverything(on: app.db)
        let before = try await StatsQueries.groups(on: app.db, filter: .all).map(\.count)
        let terms = try await count("group_terms")
        try await Summaries.rebuildEverything(on: app.db)
        try await Summaries.rebuild(.day(UTCDay.today()), on: app.db)
        let after = try await StatsQueries.groups(on: app.db, filter: .all).map(\.count)
        XCTAssertEqual(before, after)
        let termsAfter = try await count("group_terms")
        XCTAssertEqual(terms, termsAfter)
    }

    /// Two rebuilds of one day at once used to be able to each delete the old
    /// rows and each insert new ones.
    func testRebuildsOfOneDayDoNotDouble() async throws {
        for _ in 0..<20 { try await insertCrash(installToken: UUID()) }
        let database = app.db
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask { try await Summaries.rebuild(.day(UTCDay.today()), on: database) }
            }
            try await group.waitForAll()
        }
        let perDay = try await StatsQueries.crashesPerDay(on: app.db)
        XCTAssertEqual(perDay.map(\.count), [20])
    }

    // MARK: - Refreshing

    func testRefreshClosesPastDaysAndKeepsTodayOpen() async throws {
        try await insertCrash(daysAgo: 3)
        try await insertCrash(daysAgo: 1)
        try await insertCrash()
        let noon = UTCDay.today().addingTimeInterval(12 * 3600)
        let pending = try await SummaryRefresher.pendingDays(now: noon, on: app.db)
        XCTAssertEqual(pending, [1, 2, 3].map { TestFixtures.utcDay(daysAgo: $0) })

        let ran = try await SummaryRefresher.refresh(now: noon, on: app.db, logger: app.logger)
        XCTAssertTrue(ran)
        let left = try await SummaryRefresher.pendingDays(now: noon, on: app.db)
        XCTAssertEqual(left, [])
        let closed = try await count("summary_days", where: "closed")
        XCTAssertEqual(closed, 3)
        let todayOpen = try await count("summary_days", where: "day = CURRENT_DATE AND NOT closed")
        XCTAssertEqual(todayOpen, 1)
        let perDay = try await StatsQueries.crashesPerDay(on: app.db)
        XCTAssertEqual(perDay.map(\.count), [1, 1, 1])
    }

    /// An upload being stored at midnight can still land in yesterday.
    func testYesterdayStaysOpenForTenMinutes() async throws {
        try await insertCrash(daysAgo: 1)
        let midnight = UTCDay.today()
        let early = try await SummaryRefresher.pendingDays(now: midnight.addingTimeInterval(5 * 60), on: app.db)
        XCTAssertEqual(early, [])
        let later = try await SummaryRefresher.pendingDays(now: midnight.addingTimeInterval(11 * 60), on: app.db)
        XCTAssertEqual(later, [TestFixtures.utcDay(daysAgo: 1)])
    }

    func testOnlyOneProcessRefreshesAtATime() async throws {
        // Another connection, as another process would be.
        let holder = try await PostgresConnection.connect(
            on: app.eventLoopGroup.any(),
            configuration: try XCTUnwrap(app.postgresConfiguration).coreConfiguration,
            id: 99, logger: app.logger)
        try await holder.query("SELECT pg_advisory_lock(\(SummaryRefresher.lockKey))", logger: app.logger)
        let refused = try await SummaryRefresher.refresh(on: app.db, logger: app.logger)
        XCTAssertFalse(refused)
        try await holder.close()
        let ran = try await SummaryRefresher.refresh(on: app.db, logger: app.logger)
        XCTAssertTrue(ran)
    }

    func testHowOftenTodayIsRebuiltFollowsWhatItCosts() {
        let now = UTCDay.today().addingTimeInterval(12 * 3600)
        func state(tookMS: Int, secondsAgo: Double, day: Date? = nil) -> SummaryRefresher.State {
            .init(
                refreshedAt: now.addingTimeInterval(-secondsAgo), tookMS: tookMS,
                day: day ?? UTCDay.today(), dayRows: 1)
        }
        XCTAssertTrue(SummaryRefresher.isDueForPage(nil, now: now))
        XCTAssertTrue(SummaryRefresher.isDueForLoop(nil, now: now))
        // A small server: every page is live.
        XCTAssertTrue(SummaryRefresher.isDueForPage(state(tookMS: 20, secondsAgo: 1), now: now))
        XCTAssertFalse(SummaryRefresher.isDueForPage(state(tookMS: 20, secondsAgo: 0.1), now: now))
        // A big one: pages never wait, the loop does it at 2% of a core.
        XCTAssertFalse(SummaryRefresher.isDueForPage(state(tookMS: 8_000, secondsAgo: 3_000), now: now))
        XCTAssertFalse(SummaryRefresher.isDueForLoop(state(tookMS: 8_000, secondsAgo: 399), now: now))
        XCTAssertTrue(SummaryRefresher.isDueForLoop(state(tookMS: 8_000, secondsAgo: 401), now: now))
        XCTAssertEqual(SummaryRefresher.interval(tookMS: 0), 60)
        XCTAssertEqual(SummaryRefresher.interval(tookMS: 600_000), 3_600)
        // A new day is due whatever the interval says.
        XCTAssertTrue(SummaryRefresher.isDueForLoop(
            state(tookMS: 8_000, secondsAgo: 1, day: TestFixtures.utcDay(daysAgo: 1)), now: now))
    }

    func testPagesSayWhenTheirFiguresAreNotCurrent() {
        let now = Date()
        XCTAssertEqual(FreshnessTag.text(refreshedAt: now, pendingDays: 0, now: now), "")
        XCTAssertEqual(FreshnessTag.text(refreshedAt: nil, pendingDays: 1, now: now), "")
        XCTAssertEqual(
            FreshnessTag.text(refreshedAt: now.addingTimeInterval(-720), pendingDays: 0, now: now),
            "Figures are from 12 minutes ago.")
        XCTAssertTrue(FreshnessTag.text(refreshedAt: nil, pendingDays: 90, now: now).contains("90 earlier days"))
    }

    // MARK: - Raw rows leave, totals stay

    func testRawMetricsGoOnceTheirDayIsClosed() async throws {
        for daysAgo in [0, 5, 20, 20] {
            let model = MetricsReportModel(
                report: TestFixtures.metricsReport(
                    installToken: UUID(),
                    metrics: TestFixtures.metricsPayload(fgNormal: 10, fgMemoryLimit: 0, fgAbnormal: 0)),
                appID: registeredApp.id!)
            model.receivedOn = TestFixtures.utcDay(daysAgo: daysAgo)
            try await model.create(on: app.db)
        }
        // Not added up yet: nothing may go.
        let early = try await Retention.purgeRawMetrics(olderThanDays: 14, on: app.db)
        XCTAssertEqual(early, 0)

        try await SummaryRefresher.refresh(on: app.db, logger: app.logger)
        let purged = try await Retention.purgeRawMetrics(olderThanDays: 14, batchRows: 1, on: app.db)
        XCTAssertEqual(purged, 2)
        let left = try await MetricsReportModel.query(on: app.db).count()
        XCTAssertEqual(left, 2)

        // A rebuild by hand can't lower a day whose raw rows are gone.
        try await Summaries.rebuildEverything(on: app.db)
        let sums = try await MetricsQueries.terminationSums(on: app.db, appID: registeredApp.id!)
        XCTAssertEqual(sums.sessions, 40)
        let histograms = try await MetricsQueries.mergedHistograms(on: app.db, appID: registeredApp.id!)
        XCTAssertNotNil(histograms.hangTime)
        // And those devices still count as users.
        let users = try await StatsQueries.userCounts(on: app.db)
        XCTAssertEqual(users[registeredApp.id!]?.active, 4)
    }

    func testRawMetricsDaysStayInsideRetention() {
        XCTAssertEqual(Retention.rawMetricsDays(nil, retentionDays: 180), 14)
        XCTAssertEqual(Retention.rawMetricsDays("0", retentionDays: 180), 2)
        XCTAssertEqual(Retention.rawMetricsDays("400", retentionDays: 180), 180)
        XCTAssertEqual(Retention.rawMetricsDays("often", retentionDays: 180), 14)
    }

    /// The retention promise covers what was derived from a report too.
    func testSummariesAgeOutWithTheReports() async throws {
        let old = UUID(), recent = UUID()
        try await insertCrash(daysAgo: 200, signal: 6, installToken: old)
        try await insertCrash(daysAgo: 2, installToken: recent)
        try await SummaryRefresher.refresh(on: app.db, logger: app.logger)
        let groupsBefore = try await count("crash_groups")
        XCTAssertEqual(groupsBefore, 2)

        await Retention.runScheduledPass(days: 180, months: 6, on: app.db, logger: app.logger)
        for table in ["group_daily", "environment_daily", "summary_days"] {
            let stale = try await count(table, where: "day < CURRENT_DATE - 179")
            XCTAssertEqual(stale, 0, table)
        }
        let groups = try await count("crash_groups")
        XCTAssertEqual(groups, 1)
        let terms = try await count("group_terms", where: "last_seen < CURRENT_DATE - 179")
        XCTAssertEqual(terms, 0)
        let outcome = try await XCTUnwrapAsync(await RetentionState.load(on: app.db))
        XCTAssertTrue(outcome.ok, outcome.failure ?? "")
    }

    func testInstallTokensGoAfterThirtyDays() async throws {
        try await insertCrash(daysAgo: 1, installToken: UUID())
        try await sql.raw(
            """
            INSERT INTO install_tokens (app_id, install_token, metrics_on, metrics_weight)
            VALUES (\(bind: registeredApp.id!), \(bind: UUID()), CURRENT_DATE - 30, 1)
            """
        ).run()
        try await SummaryRefresher.refresh(on: app.db, logger: app.logger)
        try await Summaries.purge(before: Retention.cutoff(olderThanDays: 180), on: app.db)
        let left = try await count("install_tokens")
        XCTAssertEqual(left, 1)
        // A shorter purge by hand takes the tokens of the reports it deletes.
        try await insertCrash(daysAgo: 12, installToken: UUID())
        try await Summaries.rebuildEverything(on: app.db)
        try await Summaries.purge(before: Retention.cutoff(olderThanDays: 10), on: app.db)
        let recent = try await count("install_tokens")
        XCTAssertEqual(recent, 1)
    }

    /// An operator who starts keeping metrics from one device in ten must
    /// not see the fleet double for a month.
    func testChangingTheRateDoesNotCountTheFleetTwice() async throws {
        let tokens = (0..<100).map { _ in UUID() }
        for (index, token) in tokens.enumerated() {
            for (daysAgo, rate) in [(3, nil), (1, 0.1)] where rate == nil || index < 10 {
                var report = TestFixtures.metricsReport(installToken: token)
                report.sampleRate = rate
                let model = MetricsReportModel(report: report, appID: registeredApp.id!)
                model.receivedOn = TestFixtures.utcDay(daysAgo: daysAgo)
                try await model.create(on: app.db)
            }
        }
        try await SummaryRefresher.refresh(on: app.db, logger: app.logger)
        let users = try await XCTUnwrapAsync(await StatsQueries.userCounts(on: app.db)[registeredApp.id!])
        XCTAssertEqual(users.active, 100)
    }

    /// Stored before the range check, they used to stop every later day.
    func testCountsAsWideAsTheyCanBeStillAddUp() async throws {
        let model = MetricsReportModel(
            report: TestFixtures.metricsReport(
                installToken: UUID(),
                metrics: TestFixtures.metricsPayload(
                    fgNormal: .max, fgMemoryLimit: .max, fgAbnormal: 0)),
            appID: registeredApp.id!)
        try await model.create(on: app.db)
        try await Summaries.rebuildEverything(on: app.db)
        let rebuilt = try await count("metrics_daily")
        XCTAssertEqual(rebuilt, 1)
    }

    /// During a rolling upgrade the previous version still counts uploads in
    /// the old table; today has to keep moving.
    func testUploadsThroughAnOlderProcessAreNoticed() async throws {
        try await SummaryRefresher.refresh(on: app.db, logger: app.logger)
        try await insertCrash()
        try await sql.raw(
            """
            INSERT INTO ingest_quotas (id, app_id, day, rows, bytes)
            VALUES (\(bind: UUID()), \(bind: registeredApp.id!), CURRENT_DATE, 1, 100)
            """
        ).run()
        try await SummaryRefresher.refresh(on: app.db, logger: app.logger)
        let groups = try await count("crash_groups")
        XCTAssertEqual(groups, 1)
    }

    /// Erasing a token takes back everything its reports added.
    func testErasingATokenLowersTheFigures() async throws {
        let target = UUID()
        var mine = try crashReport(installToken: target)
        mine.diagnostics[0].terminationReason = "only on this phone"
        try await postReports([mine])
        try await insertCrash(daysAgo: 4, installToken: target)
        try await insertCrash(daysAgo: 4, installToken: UUID())
        let metrics = TestFixtures.metricsReport(installToken: target)
        try await postMetrics([metrics])
        try await Summaries.rebuildEverything(on: app.db)
        let listed = try await TokenAudit.collect(token: target, on: app.db)
        XCTAssertEqual(listed.count(where: { $0.table == "install_tokens" }), 1)

        _ = try await TokenAudit.purge(token: target, on: app.db)
        let perDay = try await StatsQueries.crashesPerDay(on: app.db)
        XCTAssertEqual(perDay.map(\.count), [1])
        let terms = try await count("group_terms", where: "term = 'only on this phone'")
        XCTAssertEqual(terms, 0)
        let sums = try await MetricsQueries.terminationSums(on: app.db, appID: registeredApp.id!)
        XCTAssertEqual(sums.sessions, 0)
        let groups = try await StatsQueries.groups(on: app.db)
        XCTAssertEqual(groups.map(\.count), [1])
        let remaining = try await TokenAudit.collect(token: target, on: app.db)
        XCTAssertEqual(remaining.count, 0)
    }

    // MARK: - Split sampling

    /// Every crash, metrics from one device in ten: the ten devices that
    /// crashed without sending metrics are already in the estimate.
    func testCrashOnlyDevicesDoNotInflateASampledFleet() async throws {
        for _ in 0..<10 {
            var report = TestFixtures.metricsReport(installToken: UUID())
            report.sampleRate = 0.1
            try await postMetrics([report])
        }
        for _ in 0..<10 {
            try await insertCrash(installToken: UUID())
        }
        try await Summaries.rebuildEverything(on: app.db)
        let users = try await XCTUnwrapAsync(await StatsQueries.userCounts(on: app.db)[registeredApp.id!])
        XCTAssertEqual(users.active, 100)
        XCTAssertEqual(users.crashed, 10)
    }

    // MARK: - Pages

    func testASearchFindsGroupsAndTheirReports() async throws {
        var odd = try crashReport(signal: 5)
        odd.diagnostics[0].terminationReason = "Watchdog 100%_sure"
        try await postReports([odd, try crashReport()])
        let cookie = try await login()
        let id = registeredApp.id!.uuidString
        let groups = try await page("/dashboard/groups?app=\(id)&q=100%25_SURE", cookie: cookie)
        XCTAssertTrue(groups.contains("SIGTRAP"))
        XCTAssertFalse(groups.contains("SIGSEGV"))
        let crashes = try await page("/dashboard/crashes?app=\(id)&q=watchdog", cookie: cookie)
        XCTAssertTrue(crashes.contains("SIGTRAP"))
        XCTAssertFalse(crashes.contains("Signal SIGSEGV"))
        let nothing = try await page("/dashboard/crashes?app=\(id)&q=nowhere", cookie: cookie)
        XCTAssertFalse(nothing.contains("SIGTRAP"))
    }

    /// Postgres stops a page's query; the reader gets a page that says so.
    func testAStoppedQueryIsAPageNotAnError() async throws {
        app.grouped(SlowPageMiddleware()).get("slow") { request -> HTTPStatus in
            let sql = request.dashboardDB as! any SQLDatabase
            try await sql.raw("SET statement_timeout = 50").run()
            try await sql.raw("SELECT pg_sleep(2)").run()
            return .ok
        }
        let html = try await page("/slow", cookie: "", expect: .serviceUnavailable)
        XCTAssertTrue(html.contains("This page took too long"))
    }

    func testDashboardConnectionsCarryTheLimit() async throws {
        struct Row: Decodable { let limit: String }
        let pages = try await (app.databases.database(
            .dashboard, logger: app.logger, on: app.eventLoopGroup.next()) as? any SQLDatabase)?
            .raw("SELECT current_setting('statement_timeout') AS limit").first(decoding: Row.self)
        XCTAssertEqual(pages?.limit, "30s")
        let uploads = try await sql.raw("SELECT current_setting('statement_timeout') AS limit")
            .first(decoding: Row.self)
        XCTAssertEqual(uploads?.limit, "0")
    }
}
