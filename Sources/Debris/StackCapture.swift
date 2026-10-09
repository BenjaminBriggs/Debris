import DebrisModels
import Foundation
#if canImport(MachO)
import MachO
#endif

/// Synthetic call-stack tree for developer-recorded non-fatals: the calling
/// thread's return addresses resolved to (binary UUID, offset into __TEXT) —
/// the same unsymbolicated shape MetricKit produces, so server-side
/// symbolication, formatting, and grouping work unchanged. No symbol names or
/// paths beyond the binary's basename leave the device.
enum StackCapture {
    /// `droppingFirst` trims the capture machinery itself off the top.
    /// Frames nest MetricKit-style: the root frame is the innermost (the
    /// capture site), each `subFrames` step walks toward the thread start.
    static func currentTree(droppingFirst dropped: Int = 2) -> CallStackTree {
        var binaryInfo: [String: CallStackTree.BinaryInfo] = [:]
        var resolved: [CallStackTree.Frame] = []

        #if canImport(MachO)
        // Capped at the shared wire depth, innermost (capture site) first.
        let returnAddresses = Thread.callStackReturnAddresses
            .dropFirst(dropped).prefix(CallStackTree.Limits.maxDepth)
        for number in returnAddresses {
            let address = UInt64(number.uintValue)
            var info = Dl_info()
            guard
                dladdr(UnsafeRawPointer(bitPattern: UInt(number.uintValue)), &info) != 0,
                let base = info.dli_fbase
            else {
                resolved.append(.init(sampleCount: 1))
                continue
            }
            let uuid = imageUUID(at: base)
            if let uuid, binaryInfo[uuid] == nil {
                let name = info.dli_fname
                    .map { URL(fileURLWithPath: String(cString: $0)).lastPathComponent } ?? "?"
                binaryInfo[uuid] = .init(name: name)
            }
            resolved.append(.init(
                binaryUUID: uuid,
                offsetIntoBinaryTextSegment: address - UInt64(UInt(bitPattern: base)),
                sampleCount: 1
            ))
        }
        #endif

        // Wrap outermost-first so the innermost frame ends up as the root,
        // matching MetricKit's nesting.
        var chain: CallStackTree.Frame?
        for var frame in resolved.reversed() {
            frame.subFrames = chain.map { [$0] }
            chain = frame
        }
        return CallStackTree(
            callStackPerThread: true,
            threads: [.init(threadAttributed: true, rootFrames: chain.map { [$0] } ?? [])],
            binaryInfo: binaryInfo
        ).limited()
    }

    #if canImport(MachO)
    /// The image's LC_UUID as a canonical uppercase string — the value
    /// MetricKit reports as `binaryUUID`, which symbol maps are keyed by.
    private static func imageUUID(at base: UnsafeMutableRawPointer) -> String? {
        let header = base.assumingMemoryBound(to: mach_header_64.self)
        guard header.pointee.magic == MH_MAGIC_64 else { return nil }
        var cursor = UnsafeRawPointer(base) + MemoryLayout<mach_header_64>.size
        for _ in 0..<header.pointee.ncmds {
            let command = cursor.assumingMemoryBound(to: load_command.self)
            if command.pointee.cmd == LC_UUID {
                return UUID(uuid: cursor.assumingMemoryBound(to: uuid_command.self).pointee.uuid)
                    .uuidString
            }
            cursor += Int(command.pointee.cmdsize)
        }
        return nil
    }
    #endif
}
