import DebrisModels
import Foundation
import Testing

@testable import Debris

/// Own stub class: URLProtocol stub state is process-global, and sharing
/// one across suites interleaves their requests (see
/// CoordinatorURLProtocolStub's doc comment).
final class OptOutURLProtocolStub: URLProtocol {
    nonisolated(unsafe) private(set) static var receivedCount = 0
    private static let lock = NSLock()

    static func reset() {
        lock.lock()
        defer { lock.unlock() }
        receivedCount = 0
    }

    static func count() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return receivedCount
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self.receivedCount += 1
        Self.lock.unlock()
        let response = HTTPURLResponse(
            url: request.url!, statusCode: 202, httpVersion: nil, headerFields: nil
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: ackBody())
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite struct OptOutTests {
    private func makeBase() -> URL {
        FileManager.default.temporaryDirectory
            .appending(component: "debris-optout-tests-\(UUID().uuidString)")
    }

    @Test func defaultIsEnabledAndTogglePersists() {
        let base = makeBase()
        defer { try? FileManager.default.removeItem(at: base) }

        let store = OptOutStore(baseDirectory: base)
        #expect(store.isOptedOut == false)

        store.setOptedOut(true)
        #expect(store.isOptedOut)
        // A fresh instance (app relaunch) reads the same persisted answer.
        #expect(OptOutStore(baseDirectory: base).isOptedOut)

        store.setOptedOut(false)
        #expect(store.isOptedOut == false)
    }

    @Test func purgeDeletesEverythingButKeepsTheOptOut() async throws {
        let base = makeBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let fileManager = FileManager.default

        // Populate the container the way the SDK does: pending queues,
        // status (with the install token), breadcrumb logs.
        let pending = PendingStore<CrashReport>(directory: base.appending(component: "pending"))
        try await pending.save(CrashReport(
            appBundleID: "com.example.demo", appVersion: "1.0", buildNumber: "1",
            osVersion: "27.0", deviceModel: "iPhone15,3",
            windowStart: Date(timeIntervalSince1970: 1_752_000_000),
            windowEnd: Date(timeIntervalSince1970: 1_752_086_400),
            diagnostics: [Diagnostic(
                kind: .crash, signal: 11,
                callStackTree: CallStackTree(callStackPerThread: true, threads: [], binaryInfo: [:])
            )]
        ))
        let tokens = InstallTokenStore(directory: base.appending(component: "status"))
        let tokenBefore = try #require(await tokens.current())

        let store = OptOutStore(baseDirectory: base)
        store.setOptedOut(true)
        store.purgeLocalData()

        // Everything gone except the marker.
        let remaining = (try? fileManager.contentsOfDirectory(atPath: base.path)) ?? []
        #expect(remaining == [OptOutStore.markerName])
        #expect(store.isOptedOut)
        #expect(await pending.count() == 0)

        // Re-minted token after a purge: nothing links across it.
        let tokenAfter = await InstallTokenStore(
            directory: base.appending(component: "status")).current()
        #expect(tokenAfter != tokenBefore)
    }

    /// The opt-out marker is never deleted-then-rewritten, so a concurrent
    /// reader can't see "opted in" mid-purge; opted-in purges leave nothing.
    @Test func purgeWhileOptedInLeavesAnEmptyContainer() async throws {
        let base = makeBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let breadcrumbs = BreadcrumbStore(directory: base.appending(component: "breadcrumbs"))
        await breadcrumbs.add(message: "before purge")

        let store = OptOutStore(baseDirectory: base)
        store.purgeLocalData()

        #expect((try? FileManager.default.contentsOfDirectory(atPath: base.path)) == [])
        #expect(store.isOptedOut == false)
    }

    /// A failed write (disk full) must not leave the user collected while
    /// believing they opted out: the choice holds in-process and the
    /// failure is reported.
    @Test func optOutHoldsInProcessWhenItCannotBePersisted() throws {
        let parent = makeBase()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: parent.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: parent.path)
            try? FileManager.default.removeItem(at: parent)
        }

        let store = OptOutStore(baseDirectory: parent.appending(component: "Debris"))
        #expect(store.setOptedOut(true) == false)
        #expect(store.isOptedOut)
        // Not persisted: a relaunch reads opted-in.
        #expect(OptOutStore(baseDirectory: parent.appending(component: "Debris")).isOptedOut == false)
    }

    @Test func optedOutCoordinatorNeverUploadsQueuedReports() async throws {
        let base = makeBase()
        defer { try? FileManager.default.removeItem(at: base) }

        let configuration = DebrisConfiguration(
            endpoint: URL(string: "https://crash.example.com/api/v1/reports")!,
            apiKey: "dbr_test",
            uploadInterval: 0
        )
        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.protocolClasses = [OptOutURLProtocolStub.self]
        OptOutURLProtocolStub.reset()

        let diagnosticsStore = PendingStore<CrashReport>(
            directory: base.appending(component: "pending"))
        try await diagnosticsStore.save(CrashReport(
            appBundleID: "com.example.demo", appVersion: "1.0", buildNumber: "1",
            osVersion: "27.0", deviceModel: "iPhone15,3",
            windowStart: Date(timeIntervalSince1970: 1_752_000_000),
            windowEnd: Date(timeIntervalSince1970: 1_752_086_400),
            diagnostics: [Diagnostic(
                kind: .crash, signal: 11,
                callStackTree: CallStackTree(callStackPerThread: true, threads: [], binaryInfo: [:])
            )]
        ))
        let optOut = OptOutStore(baseDirectory: base)
        optOut.setOptedOut(true)

        let coordinator = UploadCoordinator(
            diagnosticsUploader: BatchUploader<CrashReport>(
                configuration: configuration, store: diagnosticsStore,
                sessionConfiguration: sessionConfiguration),
            metricsUploader: BatchUploader<MetricsReport>(
                configuration: configuration,
                store: PendingStore<MetricsReport>(
                    directory: base.appending(component: "metrics-pending")),
                sessionConfiguration: sessionConfiguration),
            status: StatusStore(directory: base.appending(component: "status")),
            interval: 0,
            optOut: optOut
        )

        // The next-start() scenario: queued data from a previous session
        // must not leave the device once the user opted out.
        await coordinator.drainIfDue()
        #expect(OptOutURLProtocolStub.count() == 0)
        #expect(await diagnosticsStore.count() == 1)

        // Opting back in resumes uploads.
        optOut.setOptedOut(false)
        await coordinator.drainIfDue()
        #expect(OptOutURLProtocolStub.count() == 1)
        #expect(await diagnosticsStore.count() == 0)
    }
}
