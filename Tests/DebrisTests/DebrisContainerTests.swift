import Foundation
import Testing

@testable import Debris

struct DebrisContainerTests {
    @Test func containerIsScopedPerAppOnTheMac() {
        let base = DebrisContainer.base
        #if os(macOS) || targetEnvironment(macCatalyst)
        // Non-sandboxed Mac apps share Application Support; two apps must
        // never share a token, opt-out, or queue.
        #expect(base.deletingLastPathComponent().lastPathComponent == "Debris")
        #expect(base.lastPathComponent
            == (Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName))
        #else
        #expect(base.lastPathComponent == "Debris")
        #endif
    }

    private func excludedFromBackup(_ url: URL) throws -> Bool {
        try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true
    }

    /// The stores set the flag only on directories they created, so when
    /// the token store created `status/` first nothing ever excluded it, and
    /// a restore within the 30-day epoch gave two devices one token. Start
    /// now repairs every data directory, whoever created it.
    @Test func startExcludesEveryDataDirectoryWhoeverCreatedIt() throws {
        let base = FileManager.default.temporaryDirectory
            .appending(component: "debris-container-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(
            at: base.appending(component: "status"), withIntermediateDirectories: true)
        #expect(try excludedFromBackup(base.appending(component: "status")) == false)

        DebrisContainer.prepareDataDirectories(in: base)
        for name in DebrisContainer.dataDirectoryNames {
            #expect(try excludedFromBackup(base.appending(component: name)), "\(name)")
        }
        // The opt-out marker lives in the base, which stays in backups so a
        // restored device keeps the user's choice.
        #expect(try excludedFromBackup(base) == false)
    }

    @Test func installTokenStoreExcludesTheDirectoryItCreates() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(component: "debris-token-\(UUID().uuidString)")
            .appending(component: "status")
        defer { try? FileManager.default.removeItem(at: directory.deletingLastPathComponent()) }
        let store = InstallTokenStore(directory: directory)
        _ = await store.current()
        #expect(try excludedFromBackup(directory))
    }
}
