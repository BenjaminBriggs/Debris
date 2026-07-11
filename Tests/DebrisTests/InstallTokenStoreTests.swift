import Foundation
import Testing

@testable import Debris

struct InstallTokenStoreTests {
    private func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appending(component: "install-token-tests-\(UUID().uuidString)")
    }

    @Test func tokenIsStableWithinEpoch() async {
        let directory = temporaryDirectory()
        let store = InstallTokenStore(directory: directory)
        let first = await store.current()
        #expect(await store.current() == first)

        // A separate instance over the same directory reads the same token.
        let reopened = InstallTokenStore(directory: directory)
        #expect(await reopened.current() == first)
    }

    @Test func tokenRotatesAfterThirtyDaysAndOldValueIsGone() async throws {
        let directory = temporaryDirectory()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let store = InstallTokenStore(directory: directory, now: { start })
        let original = await store.current()

        // Day 29: unchanged.
        let day29 = start.addingTimeInterval(29 * 86_400)
        #expect(await InstallTokenStore(directory: directory, now: { day29 }).current() == original)

        // Day 30: rotated, and the file no longer holds the old token.
        let day30 = start.addingTimeInterval(30 * 86_400)
        let rotated = await InstallTokenStore(directory: directory, now: { day30 }).current()
        #expect(rotated != original)
        let contents = try String(
            contentsOf: directory.appending(component: "install-token.json"), encoding: .utf8
        )
        #expect(contents.contains(original.uuidString) == false)

        // The rotated token starts its own epoch.
        let day59 = start.addingTimeInterval(59 * 86_400)
        #expect(await InstallTokenStore(directory: directory, now: { day59 }).current() == rotated)
    }

    @Test func samplingRollIsStablePerEpochAndReRollsOnRotation() async throws {
        let directory = temporaryDirectory()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let store = InstallTokenStore(directory: directory, now: { start })
        let first = await store.identity()
        #expect((0..<1).contains(first.roll))
        // Stable within the epoch, across instances.
        let reread = await InstallTokenStore(directory: directory, now: { start }).identity()
        #expect(reread.roll == first.roll)
        #expect(reread.token == first.token)

        // Rotation re-rolls alongside the token (a same-value roll is
        // possible but has probability ~0).
        let day30 = start.addingTimeInterval(30 * 86_400)
        let rotated = await InstallTokenStore(directory: directory, now: { day30 }).identity()
        #expect(rotated.token != first.token)
        #expect(rotated.roll != first.roll)
    }

    @Test func legacyFileWithoutRollKeepsTokenAndBackfills() async throws {
        let directory = temporaryDirectory()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let token = UUID()
        let legacy = #"{"token":"\#(token.uuidString)","createdOn":\#(Date().timeIntervalSinceReferenceDate)}"#
        try Data(legacy.utf8).write(to: directory.appending(component: "install-token.json"))

        let identity = await InstallTokenStore(directory: directory).identity()
        #expect(identity.token == token, "backfill must not rotate the token")
        let again = await InstallTokenStore(directory: directory).identity()
        #expect(again.roll == identity.roll, "backfilled roll persists")
    }

    @Test func corruptFileStartsAFreshEpoch() async throws {
        let directory = temporaryDirectory()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: directory.appending(component: "install-token.json"))
        let store = InstallTokenStore(directory: directory)
        let token = await store.current()
        #expect(await store.current() == token)
    }
}
