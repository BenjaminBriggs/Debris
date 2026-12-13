import DebrisModels
import Fluent
import XCTVapor

@testable import App

/// A group is (app, signature). Triage state used to fold by signature
/// across apps: resolving wrote a row for every app sharing it, reopening
/// deleted them all, and the list showed the "worst" state of any app.
/// Since a non-fatal's signature is just a hash of its developer-set key,
/// app A's public ingest key could mint app B's signature and flip B's
/// resolved group to "regressed".
final class CrossAppTriageTests: DashboardTestCase {
    var other: AppModel!

    override func setUp() async throws {
        try await super.setUp()
        other = AppModel(name: "Other", bundleID: "com.example.other")
        try await other.create(on: app.db)
    }

    override func tearDown() async throws {
        other = nil
        try await super.tearDown()
    }

    func nonFatal(bundleID: String, version: String, key: String) -> CrashReport {
        CrashReport(
            appBundleID: bundleID, appVersion: version, buildNumber: "1",
            osVersion: "27.0", deviceModel: "iPhone15,3",
            windowStart: Date(timeIntervalSince1970: 1_752_000_000),
            windowEnd: Date(timeIntervalSince1970: 1_752_086_400),
            diagnostics: [Diagnostic(
                kind: .nonFatal, nonFatalMessage: "payment failed", nonFatalKey: key,
                callStackTree: TestFixtures.emptyTree
            )]
        )
    }

    func triage(
        _ signature: String, app scope: UUID?, action: String, version: String? = nil,
        cookie: String, token: String
    ) async throws -> HTTPResponseStatus {
        var status = HTTPResponseStatus.ok
        try await app.test(.POST, "/dashboard/groups/\(signature)/state", beforeRequest: { req in
            req.headers.replaceOrAdd(name: .cookie, value: cookie)
            var form = ["action": action, "csrfToken": token]
            if let scope { form["app"] = scope.uuidString }
            if let version { form["version"] = version }
            try req.content.encode(form, as: .urlEncodedForm)
        }, afterResponse: { res async in
            status = res.status
            if res.status == .seeOther, let scope {
                XCTAssertEqual(
                    res.headers.first(name: .location),
                    "/dashboard/groups/\(signature)?app=\(scope.uuidString)")
            }
        })
        return status
    }

    func state(_ owner: AppModel, _ signature: String) async throws -> String? {
        try await GroupStateModel.query(on: app.db)
            .filter(\.$app.$id == owner.id!)
            .filter(\.$signature == signature)
            .first()?.state
    }

    func testAnotherAppsKeyCannotRegressAResolvedGroup() async throws {
        // B's team owns the "checkout" non-fatal and resolves it in 7.0.
        try await postReports(
            [nonFatal(bundleID: "com.example.other", version: "7.0", key: "checkout")],
            apiKey: other.apiKey)
        let signature = try XCTUnwrap(
            CrashSignature.compute(for: nonFatal(bundleID: "", version: "", key: "checkout").diagnostics[0]))
        let cookie = try await login()
        let token = try await csrfToken(cookie: cookie)
        let resolved = try await triage(
            signature, app: other.id!, action: "resolve", version: "7.0", cookie: cookie, token: token)
        XCTAssertEqual(resolved, .seeOther)

        // A's bundled key mints the same signature at a far newer version.
        let collision = try await postReports(
            [nonFatal(bundleID: "com.example.demo", version: "999.0", key: "checkout")])
        XCTAssertEqual(collision, .accepted)

        let theirs = try await state(other, signature)
        let mine = try await state(registeredApp, signature)
        XCTAssertEqual(theirs, "resolved")
        XCTAssertNil(mine)

        // B's list keeps the group out of the default view; A's shows its own
        // open group; B's detail never counts A's report.
        let theirList = try await page("/dashboard/groups?app=\(other.id!.uuidString)", cookie: cookie)
        XCTAssertFalse(theirList.contains("payment failed"))
        let myList = try await page("/dashboard/groups?app=\(registeredApp.id!.uuidString)", cookie: cookie)
        XCTAssertTrue(myList.contains("payment failed"))
        let theirDetail = try await page(
            "/dashboard/groups/\(signature)?app=\(other.id!.uuidString)", cookie: cookie)
        XCTAssertTrue(theirDetail.contains("1 occurrences"))
        XCTAssertTrue(theirDetail.contains("badge-resolved"))
    }

    func testResolveAndReopenTouchOnlyTheScopedApp() async throws {
        // Identical fixture stacks: one signature, two apps.
        try await postReports([try crashReport(appVersion: "2.3")])
        try await postReports(
            [try crashReport(bundleID: "com.example.other", appVersion: "7.1")], apiKey: other.apiKey)
        let signature = try XCTUnwrap(CrashSignature.compute(for: try crashReport().diagnostics[0]))
        let cookie = try await login()
        let token = try await csrfToken(cookie: cookie)

        _ = try await triage(signature, app: registeredApp.id!, action: "resolve", version: "2.4",
                             cookie: cookie, token: token)
        _ = try await triage(signature, app: other.id!, action: "ignore", cookie: cookie, token: token)
        var mine = try await state(registeredApp, signature)
        var theirs = try await state(other, signature)
        XCTAssertEqual(mine, "resolved")
        XCTAssertEqual(theirs, "ignored")
        let row = try await GroupStateModel.query(on: app.db)
            .filter(\.$app.$id == other.id!).first()
        XCTAssertNil(row?.resolvedInAppVersion)  // A's "2.4" never lands on B

        // B's 7.x reports don't regress A's group resolved in 2.4.
        try await postReports(
            [try crashReport(bundleID: "com.example.other", appVersion: "7.2")], apiKey: other.apiKey)
        mine = try await state(registeredApp, signature)
        XCTAssertEqual(mine, "resolved")

        _ = try await triage(signature, app: registeredApp.id!, action: "reopen", cookie: cookie, token: token)
        mine = try await state(registeredApp, signature)
        theirs = try await state(other, signature)
        XCTAssertNil(mine)
        XCTAssertEqual(theirs, "ignored")
    }

    func testTriageNeedsAnAppThatHasTheGroup() async throws {
        try await postReports([try crashReport()])
        let signature = try XCTUnwrap(CrashSignature.compute(for: try crashReport().diagnostics[0]))
        let cookie = try await login()
        let token = try await csrfToken(cookie: cookie)

        let unscoped = try await triage(signature, app: nil, action: "resolve", cookie: cookie, token: token)
        XCTAssertEqual(unscoped, .badRequest)
        let wrongApp = try await triage(signature, app: other.id!, action: "resolve", cookie: cookie, token: token)
        XCTAssertEqual(wrongApp, .notFound)
        let rows = try await GroupStateModel.query(on: app.db).count()
        XCTAssertEqual(rows, 0)
    }

    func testUnscopedSharedSignatureDetailIsReadOnly() async throws {
        try await postReports([try crashReport()])
        try await postReports([try crashReport(bundleID: "com.example.other")], apiKey: other.apiKey)
        let signature = try XCTUnwrap(CrashSignature.compute(for: try crashReport().diagnostics[0]))
        let cookie = try await login()

        let html = try await page("/dashboard/groups/\(signature)", cookie: cookie)
        XCTAssertTrue(html.contains("2 occurrences"))
        XCTAssertFalse(html.contains(#"name="action""#))
        XCTAssertTrue(html.contains("each app triages its own group"))
    }
}
