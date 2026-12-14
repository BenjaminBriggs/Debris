import Foundation
import Testing

@testable import DebrisSymbolsKit

/// Holds `Spec/fixtures/symbols/` and the invalid symbol-upload fixtures to
/// what `debris-symbols` sends (before gzip): each file, minus its
/// whitespace, must equal `SymbolUploadPayload.encoder()`'s bytes for the
/// same value. The report and metrics fixtures are held the same way in
/// DebrisModelsTests.
@Suite struct SymbolContractFixtureTests {
    static let appUUID = "8EA6FE07-CD91-3D42-BB7A-4E3832AA9E5A"

    static let symbolMap = SymbolMap(
        binaryUUID: appUUID,
        binaryName: "DemoApp",
        symbols: [
            Symbol(offset: 4_096, name: "main"),
            Symbol(offset: 64_512, name: "DemoApp.CheckoutView.body.getter : some SwiftUI.View"),
            Symbol(offset: 81_920, name: "DemoApp.Basket.load() async throws -> DemoApp.Basket"),
        ],
        textSectionEnd: 131_072
    )

    static let upload = SymbolUploadPayload(appVersion: "1.4.0", buildNumber: "112", symbolMaps: [symbolMap])

    /// Path under `Spec/fixtures/` → the payload it holds.
    static let fixtures: [(file: String, payload: SymbolUploadPayload)] = [
        ("symbols/upload.json", upload),
        ("invalid/symbols-unsupported-schema.json", {
            var payload = upload
            payload.schemaVersion = 2
            return payload
        }()),
        ("invalid/symbols-empty.json", SymbolUploadPayload(appVersion: "1.4.0", buildNumber: "112", symbolMaps: [])),
        ("invalid/symbols-unsorted.json", {
            var payload = upload
            payload.symbolMaps[0].symbols.reverse()
            return payload
        }()),
    ]

    @Test(.disabled(if: SymbolSpecFiles.writing, "rewriting the fixtures"), arguments: fixtures.map(\.file))
    func fixtureIsWhatTheCLISends(file: String) throws {
        let payload = try #require(Self.fixtures.first { $0.file == file }).payload
        let published = try SymbolSpecFiles.fixture(file)
        let wire = try SymbolUploadPayload.encoder().encode(payload)
        #expect(String(decoding: SymbolSpecFiles.minified(published), as: UTF8.self)
            == String(decoding: wire, as: UTF8.self))
        #expect(try JSONDecoder().decode(SymbolUploadPayload.self, from: published) == payload)
    }

    /// `DEBRIS_WRITE_FIXTURES=1 swift test --filter SymbolContractFixtureTests`
    /// rewrites these fixtures from the values above (and skips the check,
    /// which would race the writer).
    @Test(.enabled(if: SymbolSpecFiles.writing))
    func writeFixtures() throws {
        for (file, payload) in Self.fixtures {
            let wire = try SymbolUploadPayload.encoder().encode(payload)
            try SymbolSpecFiles.write(SymbolSpecFiles.prettyPrinted(wire), to: file)
        }
    }
}

/// The repository's `Spec/fixtures/` folder, read from the source tree.
/// (DebrisModelsTests has the same helpers; test targets can't share code.)
enum SymbolSpecFiles {
    static let fixturesURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // DebrisSymbolsKitTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // repository root
        .appendingPathComponent("Spec/fixtures")

    static let writing = ProcessInfo.processInfo.environment["DEBRIS_WRITE_FIXTURES"] == "1"

    static func fixture(_ file: String) throws -> Data {
        try Data(contentsOf: fixturesURL.appendingPathComponent(file))
    }

    static func write(_ data: Data, to file: String) throws {
        let url = fixturesURL.appendingPathComponent(file)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    /// Two-space indents, `"key": value`, `{}`/`[]` when empty, and a final
    /// newline; `minified` undoes it exactly.
    static func prettyPrinted(_ compact: Data) -> Data {
        let bytes = Array(compact)
        var output = Data(capacity: bytes.count * 2)
        var level = 0
        var inString = false
        var escaped = false
        func newline() {
            output.append(UInt8(ascii: "\n"))
            output.append(contentsOf: repeatElement(UInt8(ascii: " "), count: level * 2))
        }
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            if inString {
                output.append(byte)
                if escaped {
                    escaped = false
                } else if byte == UInt8(ascii: "\\") {
                    escaped = true
                } else if byte == UInt8(ascii: "\"") {
                    inString = false
                }
                continue
            }
            switch byte {
            case UInt8(ascii: "\""):
                inString = true
                output.append(byte)
            case UInt8(ascii: "{"), UInt8(ascii: "["):
                output.append(byte)
                let close = byte == UInt8(ascii: "{") ? UInt8(ascii: "}") : UInt8(ascii: "]")
                if index < bytes.count, bytes[index] == close {
                    output.append(close)
                    index += 1
                } else {
                    level += 1
                    newline()
                }
            case UInt8(ascii: "}"), UInt8(ascii: "]"):
                level -= 1
                newline()
                output.append(byte)
            case UInt8(ascii: ","):
                output.append(byte)
                newline()
            case UInt8(ascii: ":"):
                output.append(contentsOf: [UInt8(ascii: ":"), UInt8(ascii: " ")])
            default:
                output.append(byte)
            }
        }
        output.append(UInt8(ascii: "\n"))
        return output
    }

    /// `json` without the whitespace between tokens.
    static func minified(_ json: Data) -> Data {
        var output = Data(capacity: json.count)
        var inString = false
        var escaped = false
        for byte in json {
            if inString {
                output.append(byte)
                if escaped {
                    escaped = false
                } else if byte == UInt8(ascii: "\\") {
                    escaped = true
                } else if byte == UInt8(ascii: "\"") {
                    inString = false
                }
                continue
            }
            switch byte {
            case UInt8(ascii: " "), UInt8(ascii: "\n"), UInt8(ascii: "\r"), UInt8(ascii: "\t"):
                continue
            case UInt8(ascii: "\""):
                inString = true
                output.append(byte)
            default:
                output.append(byte)
            }
        }
        return output
    }
}
