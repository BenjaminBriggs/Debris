import DebrisModels
import Fluent
import SQLKit
import XCTVapor

@testable import App

/// Server-side symbolication: upload semantics, lookup correctness, the
/// per-map cache, and what crash detail loads and flags.
final class SymbolicationTests: DashboardTestCase {
    static let demoApp = "8EA6FE07-CD91-3D42-BB7A-4E3832AA9E5A"
    static let other = "1B4D9B1F-3F0A-3E9B-8E4C-6C0A1F5C2D77"

    func upload(_ maps: [(uuid: String, name: String, symbols: [(UInt64, String)], textEnd: UInt64?)])
        async throws -> SymbolsController.SymbolsResponse
    {
        func quoted(_ string: String) -> String {
            String(decoding: try! JSONEncoder().encode(string), as: UTF8.self)
        }
        let mapsJSON: String = maps.map { map -> String in
            let symbols: String = map.symbols.map { pair -> String in
                "[\(pair.0), \(quoted(pair.1))]"
            }.joined(separator: ",")
            let end: String = map.textEnd.map { ", \"textSectionEnd\": \($0)" } ?? ""
            return #"{"binaryUUID": "\#(map.uuid)", "binaryName": "\#(map.name)", "symbols": [\#(symbols)]\#(end)}"#
        }.joined(separator: ",")
        let json = #"{"schemaVersion": 1, "appVersion": "1.2.0", "buildNumber": "42", "symbolMaps": [\#(mapsJSON)]}"#
        var response: SymbolsController.SymbolsResponse?
        try await app.test(.POST, "/api/v1/symbols", beforeRequest: { req in
            req.headers.replaceOrAdd(name: "X-API-Key", value: registeredApp.symbolsKey)
            req.headers.contentType = .json
            req.body = ByteBuffer(string: json)
        }, afterResponse: { res async throws in
            XCTAssertEqual(res.status, .ok)
            response = try res.content.decode(SymbolsController.SymbolsResponse.self)
        })
        return try XCTUnwrap(response)
    }

    // MARK: - Lookups

    func testTextSectionEndBoundsTheLastSymbol() async throws {
        _ = try await upload([(Self.demoApp, "DemoApp", [(100, "_first"), (200, "_last")], 300)])
        let symbolicator = try await Symbolicator.load(
            appID: registeredApp.id!, binaryUUIDs: [Self.demoApp], on: app.db)
        XCTAssertEqual(symbolicator.symbol(binaryUUID: Self.demoApp, offset: 299), "_last")
        XCTAssertNil(symbolicator.symbol(binaryUUID: Self.demoApp, offset: 300))
        XCTAssertNil(symbolicator.symbol(binaryUUID: Self.demoApp, offset: 10_000))

        // Without an end (older clients), past-the-end still resolves.
        let open = LoadedSymbolMap(symbols: [SymbolEntry(offset: 0, name: "_only")], textSectionEnd: nil)
        XCTAssertEqual(open.symbol(at: 10_000), "_only")
    }

    /// A return address of a call that ends its function points at the next
    /// function's first byte.
    func testReturnAddressesLookUpOneByteEarlier() throws {
        let map = LoadedSymbolMap(
            symbols: [SymbolEntry(offset: 0, name: "_caller"), SymbolEntry(offset: 100, name: "_next")],
            textSectionEnd: nil)
        let frame = { (offset: UInt64, sub: [CallStackTree.Frame]?) in
            CallStackTree.Frame(binaryUUID: Self.demoApp, offsetIntoBinaryTextSegment: offset, subFrames: sub)
        }
        // Root at 100 (the faulting PC, exact) → _next; its caller's return
        // address is also 100 → looked up at 99 → _caller.
        let tree = CallStackTree(
            callStackPerThread: true,
            threads: [.init(threadAttributed: true, rootFrames: [frame(100, [frame(100, nil)])])],
            binaryInfo: [Self.demoApp: .init(name: "DemoApp")])
        let lookup: (String, UInt64) -> String? = { _, offset in map.symbol(at: offset) }

        let crash = CallStackFormatter.threads(from: tree, symbolicate: lookup)
        XCTAssertEqual(crash[0].frames.map(\.symbol), ["_next", "_caller"])
        XCTAssertEqual(crash[0].frames.map(\.text), ["DemoApp + 0x64", "DemoApp + 0x64"])

        // A non-fatal's stack is return addresses throughout, root included.
        let nonFatal = CallStackFormatter.threads(from: tree, allReturnAddresses: true, symbolicate: lookup)
        XCTAssertEqual(nonFatal[0].frames.map(\.symbol), ["_caller", "_caller"])
    }

    // MARK: - Upload semantics

    /// A stripped binary's sparse map must not replace a dSYM's.
    func testSparserReuploadIsKeptOut() async throws {
        let full = try await upload([(Self.demoApp, "DemoApp", [(0, "_a"), (10, "_b"), (20, "_c")], nil)])
        XCTAssertEqual(full.accepted, 1)

        let sparse = try await upload([(Self.demoApp, "DemoApp", [(0, "_main")], nil)])
        XCTAssertEqual(sparse.accepted, 0)
        XCTAssertEqual(sparse.updated, 0)
        XCTAssertEqual(sparse.kept, 1)
        let stored = try await SymbolMapModel.query(on: app.db).first()
        XCTAssertEqual(stored?.symbols.count, 3)

        let richer = try await upload(
            [(Self.demoApp, "DemoApp", [(0, "_a"), (10, "_b"), (20, "_c"), (30, "_d")], nil)])
        XCTAssertEqual(richer.updated, 1)
        XCTAssertEqual(richer.kept, 0)
    }

    func testAPIReplacementIsAudited() async throws {
        _ = try await upload([(Self.demoApp, "DemoApp", [(0, "_a")], nil)])
        var events = try await AdminEvents.recent(on: app.db)
        XCTAssertTrue(events.isEmpty)  // a first upload replaces nothing

        _ = try await upload([(Self.demoApp, "DemoApp", [(0, "_a2")], nil)])
        events = try await AdminEvents.recent(on: app.db)
        XCTAssertEqual(events.first?.action, "app.symbols-replace")
        XCTAssertEqual(events.first?.actor, "symbols key")
        XCTAssertEqual(events.first?.target, "com.example.demo: 1 replaced")
    }

    func testUploadsRunOneAtATimeAndOverflowIsRefused() async throws {
        actor Probe {
            var running = 0, peak = 0
            func enter() { running += 1; peak = max(peak, running) }
            func leave() { running -= 1 }
        }
        let gate = SymbolUploadGate(maxWaiting: 2)
        let probe = Probe()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<3 {
                group.addTask {
                    try await gate.withPermit {
                        await probe.enter()
                        try await Task.sleep(nanoseconds: 50_000_000)
                        await probe.leave()
                    }
                }
            }
            try await group.waitForAll()
        }
        let peak = await probe.peak
        XCTAssertEqual(peak, 1)

        // One running plus two waiting fills it; a fourth is refused.
        var refused = 0
        await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<4 {
                group.addTask {
                    do {
                        try await gate.withPermit { try await Task.sleep(nanoseconds: 100_000_000) }
                        return false
                    } catch {
                        return (error as? AbortError)?.status == .serviceUnavailable
                    }
                }
            }
            for await wasRefused in group where wasRefused { refused += 1 }
        }
        XCTAssertEqual(refused, 1)
    }

    // MARK: - Cache

    actor LoadCounter {
        var calls: [[String]] = []
        func record(_ uuids: [String]) { calls.append(uuids.sorted()) }
    }

    func map(_ names: Int) -> LoadedSymbolMap {
        LoadedSymbolMap(
            symbols: (0..<names).map { SymbolEntry(offset: UInt64($0), name: "_f\($0)") },
            textSectionEnd: nil)
    }

    func testConcurrentRequestsShareOneLoad() async throws {
        let cache = SymbolicationCache()
        let counter = LoadCounter()
        let appID = UUID()
        let loaded = map(3)
        try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0..<5 {
                group.addTask {
                    try await cache.maps(appID: appID, binaryUUIDs: ["A"]) { uuids in
                        await counter.record(uuids)
                        try await Task.sleep(nanoseconds: 50_000_000)
                        return ["A": loaded]
                    }.count
                }
            }
            for try await count in group { XCTAssertEqual(count, 1) }
        }
        let calls = await counter.calls
        XCTAssertEqual(calls, [["A"]])
    }

    func testInvalidationIsPerUUIDAndAbsentMapsAreCached() async throws {
        let cache = SymbolicationCache()
        let counter = LoadCounter()
        let appID = UUID()
        let loader: @Sendable ([String]) async throws -> [String: LoadedSymbolMap] = { uuids in
            await counter.record(uuids)
            return uuids.contains("A") ? ["A": LoadedSymbolMap(symbols: [], textSectionEnd: nil)] : [:]
        }
        _ = try await cache.maps(appID: appID, binaryUUIDs: ["A", "B"], load: loader)
        _ = try await cache.maps(appID: appID, binaryUUIDs: ["A", "B"], load: loader)
        var calls = await counter.calls
        XCTAssertEqual(calls, [["A", "B"]])  // B's absence was cached too

        await cache.invalidate(appID: appID, binaryUUIDs: ["B"])
        _ = try await cache.maps(appID: appID, binaryUUIDs: ["A", "B"], load: loader)
        calls = await counter.calls
        XCTAssertEqual(calls, [["A", "B"], ["B"]])  // only B reloaded
    }

    /// A load that raced an upload's invalidation is served to its caller
    /// but never cached: the generation is captured before the load starts.
    func testLoadRacingAnInvalidationIsNotCached() async throws {
        let cache = SymbolicationCache()
        let appID = UUID()
        let stale = map(1)
        async let first = cache.maps(appID: appID, binaryUUIDs: ["A"]) { _ in
            try await Task.sleep(nanoseconds: 100_000_000)
            return ["A": stale]
        }
        try await Task.sleep(nanoseconds: 20_000_000)
        await cache.invalidate(appID: appID, binaryUUIDs: ["A"])
        let served = try await first
        XCTAssertEqual(served["A"]?.symbols.count, 1)
        let cached = await cache.isCached(appID: appID, binaryUUID: "A")
        XCTAssertFalse(cached)
    }

    func testCacheEvictsLeastRecentlyUsedPastItsByteBudget() async throws {
        let one = map(100)
        let cache = SymbolicationCache(maxBytes: one.bytes * 2 + 10)
        let appID = UUID()
        for key in ["A", "B"] {
            _ = try await cache.maps(appID: appID, binaryUUIDs: [key]) { _ in [key: one] }
        }
        // Touch A so B is the least recently used, then add C.
        _ = try await cache.maps(appID: appID, binaryUUIDs: ["A"]) { _ in XCTFail("A is cached"); return [:] }
        _ = try await cache.maps(appID: appID, binaryUUIDs: ["C"]) { _ in ["C": one] }
        let a = await cache.isCached(appID: appID, binaryUUID: "A")
        let b = await cache.isCached(appID: appID, binaryUUID: "B")
        let c = await cache.isCached(appID: appID, binaryUUID: "C")
        XCTAssertTrue(a)
        XCTAssertFalse(b)
        XCTAssertTrue(c)
    }

    func testUploadInvalidatesOnlyItsUUIDs() async throws {
        _ = try await upload([(Self.demoApp, "DemoApp", [(0, "_a")], nil), (Self.other, "Kit", [(0, "_k")], nil)])
        let cache = app.symbolicationCache
        let appID = registeredApp.id!
        let db = app.db
        _ = try await cache.maps(appID: appID, binaryUUIDs: [Self.demoApp, Self.other]) { uuids in
            try await Symbolicator.loadMaps(appID: appID, binaryUUIDs: uuids, on: db)
        }
        _ = try await upload([(Self.demoApp, "DemoApp", [(0, "_a"), (4, "_b")], nil)])
        let demo = await cache.isCached(appID: appID, binaryUUID: Self.demoApp)
        let kit = await cache.isCached(appID: appID, binaryUUID: Self.other)
        XCTAssertFalse(demo)
        XCTAssertTrue(kit)
    }

    // MARK: - Crash detail

    /// A report listing every UUID of an app's past builds loads at most 16
    /// maps per page, mapped binaries in order of appearance.
    func testCrashDetailLoadsAtMostSixteenMaps() async throws {
        let uuids = (0..<20).map { _ in UUID().uuidString }
        _ = try await upload(uuids.map { ($0, "Bin", [(0, "_sym")], nil) })
        var report = try crashReport()
        var chain: CallStackTree.Frame?
        for uuid in uuids.reversed() {
            chain = .init(binaryUUID: uuid, offsetIntoBinaryTextSegment: 1, subFrames: chain.map { [$0] })
        }
        report.diagnostics[0].callStackTree = CallStackTree(
            callStackPerThread: true,
            threads: [.init(threadAttributed: true, rootFrames: [chain!])],
            binaryInfo: Dictionary(uniqueKeysWithValues: uuids.map { ($0, .init(name: "Bin")) }))
        try await postReports([report])
        let model = try await XCTUnwrapAsync(await CrashReportModel.query(on: app.db).first())

        let stacks = try await CrashesController.symbolicatedStacks(
            for: model, cache: SymbolicationCache(), on: app.db)
        let symbols = stacks.threads[0].frames.map(\.symbol)
        XCTAssertEqual(symbols.count, 20)
        XCTAssertEqual(symbols.prefix(16).filter { $0 == "_sym" }.count, 16)
        XCTAssertTrue(symbols.suffix(4).allSatisfy(\.isEmpty))
    }

    /// The callout names binaries the team uploads maps for, not every
    /// system framework in the stack.
    func testMissingSymbolsListsOnlyBinariesTheAppUploads() async throws {
        // A map for DemoApp from an older build (different UUID).
        _ = try await upload([(UUID().uuidString, "DemoApp", [(0, "_old")], nil)])
        try await postReports([try crashReport()])
        let model = try await XCTUnwrapAsync(await CrashReportModel.query(on: app.db).first())

        let stacks = try await CrashesController.symbolicatedStacks(
            for: model, cache: SymbolicationCache(), on: app.db)
        XCTAssertEqual(stacks.missingSymbols, [
            "DemoApp (\(Self.other))", "DemoApp (\(Self.demoApp))",
        ].sorted())
    }
}
