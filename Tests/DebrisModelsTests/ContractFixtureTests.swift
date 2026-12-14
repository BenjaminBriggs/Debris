import Foundation
import Testing

@testable import DebrisModels

/// Holds `Spec/fixtures/` to what the SDK sends: each generated fixture,
/// minus its whitespace, must equal the SDK encoder's bytes for the same
/// value, and must decode back to that value. A wire change that isn't
/// reflected in the published fixtures fails here.
@Suite struct ContractFixtureTests {
    @Test(.disabled(if: SpecFiles.writing, "rewriting the fixtures"), arguments: ContractFixtures.valid.map(\.file))
    func validFixtureIsWhatTheSDKSends(file: String) throws {
        let entry = try #require(ContractFixtures.valid.first { $0.file == file })
        let published = try SpecFiles.fixture(file)
        #expect(String(decoding: SpecFiles.minified(published), as: UTF8.self)
            == String(decoding: try entry.body.wireBytes(), as: UTF8.self))
        #expect(try entry.body.decodes(from: published))
    }

    @Test(.disabled(if: SpecFiles.writing, "rewriting the fixtures"), arguments: ContractFixtures.invalid.map(\.file))
    func invalidFixtureMatchesItsValue(file: String) throws {
        let entry = try #require(ContractFixtures.invalid.first { $0.file == file })
        let published = try SpecFiles.fixture(file)
        #expect(String(decoding: SpecFiles.minified(published), as: UTF8.self)
            == String(decoding: try entry.body.wireBytes(), as: UTF8.self))
        if entry.decodes {
            #expect(try entry.body.decodes(from: published))
        }
    }

    /// The SDK's encoder is deterministic: the same report, the same bytes,
    /// whatever order its dictionaries hash into.
    @Test func encodingIsCanonical() throws {
        let body = ContractFixtures.Body.reports(ContractFixtures.submission(ContractFixtures.nonFatalReport))
        let first = try body.wireBytes()
        for _ in 0..<20 {
            #expect(try body.wireBytes() == first)
        }
        let text = String(decoding: first, as: UTF8.self)
        #expect(text.contains("\"nonFatalContext\":{\"attempt\":\"2\",\"screen\":\"checkout\",\"source\":\"cache/v2\"}"))
    }

    /// Every generated fixture is in the manifest, and the manifest names no
    /// file that doesn't exist.
    @Test(.disabled(if: SpecFiles.writing, "rewriting the fixtures")) func manifestListsEveryFixture() throws {
        struct Manifest: Decodable {
            struct Fixture: Decodable {
                let file: String
            }
            let fixtures: [Fixture]
        }
        let manifest = try JSONDecoder().decode(Manifest.self, from: SpecFiles.fixture("manifest.json"))
        let listed = Set(manifest.fixtures.map(\.file))
        #expect(listed.count == manifest.fixtures.count, "a file is listed twice")
        for entry in ContractFixtures.valid + ContractFixtures.invalid {
            #expect(listed.contains(entry.file), "\(entry.file) is not in the manifest")
        }
        for file in listed {
            #expect(throws: Never.self, "\(file) is listed but missing") { try SpecFiles.fixture(file) }
        }
    }

    /// `DEBRIS_WRITE_FIXTURES=1 swift test --filter ContractFixtureTests`
    /// rewrites the generated fixtures from the values above. The tests that
    /// read them sit that run out, since they would race the writer; run
    /// again without the variable to check.
    @Test(.enabled(if: SpecFiles.writing))
    func writeFixtures() throws {
        for entry in ContractFixtures.valid + ContractFixtures.invalid {
            try SpecFiles.write(SpecFiles.prettyPrinted(try entry.body.wireBytes()), to: entry.file)
        }
    }
}

/// Reads the repository's `Spec/` folder from the source tree.
enum SpecFiles {
    static let fixturesURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // DebrisModelsTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // repository root
        .appendingPathComponent("Spec/fixtures")

    /// `DEBRIS_WRITE_FIXTURES=1`: rewrite the fixtures instead of checking them.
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

    /// Indents canonical (whitespace-free) JSON two spaces a level, with
    /// `"key": value` and `{}`/`[]` for empty containers, plus a final
    /// newline. `minified` undoes it exactly.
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

    /// `json` without the whitespace between tokens: the bytes a canonical
    /// encoder would produce for the same document.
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
