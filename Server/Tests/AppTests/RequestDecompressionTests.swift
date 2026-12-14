import XCTVapor

@testable import App

/// Decompression happens in the NIO pipeline, so these drive a real
/// loopback server rather than the in-memory test transport.
final class RequestDecompressionTests: XCTestCase {
    func testGzippedSymbolUploadIsAccepted() async throws {
        let harness = try await DashboardHarness.make()
        do {
            let registered = AppModel(name: "Demo", bundleID: "com.example.demo")
            try await registered.create(on: harness.app.db)
            let json = #"""
                {"schemaVersion":1,"appVersion":"1.0","buildNumber":"1","symbolMaps":[
                 {"binaryUUID":"8EA6FE07-CD91-3D42-BB7A-4E3832AA9E5A","binaryName":"Demo",
                  "symbols":[[0,"_main"],[64,"$s4Demo3runyyF"]]}]}
                """#
            let running = try harness.app.testable(method: .running(hostname: "127.0.0.1", port: 8792))
            try await running.test(.POST, "/api/v1/symbols", beforeRequest: { req in
                req.headers.replaceOrAdd(name: "X-API-Key", value: registered.symbolsKey)
                req.headers.contentType = .json
                req.headers.replaceOrAdd(name: .contentEncoding, value: "gzip")
                req.body = ByteBuffer(data: Gzip.stored(Data(json.utf8)))
            }, afterResponse: { res async in
                XCTAssertEqual(res.status, .ok, res.body.string)
                XCTAssertTrue(res.body.string.contains(#""accepted":1"#), res.body.string)
            })
        } catch {
            try? await harness.shutdown()
            throw error
        }
        try await harness.shutdown()
    }
}

/// Minimal gzip writer using stored (uncompressed) deflate blocks — enough to
/// exercise the server's decoder without a compression dependency.
enum Gzip {
    static func stored(_ data: Data) -> Data {
        var out = Data([0x1F, 0x8B, 0x08, 0x00, 0, 0, 0, 0, 0x00, 0xFF])
        let bytes = [UInt8](data)
        var offset = 0
        repeat {
            let length = min(65_535, bytes.count - offset)
            let isFinal = offset + length >= bytes.count
            out.append(isFinal ? 1 : 0)
            out.append(contentsOf: littleEndian(UInt16(length)))
            out.append(contentsOf: littleEndian(~UInt16(length)))
            out.append(contentsOf: bytes[offset..<(offset + length)])
            offset += length
        } while offset < bytes.count
        out.append(contentsOf: littleEndian(crc32(bytes)))
        out.append(contentsOf: littleEndian(UInt32(truncatingIfNeeded: bytes.count)))
        return out
    }

    static func crc32(_ bytes: [UInt8]) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in bytes {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc & 1) == 1 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1
            }
        }
        return ~crc
    }

    private static func littleEndian<T: FixedWidthInteger>(_ value: T) -> [UInt8] {
        withUnsafeBytes(of: value.littleEndian) { Array($0) }
    }
}
