import Foundation

/// The one place the wire encoding is defined, so client and server always
/// agree: ISO 8601 dates with fractional seconds.
///
/// The encoding is canonical: keys sorted, slashes unescaped, no
/// whitespace. A given report always encodes to the same bytes, which is
/// what lets the SDK's tests match the published fixtures in
/// `Spec/fixtures/` byte for byte. Readers must not depend on key order.
public enum CrashReportCoding {
    private static let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let plain = Date.ISO8601FormatStyle()

    public static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(date.formatted(fractional))
        }
        return encoder
    }

    public static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let string = try container.decode(String.self)
            if let date = try? fractional.parse(string) {
                return date
            }
            if let date = try? plain.parse(string) {
                return date
            }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Not an ISO 8601 date: \(string)"
            )
        }
        return decoder
    }
}
