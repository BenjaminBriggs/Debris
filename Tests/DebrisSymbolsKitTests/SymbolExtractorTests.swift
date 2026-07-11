import Foundation
import Testing

@testable import DebrisSymbolsKit

/// Lock-protected list for capturing warnings / invocations out of
/// `@Sendable` closures.
final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []

    func append(_ item: String) {
        lock.withLock { items.append(item) }
    }

    var values: [String] {
        lock.withLock { items }
    }
}

struct FakeToolRunner: ToolRunning {
    let handler: @Sendable (String, [String], String?) throws -> String

    func run(_ tool: String, _ arguments: [String], stdin: String?) throws -> String {
        try handler(tool, arguments, stdin)
    }
}

@Suite struct SymbolExtractorTests {
    private static let x86Otool = """
        Load command 1
              cmd LC_SEGMENT_64
          cmdsize 552
          segname __TEXT
           vmaddr 0x0000000100000000
        """
    private static let x86NM = "0000000100001000 T _x86Main"

    /// Fake dSYM outputs: two arch slices, arm64 backed by the fixture files.
    private func makeRunner(
        invoked: Recorder? = nil,
        demangler: (@Sendable ([String]) -> [String])? = nil
    ) throws -> FakeToolRunner {
        let dwarfdump = try Fixture.text("dwarfdump-two-slices")
        let armOtool = try Fixture.text("otool-arm64")
        let armNM = try Fixture.text("nm-arm64")
        return FakeToolRunner { tool, arguments, stdin in
            invoked?.append(tool)
            let isARM = arguments.contains("arm64")
            switch tool {
            case "dwarfdump": return dwarfdump
            case "otool": return isARM ? armOtool : Self.x86Otool
            case "nm": return isARM ? armNM : Self.x86NM
            case "swift":
                guard let demangler, let stdin else {
                    throw ToolError(tool: tool, detail: "unable to find utility")
                }
                var lines = stdin.components(separatedBy: "\n")
                if lines.last == "" { lines.removeLast() }
                return demangler(lines).map { $0 + "\n" }.joined()
            default:
                throw ToolError(tool: tool, detail: "unexpected tool")
            }
        }
    }

    /// Real dSYM directory layout, empty binary — tools are faked.
    private func makeDSYM(named name: String = "MyApp") throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appending(component: "debris-symbols-tests-\(UUID().uuidString)")
        let dwarf = root.appending(component: "\(name).dSYM/Contents/Resources/DWARF")
        try FileManager.default.createDirectory(at: dwarf, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: dwarf.appending(component: name).path, contents: Data())
        return root.appending(component: "\(name).dSYM")
    }

    @Test func twoArchSlicesBecomeTwoSymbolMaps() throws {
        let dsym = try makeDSYM()
        defer { try? FileManager.default.removeItem(at: dsym) }

        let extractor = SymbolExtractor(runner: try makeRunner(), warn: { _ in })
        let payload = try extractor.extract(
            inputPaths: [dsym.path], appVersion: "1.2.0", buildNumber: "42"
        )

        #expect(payload.schemaVersion == 1)
        #expect(payload.appVersion == "1.2.0")
        #expect(payload.buildNumber == "42")
        try #require(payload.symbolMaps.count == 2)

        let arm = payload.symbolMaps[0]
        #expect(arm.binaryUUID == "9F0DA0DE-3C7B-3E4F-8F6E-0102030405AB")
        #expect(arm.binaryName == "MyApp")
        #expect(arm.symbols == [
            Symbol(offset: 0x0, name: "__mh_execute_header"),
            Symbol(offset: 0x3e50, name: "_helperFunction"),
            Symbol(offset: 0x3f10, name: "_main"),
            Symbol(offset: 0x4000, name: "_duplicateWinner"),
            Symbol(offset: 0x41a0, name: "_$s5MyApp4blowyyF"),
        ])

        let x86 = payload.symbolMaps[1]
        #expect(x86.binaryUUID == "1A2B3C4D-5E6F-3A4B-8C9D-0E1F20304050")
        #expect(x86.symbols == [Symbol(offset: 0x1000, name: "_x86Main")])
    }

    @Test func duplicateUUIDAcrossInputsIsDroppedWithWarning() throws {
        let dsym = try makeDSYM()
        defer { try? FileManager.default.removeItem(at: dsym) }

        let warnings = Recorder()
        let extractor = SymbolExtractor(
            runner: try makeRunner(),
            warn: { message in warnings.append(message) }
        )
        let payload = try extractor.extract(
            inputPaths: [dsym.path, dsym.path], appVersion: "1.2.0", buildNumber: "42"
        )

        #expect(payload.symbolMaps.count == 2)  // not four
        #expect(warnings.values.count == 2)
        #expect(warnings.values.first?.contains("9F0DA0DE") == true)
    }

    @Test func missingDemangleToolFallsBackToMangledNames() throws {
        let dsym = try makeDSYM()
        defer { try? FileManager.default.removeItem(at: dsym) }

        // makeRunner without a demangler throws for "swift", simulating a
        // toolchain without `swift demangle`.
        let extractor = SymbolExtractor(runner: try makeRunner(), warn: { _ in })
        let payload = try extractor.extract(
            inputPaths: [dsym.path], appVersion: "1.2.0", buildNumber: "42", demangle: true
        )
        #expect(payload.symbolMaps[0].symbols.map(\.name).contains("_$s5MyApp4blowyyF"))
    }

    @Test func demangleRewritesNamesAcrossAllMapsInOrder() throws {
        let dsym = try makeDSYM()
        defer { try? FileManager.default.removeItem(at: dsym) }

        let runner = try makeRunner(demangler: { names in
            names.map { $0 == "_$s5MyApp4blowyyF" ? "blow()" : $0 }
        })
        let extractor = SymbolExtractor(runner: runner, warn: { _ in })
        let payload = try extractor.extract(
            inputPaths: [dsym.path], appVersion: "1.2.0", buildNumber: "42"
        )
        #expect(payload.symbolMaps[0].symbols.last == Symbol(offset: 0x41a0, name: "blow()"))
        #expect(payload.symbolMaps[0].symbols.first?.name == "__mh_execute_header")
        #expect(payload.symbolMaps[1].symbols == [Symbol(offset: 0x1000, name: "_x86Main")])
    }

    @Test func noDemangleSkipsTheSwiftInvocation() throws {
        let dsym = try makeDSYM()
        defer { try? FileManager.default.removeItem(at: dsym) }

        let invoked = Recorder()
        let extractor = SymbolExtractor(
            runner: try makeRunner(invoked: invoked), warn: { _ in }
        )
        _ = try extractor.extract(
            inputPaths: [dsym.path], appVersion: "1.2.0", buildNumber: "42", demangle: false
        )
        #expect(invoked.values.contains("swift") == false)
    }

    @Test func rawBinaryInputResolvesToItself() throws {
        let binary = FileManager.default.temporaryDirectory
            .appending(component: "debris-raw-binary-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: binary.path, contents: Data())
        defer { try? FileManager.default.removeItem(at: binary) }

        let extractor = SymbolExtractor(runner: try makeRunner(), warn: { _ in })
        let payload = try extractor.extract(
            inputPaths: [binary.path], appVersion: "1.0", buildNumber: "1"
        )
        #expect(payload.symbolMaps.count == 2)
        #expect(payload.symbolMaps[0].binaryName == binary.lastPathComponent)
    }

    @Test func missingInputThrows() throws {
        let extractor = SymbolExtractor(runner: try makeRunner(), warn: { _ in })
        #expect(throws: ExtractionError.self) {
            try extractor.extract(
                inputPaths: ["/no/such/path"], appVersion: "1.0", buildNumber: "1"
            )
        }
    }

    @Test func overlongAppVersionThrows() throws {
        let extractor = SymbolExtractor(runner: try makeRunner(), warn: { _ in })
        #expect(throws: ExtractionError.self) {
            try extractor.extract(
                inputPaths: ["/ignored"],
                appVersion: String(repeating: "1", count: 65),
                buildNumber: "1"
            )
        }
    }
}

@Suite struct PayloadEncodingTests {
    @Test func uint64OffsetsSerializeAsExactIntegerLiterals() throws {
        let payload = SymbolUploadPayload(
            appVersion: "1.0",
            buildNumber: "1",
            symbolMaps: [
                SymbolMap(
                    binaryUUID: "9F0DA0DE-3C7B-3E4F-8F6E-0102030405AB",
                    binaryName: "MyApp",
                    symbols: [
                        Symbol(offset: 9_007_199_254_740_993, name: "_past2to53"),  // 2^53 + 1
                        Symbol(offset: UInt64.max, name: "_atTheEnd"),
                    ]
                )
            ]
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let json = String(decoding: try encoder.encode(payload), as: UTF8.self)

        // Exact integer literals — a Double round-trip would corrupt both.
        #expect(json.contains("[9007199254740993,\"_past2to53\"]"))
        #expect(json.contains("[18446744073709551615,\"_atTheEnd\"]"))
        #expect(json.contains("\"schemaVersion\":1"))
    }

    @Test func symbolsRoundTripThroughTwoElementArrays() throws {
        let json = Data("""
            {"schemaVersion":1,"appVersion":"1.0","buildNumber":"1","symbolMaps":[
            {"binaryUUID":"9F0DA0DE-3C7B-3E4F-8F6E-0102030405AB","binaryName":"MyApp",
            "symbols":[[0,"_main"],[18446744073709551615,"_end"]]}]}
            """.utf8)
        let payload = try JSONDecoder().decode(SymbolUploadPayload.self, from: json)
        #expect(payload.symbolMaps[0].symbols == [
            Symbol(offset: 0, name: "_main"),
            Symbol(offset: UInt64.max, name: "_end"),
        ])
    }
}
