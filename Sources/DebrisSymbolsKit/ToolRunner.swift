import Foundation

/// Abstraction over shelling out to Apple developer tools (`dwarfdump`,
/// `otool`, `nm`, `swift demangle`). The injection point for all tests —
/// parsers and the extractor never spawn processes themselves.
public protocol ToolRunning: Sendable {
    /// Runs `tool` with `arguments`, optionally feeding `stdin`, and returns
    /// captured stdout. Throws if the tool cannot be launched or exits
    /// non-zero.
    func run(_ tool: String, _ arguments: [String], stdin: String?) throws -> String
}

public struct ToolError: Error, CustomStringConvertible {
    public let tool: String
    public let detail: String

    public init(tool: String, detail: String) {
        self.tool = tool
        self.detail = detail
    }

    public var description: String { "\(tool): \(detail)" }
}

#if os(macOS)
/// Box for the stderr bytes collected on a reader thread. Safe because the
/// reader thread finishes (via DispatchGroup.wait) before anyone else touches
/// `data`.
private final class StderrBuffer: @unchecked Sendable {
    var data = Data()
}

/// Runs `body` on a thread of its own, and returns a group that is done when
/// `body` returns.
///
/// The pipe I/O in `run` blocks, and `run` blocks its caller until that I/O
/// finishes, so it can't borrow a thread from a pool (GCD's global queues, or
/// Swift concurrency's): when every thread of that pool is a caller blocked in
/// `run` — many tests at once — the I/O never starts, and each child stalls on
/// a full pipe for good. A fresh thread always starts.
private func onItsOwnThread(_ body: @escaping @Sendable () -> Void) -> DispatchGroup {
    let done = DispatchGroup()
    done.enter()
    Thread.detachNewThread {
        body()
        done.leave()
    }
    return done
}

/// Runs tools through `/usr/bin/xcrun` so the active toolchain's copies are
/// used without hardcoding paths.
public struct ProcessToolRunner: ToolRunning {
    public init() {}

    public func run(_ tool: String, _ arguments: [String], stdin: String?) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = [tool] + arguments

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        if let stdin {
            let stdinPipe = Pipe()
            process.standardInput = stdinPipe
            try launch(process, tool: tool)
            // Write stdin on another thread: for large inputs the child may
            // fill its stdout pipe before consuming all of stdin, deadlocking
            // a single-threaded write-then-read.
            let writeHandle = stdinPipe.fileHandleForWriting
            // Opt out of SIGPIPE on the write end: a child that exits without
            // draining stdin (e.g. xcrun failing to find `swift demangle`)
            // must surface as an EPIPE write error — swallowed below and
            // reported via the exit status — not a signal that kills this
            // whole process.
            _ = fcntl(writeHandle.fileDescriptor, F_SETNOSIGPIPE, 1)
            let input = Data(stdin.utf8)
            _ = onItsOwnThread {
                try? writeHandle.write(contentsOf: input)
                try? writeHandle.close()
            }
        } else {
            try launch(process, tool: tool)
        }

        // Drain stderr concurrently with stdout: reading stdout to EOF first
        // deadlocks if the child fills the stderr pipe buffer (and blocks on
        // it) before closing stdout.
        let stderrBuffer = StderrBuffer()
        let stderrHandle = stderrPipe.fileHandleForReading
        let stderrDrained = onItsOwnThread {
            stderrBuffer.data = stderrHandle.readDataToEndOfFile()
        }
        let stdout = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        stderrDrained.wait()
        let stderr = stderrBuffer.data
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let detail = String(decoding: stderr, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw ToolError(
                tool: tool,
                detail: "exited \(process.terminationStatus)"
                    + (detail.isEmpty ? "" : ": \(detail)")
            )
        }
        return String(decoding: stdout, as: UTF8.self)
    }

    private func launch(_ process: Process, tool: String) throws {
        do {
            try process.run()
        } catch {
            throw ToolError(tool: tool, detail: "failed to launch via xcrun: \(error)")
        }
    }
}
#endif
