#if os(macOS)
import Foundation
import Testing

@testable import DebrisSymbolsKit

/// Regression tests for `ProcessToolRunner`'s pipe handling. These spawn real
/// child processes (via `xcrun bash`) because the failure modes — SIGPIPE
/// killing the parent, and a stdout/stderr drain deadlock — only exist with
/// real pipes and real 64KB kernel buffers.
@Suite struct ToolRunnerTests {
    /// A child that exits without draining a large stdin must surface as a
    /// thrown ToolError, not a SIGPIPE that kills this whole process. This is
    /// the production shape of `swift demangle` being unavailable: xcrun
    /// exits non-zero without reading stdin while the parent is still writing
    /// symbol names well past the ~64KB pipe buffer.
    @Test func largeUnreadStdinToExitingChildThrowsInsteadOfKillingProcess() throws {
        let runner = ProcessToolRunner()
        // Far beyond the pipe buffer so the background write is guaranteed to
        // hit a broken pipe once the child is gone.
        let input = String(repeating: "x", count: 1_048_576)
        #expect(throws: ToolError.self) {
            try runner.run("bash", ["-c", "exit 3"], stdin: input)
        }
    }

    /// A child that fills the stderr pipe buffer before closing stdout must
    /// not deadlock the reader. This is the production shape of `nm` printing
    /// per-symbol warnings on a malformed binary: the child blocks writing
    /// stderr, so stdout never reaches EOF unless stderr is drained
    /// concurrently.
    @Test(.timeLimit(.minutes(1)))
    func largeStderrBeforeStdoutCloseDoesNotDeadlock() throws {
        let runner = ProcessToolRunner()
        let stdout = try runner.run(
            "bash", ["-c", "head -c 200000 /dev/zero >&2; echo done"], stdin: nil
        )
        #expect(stdout == "done\n")
    }

    /// Failure detail should carry the child's stderr even when it is large —
    /// proves the concurrently drained buffer is the one reported.
    @Test(.timeLimit(.minutes(1)))
    func nonZeroExitReportsStderrDetail() throws {
        let runner = ProcessToolRunner()
        let error = #expect(throws: ToolError.self) {
            try runner.run("bash", ["-c", "echo boom >&2; exit 2"], stdin: nil)
        }
        #expect(error?.detail.contains("exited 2") == true)
        #expect(error?.detail.contains("boom") == true)
    }
}
#endif
