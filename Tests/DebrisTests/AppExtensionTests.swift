import Foundation
import Testing

@testable import Debris

#if canImport(MetricKit)
@Suite struct AppExtensionTests {
    @available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
    @available(tvOS, unavailable)
    @Test func appexBundlePathsAreDetected() {
        #expect(DebrisReporter.isAppExtension(
            bundlePath: "/var/containers/Bundle/Application/X/Host.app/PlugIns/Widget.appex"))
        #expect(DebrisReporter.isAppExtension(
            bundlePath: "/var/containers/Bundle/Application/X/Host.app") == false)
        #expect(DebrisReporter.isAppExtension(
            bundlePath: "/Users/dev/Library/Developer/Xcode/appex-named.app") == false)
    }
}
#endif
