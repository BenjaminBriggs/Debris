import DebrisModels
import XCTVapor

@testable import App

/// Labels that must say what their figure is: a beta isn't the "latest"
/// release, kinds read as words, and the triage field says what it sets.
final class DashboardLabelTests: DashboardTestCase {
    /// A TestFlight-only latest version wears the Releases page's violet
    /// "beta" pill on the overviews too, and the release card says why its
    /// production figures are dashes — they used to read as missing data
    /// under a teal "latest".
    func testTestFlightOnlyLatestVersionIsLabelledBeta() async throws {
        try await insertCrash(daysAgo: 3, appVersion: "1.0.0")
        let beta = try await insertCrash(daysAgo: 0, appVersion: "2.0.0")
        beta.isTestFlightApp = true
        try await beta.save(on: app.db)
        let cookie = try await login()

        let overview = try await page("/dashboard", cookie: cookie)
        XCTAssertTrue(overview.contains(#"<span class="badge pill-beta">2.0.0 beta</span>"#), overview)
        XCTAssertFalse(overview.contains("2.0.0 latest"))

        let appPage = try await page("/dashboard?app=\(registeredApp.id!.uuidString)", cookie: cookie)
        XCTAssertTrue(appPage.contains(#"<span class="badge pill-beta">beta</span>"#), appPage)
        XCTAssertTrue(appPage.contains("Only TestFlight builds have reported this version"))
    }

    func testProductionLatestVersionKeepsTheLatestPill() async throws {
        try await insertCrash(daysAgo: 0, appVersion: "2.0.0")
        let cookie = try await login()

        let overview = try await page("/dashboard", cookie: cookie)
        XCTAssertTrue(overview.contains(#"<span class="badge pill-latest">2.0.0 latest</span>"#), overview)
        // The page's Notes say which figures are production-only.
        XCTAssertTrue(overview.contains("Rates and crash counts are production builds"))

        let appPage = try await page("/dashboard?app=\(registeredApp.id!.uuidString)", cookie: cookie)
        XCTAssertFalse(appPage.contains("pill-beta"))
        XCTAssertTrue(appPage.contains("Rates and the ledger are production builds"))
    }

    /// Raw values stay identifiers (filter values, CSS classes); people read
    /// the display names.
    func testKindsReadAsWordsNotEnumCases() async throws {
        XCTAssertEqual(DiagnosticKind.cpuException.displayName, "CPU exception")
        XCTAssertEqual(DiagnosticKind.displayName(for: "memoryException"), "out of memory")
        XCTAssertEqual(DiagnosticKind.displayName(for: "appLaunch"), "slow launch")
        // A kind from a newer SDK shows as itself rather than vanishing.
        XCTAssertEqual(DiagnosticKind.displayName(for: "futureKind"), "futureKind")

        try await insertCrash()
        let crashes = try await page(
            "/dashboard/crashes?app=\(registeredApp.id!.uuidString)", cookie: try await login())
        XCTAssertTrue(crashes.contains(#"value="cpuException""#))
        XCTAssertTrue(crashes.contains(">CPU exception</option>"), crashes)
        XCTAssertFalse(crashes.contains(">cpuException<"))
        XCTAssertFalse(crashes.contains(">diskWriteException<"))
    }

    /// At phone width group tables restack into title / kind, state, count /
    /// trend rows (styles.css, `table.group-table`); the cells the CSS places
    /// must keep their classes on both tables that list groups.
    func testGroupTablesCarryThePhoneLayoutHooks() async throws {
        try await insertCrash()
        let cookie = try await login()
        let appID = registeredApp.id!.uuidString
        for path in ["/dashboard/groups?app=\(appID)", "/dashboard?app=\(appID)"] {
            let html = try await page(path, cookie: cookie)
            XCTAssertTrue(html.contains(#"<table class="group-table">"#), path)
            XCTAssertTrue(html.contains(#"<td class="g-kind">"#), path)
            XCTAssertTrue(html.contains(#"<td class="num g-count">"#), path)
            XCTAssertTrue(html.contains(#"<td class="trend-cell">"#), path)
        }
        let groups = try await page("/dashboard/groups?app=\(appID)", cookie: cookie)
        XCTAssertTrue(groups.contains(#"<td class="g-state">"#))
    }

    /// The version field is the Resolve action's input, not the group's
    /// current resolution — it sat under "resolved in 2.3.2" reading
    /// "Fixed in version 2.5.0".
    func testTriageVersionFieldSaysWhatItSets() async throws {
        try await insertCrash(appVersion: "3.0.0")
        let signature = try XCTUnwrap(CrashSignature.compute(for: try crashReport().diagnostics[0]))
        let html = try await page(
            "/dashboard/groups/\(signature)?app=\(registeredApp.id!.uuidString)", cookie: try await login())
        XCTAssertTrue(html.contains("Resolve in version"))
        XCTAssertTrue(html.contains(#"name="version" value="3.0.0""#))
        XCTAssertTrue(html.contains("A report from any later version reopens the group."))
        XCTAssertFalse(html.contains("Fixed in version"))
    }
}
