import DebrisModels
import Foundation
import Testing

@testable import Debris

@Suite struct BreadcrumbStoreTests {
    private func makeDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appending(component: "debris-breadcrumb-tests-\(UUID().uuidString)")
    }

    @Test func previousSessionTrailIsReturnedOldestFirst() async throws {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let first = BreadcrumbStore(directory: directory, sessionStart: Date(timeIntervalSince1970: 1_000))
        await first.add(message: "opened checkout", at: Date(timeIntervalSince1970: 1_001.5))
        await first.add(message: "tapped pay", at: Date(timeIntervalSince1970: 1_010))

        let second = BreadcrumbStore(directory: directory, sessionStart: Date(timeIntervalSince1970: 2_000))
        let trail = await second.previousSessionBreadcrumbs()
        #expect(trail == [
            Breadcrumb(sessionOffsetSeconds: 1.5, message: "opened checkout"),
            Breadcrumb(sessionOffsetSeconds: 10, message: "tapped pay"),
        ])
    }

    @Test func crumblessSessionYieldsEmptyTrailNotAStaleOne() async throws {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let first = BreadcrumbStore(directory: directory, sessionStart: Date(timeIntervalSince1970: 1_000))
        await first.add(message: "old session crumb")

        // The middle session records nothing, but its (empty) log still exists.
        let middle = BreadcrumbStore(directory: directory, sessionStart: Date(timeIntervalSince1970: 2_000))
        await middle.beginSession()

        let third = BreadcrumbStore(directory: directory, sessionStart: Date(timeIntervalSince1970: 3_000))
        let trail = await third.previousSessionBreadcrumbs()
        #expect(trail.isEmpty)
    }

    @Test func noPreviousSessionYieldsEmptyTrail() async throws {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = BreadcrumbStore(directory: directory, sessionStart: Date(timeIntervalSince1970: 1_000))
        let trail = await store.previousSessionBreadcrumbs()
        #expect(trail.isEmpty)
    }

    @Test func sessionCapsCrumbCountAndMessageLength() async throws {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let start = Date(timeIntervalSince1970: 1_000)
        let first = BreadcrumbStore(directory: directory, sessionStart: start)
        await first.add(message: String(repeating: "x", count: 1_000), at: start)
        for index in 1...(BreadcrumbStore.maxBreadcrumbsPerSession + 10) {
            await first.add(message: "crumb \(index)", at: start.addingTimeInterval(Double(index)))
        }

        let second = BreadcrumbStore(directory: directory, sessionStart: Date(timeIntervalSince1970: 9_000))
        let trail = await second.previousSessionBreadcrumbs()
        #expect(trail.count == BreadcrumbStore.maxBreadcrumbsPerSession)
        // Oldest (including the long one) were evicted; survivors are trimmed.
        #expect(trail.first?.message == "crumb 11")
        #expect(trail.allSatisfy { $0.message.count <= BreadcrumbStore.maxMessageLength })
    }

    @Test func outOfOrderTaskArrivalStillSortsByOffset() async throws {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let start = Date(timeIntervalSince1970: 1_000)
        let first = BreadcrumbStore(directory: directory, sessionStart: start)
        await first.add(message: "later", at: start.addingTimeInterval(5))
        await first.add(message: "earlier", at: start.addingTimeInterval(2))

        let second = BreadcrumbStore(directory: directory, sessionStart: Date(timeIntervalSince1970: 2_000))
        let trail = await second.previousSessionBreadcrumbs()
        #expect(trail.map(\.message) == ["earlier", "later"])
    }

    @Test func oldSessionLogsArePruned() async throws {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        for session in 0..<(BreadcrumbStore.maxSessionLogs + 3) {
            let store = BreadcrumbStore(
                directory: directory,
                sessionStart: Date(timeIntervalSince1970: 1_000 + Double(session))
            )
            await store.beginSession()
        }

        let logs = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasSuffix(".json") }
        #expect(logs.count == BreadcrumbStore.maxSessionLogs)
    }

    /// Purge deletes the session log under the actor: the in-memory trail
    /// must go with it, and later crumbs start a fresh log.
    @Test func purgeDropsTheInMemoryTrail() async throws {
        let base = makeDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let directory = base.appending(component: "breadcrumbs")

        let store = BreadcrumbStore(directory: directory, sessionStart: Date(timeIntervalSince1970: 1_000))
        await store.add(message: "before purge", at: Date(timeIntervalSince1970: 1_001))
        OptOutStore(baseDirectory: base).purgeLocalData()

        #expect(await store.currentSessionBreadcrumbs().isEmpty)
        await store.add(message: "after purge", at: Date(timeIntervalSince1970: 1_002))
        #expect(await store.currentSessionBreadcrumbs().map(\.message) == ["after purge"])

        // And the new trail is on disk for the next launch.
        let next = BreadcrumbStore(directory: directory, sessionStart: Date(timeIntervalSince1970: 2_000))
        #expect(await next.previousSessionBreadcrumbs().map(\.message) == ["after purge"])
    }
}
