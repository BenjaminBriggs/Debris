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

    /// The manifest's report and metrics fixtures are exactly the generated
    /// ones and the hand-written ones, and it names no file that doesn't
    /// exist. A fixture dropped from the generator would otherwise stay
    /// published, and unchecked, as the wire format moved on. (The symbols
    /// suite holds the symbols entries the same way, and `check.py` holds
    /// the manifest to the files on disk.)
    @Test(.disabled(if: SpecFiles.writing, "rewriting the fixtures")) func manifestListsEveryFixture() throws {
        struct Manifest: Decodable {
            struct Fixture: Decodable {
                let file: String
                let request: String
            }
            let fixtures: [Fixture]
        }
        let manifest = try JSONDecoder().decode(Manifest.self, from: SpecFiles.fixture("manifest.json"))
        let listed = Set(manifest.fixtures.map(\.file))
        #expect(listed.count == manifest.fixtures.count, "a file is listed twice")
        let expected = Set((ContractFixtures.valid + ContractFixtures.invalid).map(\.file))
            .union(ContractFixtures.handWritten)
        let reportsAndMetrics = Set(manifest.fixtures.filter { $0.request != "POST /api/v1/symbols" }.map(\.file))
        #expect(expected.subtracting(reportsAndMetrics).isEmpty,
                "not in the manifest: \(expected.subtracting(reportsAndMetrics).sorted())")
        #expect(reportsAndMetrics.subtracting(expected).isEmpty,
                "in the manifest, but neither generated nor hand-written: \(reportsAndMetrics.subtracting(expected).sorted())")
        for file in listed {
            #expect(throws: Never.self, "\(file) is listed but missing") { try SpecFiles.fixture(file) }
        }
    }

    /// Every stored property of every wire type is set in some valid
    /// fixture. An optional that no fixture sets is left out of the
    /// encoding, so a new field would otherwise ship with no fixture, and
    /// so no schema check, ever seeing it.
    @Test func validFixturesSetEveryField() {
        var coverage = FieldCoverage(module: "DebrisModels")
        for entry in ContractFixtures.valid {
            coverage.walk(entry.body)
        }
        #expect(coverage.seen.count > 50)
        #expect(coverage.neverSet.isEmpty, "no valid fixture sets \(coverage.neverSet.sorted())")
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

/// Walks a value with `Mirror` and records each stored property of each
/// type in `module`, and whether any instance had it set (not nil).
struct FieldCoverage {
    let module: String
    private(set) var seen: Set<String> = []
    private(set) var set: Set<String> = []
    var neverSet: Set<String> { seen.subtracting(set) }

    mutating func walk(_ value: Any) {
        let mirror = Mirror(reflecting: value)
        let type = String(reflecting: Swift.type(of: value))
        let ours = (mirror.displayStyle == .struct || mirror.displayStyle == .class)
            && type.hasPrefix(module + ".")
        for child in mirror.children {
            if ours, let label = child.label {
                seen.insert("\(type).\(label)")
                if Self.isNil(child.value) == false {
                    set.insert("\(type).\(label)")
                }
            }
            walk(child.value)
        }
    }

    static func isNil(_ value: Any) -> Bool {
        let mirror = Mirror(reflecting: value)
        return mirror.displayStyle == .optional && mirror.children.isEmpty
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
