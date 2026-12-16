import Foundation

/// Splits a payload into requests the server accepts: at most
/// `maxSymbolMaps` maps and `maxRequestBytes` of uncompressed JSON each. A
/// single map larger than the byte budget travels alone. Every request
/// repeats the app version and build number.
public enum SymbolUploadPlanner {
    public static func requests(
        for payload: SymbolUploadPayload,
        maxBytes: Int = SymbolUploadLimits.maxRequestBytes,
        maxMaps: Int = SymbolUploadLimits.maxSymbolMaps
    ) throws -> [SymbolUploadPayload] {
        let encoder = SymbolUploadPayload.encoder()
        // The envelope with no maps, plus a comma per map, bounds the overhead.
        let envelopeBytes = try encoder.encode(
            SymbolUploadPayload(appVersion: payload.appVersion, buildNumber: payload.buildNumber, symbolMaps: [])
        ).count

        var requests: [SymbolUploadPayload] = []
        var current: [SymbolMap] = []
        var currentBytes = envelopeBytes
        for map in payload.symbolMaps {
            let mapBytes = try encoder.encode(map).count + 1
            if current.isEmpty == false, current.count >= maxMaps || currentBytes + mapBytes > maxBytes {
                requests.append(chunk(payload, current))
                current = []
                currentBytes = envelopeBytes
            }
            current.append(map)
            currentBytes += mapBytes
        }
        if current.isEmpty == false {
            requests.append(chunk(payload, current))
        }
        return requests
    }

    private static func chunk(_ payload: SymbolUploadPayload, _ maps: [SymbolMap]) -> SymbolUploadPayload {
        SymbolUploadPayload(
            schemaVersion: payload.schemaVersion,
            appVersion: payload.appVersion,
            buildNumber: payload.buildNumber,
            symbolMaps: maps
        )
    }
}
