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
}
