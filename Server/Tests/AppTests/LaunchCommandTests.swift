import XCTVapor

@testable import App

final class LaunchCommandTests: XCTestCase {
    func testOnlyServeRunsBackgroundWork() {
        XCTAssertTrue(LaunchCommand.runsServer(["App"]))
        XCTAssertTrue(LaunchCommand.runsServer(["App", "serve", "--hostname", "0.0.0.0"]))
        XCTAssertTrue(LaunchCommand.runsServer(["App", "--port", "8080"]))
        for command in ["migrate-locked", "migrate", "register-app", "purge", "token-audit", "routes"] {
            XCTAssertFalse(LaunchCommand.runsServer(["App", command]), command)
        }
    }

    /// The entrypoint's `migrate-locked` boots the lifecycle before running;
    /// it must not get the retention scheduler or the demo seeder.
    func testOnlyServingNonTestEnvironmentsRunBackgroundWork() {
        XCTAssertFalse(LaunchCommand.runsBackgroundWork(
            in: Environment(name: "production", arguments: ["App", "migrate-locked"])
        ))
        XCTAssertTrue(LaunchCommand.runsBackgroundWork(
            in: Environment(name: "production", arguments: ["App", "serve"])
        ))
        XCTAssertFalse(LaunchCommand.runsBackgroundWork(
            in: Environment(name: "testing", arguments: ["App", "serve"])
        ))
    }
}
