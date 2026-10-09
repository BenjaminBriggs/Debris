import Foundation
import Testing

@testable import DebrisSymbolsKit

#if os(macOS)
import zlib
#endif

private func map(_ index: Int, symbols: Int, nameLength: Int = 20) -> SymbolMap {
    SymbolMap(
        binaryUUID: String(format: "00000000-0000-0000-0000-%012d", index),
        binaryName: "Binary\(index)",
        symbols: (0..<symbols).map {
            Symbol(offset: UInt64($0 * 16), name: String(repeating: "s", count: nameLength))
        }
    )
}

@Suite struct SymbolUploadPlannerTests {
    @Test func mapsAreGroupedUnderTheByteBudget() throws {
        let payload = SymbolUploadPayload(
            appVersion: "1.0", buildNumber: "1",
            symbolMaps: (0..<6).map { map($0, symbols: 100) })
        let oneMap = try JSONEncoder().encode(payload.symbolMaps[0]).count
        // Room for two maps (plus envelope) per request.
        let requests = try SymbolUploadPlanner.requests(for: payload, maxBytes: oneMap * 2 + 200)

        #expect(requests.map(\.symbolMaps.count) == [2, 2, 2])
        #expect(requests.flatMap(\.symbolMaps) == payload.symbolMaps)
        #expect(requests.allSatisfy { $0.appVersion == "1.0" && $0.buildNumber == "1" })
        for request in requests {
            #expect(try JSONEncoder().encode(request).count <= oneMap * 2 + 200)
        }
    }

    @Test func aMapOverTheBudgetTravelsAlone() throws {
        let payload = SymbolUploadPayload(
            appVersion: "1.0", buildNumber: "1",
            symbolMaps: [map(0, symbols: 10), map(1, symbols: 5_000), map(2, symbols: 10)])
        let requests = try SymbolUploadPlanner.requests(for: payload, maxBytes: 10_000)
        #expect(requests.map(\.symbolMaps.count) == [1, 1, 1])
    }

    @Test func mapCountIsCappedPerRequest() throws {
        let payload = SymbolUploadPayload(
            appVersion: "1.0", buildNumber: "1",
            symbolMaps: (0..<(SymbolUploadLimits.maxSymbolMaps + 1)).map { map($0, symbols: 1) })
        let requests = try SymbolUploadPlanner.requests(for: payload)
        #expect(requests.map(\.symbolMaps.count) == [SymbolUploadLimits.maxSymbolMaps, 1])
    }
}

@Suite struct CommandLineOptionsTests {
    private let base = ["App.dSYM", "--app-version", "1.0", "--build-number", "1"]

    @Test func keyComesFromTheEnvironmentFirst() throws {
        let options = try CommandLineOptions.parse(
            base + ["--upload", "https://debris.example.com", "--api-key", "dbrs_flag"],
            environment: ["DEBRIS_SYMBOLS_KEY": "dbrs_env"])
        #expect(options.apiKey == "dbrs_env")
        #expect(options.uploadBase == URL(string: "https://debris.example.com"))
    }

    @Test func flagKeyIsTheFallback() throws {
        let options = try CommandLineOptions.parse(
            base + ["--upload", "https://debris.example.com", "--api-key", "dbrs_flag"],
            environment: ["DEBRIS_SYMBOLS_KEY": ""])
        #expect(options.apiKey == "dbrs_flag")
    }

    @Test func uploadWithoutAKeyIsAUsageError() {
        #expect(throws: CommandLineOptions.UsageError.self) {
            try CommandLineOptions.parse(base + ["--upload", "https://debris.example.com"], environment: [:])
        }
    }

    @Test(arguments: ["http://debris.example.com", "ftp://debris.example.com"])
    func cleartextUploadIsRefused(url: String) {
        #expect(throws: CommandLineOptions.UsageError.self) {
            try CommandLineOptions.parse(
                base + ["--upload", url], environment: ["DEBRIS_SYMBOLS_KEY": "dbrs_x"])
        }
    }

    @Test(arguments: ["http://localhost:8080", "http://127.0.0.1:8080"])
    func localhostMayBePlainHTTP(url: String) throws {
        let options = try CommandLineOptions.parse(
            base + ["--upload", url], environment: ["DEBRIS_SYMBOLS_KEY": "dbrs_x"])
        #expect(options.uploadBase?.absoluteString == url)
    }

    @Test func allowInsecureOverrides() throws {
        let options = try CommandLineOptions.parse(
            base + ["--upload", "http://debris.internal", "--allow-insecure"],
            environment: ["DEBRIS_SYMBOLS_KEY": "dbrs_x"])
        #expect(options.uploadBase?.host() == "debris.internal")
    }

    @Test func softFailAndNoDemangleParse() throws {
        let options = try CommandLineOptions.parse(
            base + ["--output", "out.json", "--soft-fail", "--no-demangle"], environment: [:])
        #expect(options.softFail)
        #expect(options.demangle == false)
        #expect(options.inputs == ["App.dSYM"])
    }
}

#if os(macOS)
/// zlib inflate with the gzip wrapper — the server's side of the contract.
func gunzip(_ data: Data) throws -> Data {
    var stream = z_stream()
    try #require(inflateInit2_(&stream, 15 + 16, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK)
    defer { inflateEnd(&stream) }
    var output = Data()
    var buffer = [UInt8](repeating: 0, count: 65_536)
    var input = [UInt8](data)
    var status: Int32 = Z_OK
    input.withUnsafeMutableBufferPointer { inputPointer in
        stream.next_in = inputPointer.baseAddress
        stream.avail_in = uInt(inputPointer.count)
        repeat {
            buffer.withUnsafeMutableBufferPointer { out in
                stream.next_out = out.baseAddress
                stream.avail_out = uInt(out.count)
                status = inflate(&stream, Z_NO_FLUSH)
                output.append(out.baseAddress!, count: out.count - Int(stream.avail_out))
            }
        } while status == Z_OK
    }
    try #require(status == Z_STREAM_END)
    return output
}

@Suite struct GzipTests {
    @Test func roundTripsThroughZlib() throws {
        let original = Data(String(repeating: "_$s5MyApp4blowyyF\n", count: 10_000).utf8)
        let compressed = try Gzip.compress(original)
        #expect(compressed.count < original.count / 10)
        #expect(compressed.prefix(2) == Data([0x1f, 0x8b]))  // gzip magic
        #expect(try gunzip(compressed) == original)
    }
}

/// Canned replies for the symbols endpoint; records request headers/bodies.
final class SymbolsURLProtocolStub: URLProtocol {
    nonisolated(unsafe) private static var replies: [(Int, String)] = []
    nonisolated(unsafe) private static var requests: [(headers: [String: String], body: Data)] = []
    private static let lock = NSLock()

    static func reset(_ replies: [(Int, String)]) {
        lock.withLock {
            self.replies = replies
            requests = []
        }
    }

    static var received: [(headers: [String: String], body: Data)] {
        lock.withLock { requests }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 65_536)
            defer { buffer.deallocate() }
            while stream.hasBytesAvailable {
                let read = stream.read(buffer, maxLength: 65_536)
                guard read > 0 else { break }
                body.append(buffer, count: read)
            }
            stream.close()
        }
        let (status, reply) = Self.lock.withLock {
            Self.requests.append((request.allHTTPHeaderFields ?? [:], body))
            return Self.replies.isEmpty ? (500, "") : Self.replies.removeFirst()
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite(.serialized) struct UploaderTests {
    private let payload = SymbolUploadPayload(
        appVersion: "1.0", buildNumber: "1", symbolMaps: [map(0, symbols: 3)])

    private var session: URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SymbolsURLProtocolStub.self]
        return URLSession(configuration: configuration)
    }

    @Test func transientFailuresAreRetriedAndTheBodyIsGzipped() async throws {
        SymbolsURLProtocolStub.reset([
            (503, "unavailable"), (429, "slow down"), (200, #"{"accepted":1,"updated":0,"kept":0}"#),
        ])
        let result = try await Uploader.upload(
            payload, to: URL(string: "https://debris.example.com")!, apiKey: "dbrs_x",
            session: session, sleep: { _ in })

        #expect(result == Uploader.Result(accepted: 1, updated: 0, kept: 0))
        let requests = SymbolsURLProtocolStub.received
        #expect(requests.count == 3)
        let first = try #require(requests.first)
        #expect(first.headers["Content-Encoding"] == "gzip")
        #expect(first.headers["X-API-Key"] == "dbrs_x")
        let decoded = try JSONDecoder().decode(SymbolUploadPayload.self, from: gunzip(first.body))
        #expect(decoded == payload)
    }

    @Test func clientErrorsFailImmediatelyWithTheServersMessage() async throws {
        SymbolsURLProtocolStub.reset([(422, "symbols must ascend")])
        let error = await #expect(throws: Uploader.Failure.self) {
            try await Uploader.upload(
                payload, to: URL(string: "https://debris.example.com")!, apiKey: "dbrs_x",
                session: session, sleep: { _ in })
        }
        #expect(error?.status == 422)
        #expect(error?.description.contains("symbols must ascend") == true)
        #expect(SymbolsURLProtocolStub.received.count == 1)
    }

    @Test func persistentServerErrorsGiveUpAfterThreeAttempts() async throws {
        SymbolsURLProtocolStub.reset([(502, ""), (502, ""), (502, ""), (200, "{}")])
        await #expect(throws: Uploader.Failure.self) {
            try await Uploader.upload(
                payload, to: URL(string: "https://debris.example.com")!, apiKey: "dbrs_x",
                session: session, sleep: { _ in })
        }
        #expect(SymbolsURLProtocolStub.received.count == Uploader.maxAttempts)
    }

    /// Servers that predate `kept` still parse.
    @Test func olderServerResponseParses() async throws {
        SymbolsURLProtocolStub.reset([(200, #"{"accepted":0,"updated":1}"#)])
        let result = try await Uploader.upload(
            payload, to: URL(string: "https://debris.example.com")!, apiKey: "dbrs_x",
            session: session, sleep: { _ in })
        #expect(result == Uploader.Result(accepted: 0, updated: 1, kept: nil))
    }
}
#endif
