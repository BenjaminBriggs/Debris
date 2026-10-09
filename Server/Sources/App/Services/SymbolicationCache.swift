import Foundation
import Vapor

/// The symbolicated rendering of one crash's stacks, plus which of its
/// binaries had no map — everything the detail pages derive from the
/// symbol tables.
struct SymbolicatedStacks: Sendable {
    let threads: [CrashesController.ThreadContext]
    let missingSymbols: [String]
}

/// Per-process, byte-bounded LRU of decoded symbol maps keyed by (app,
/// binary UUID). The old cache held finished stacks per *crash*, so twenty
/// crashes from one build decoded the same multi-megabyte map twenty times,
/// any upload threw everything away, and concurrent opens of one crash all
/// decoded in parallel. Now:
/// - one decode per map, shared by every crash that references it;
/// - concurrent requests for a map await the same in-flight load;
/// - an upload invalidates only the UUIDs it wrote, and a load that raced
///   an invalidation is returned to its callers but never cached (the
///   generation is captured before the load starts);
/// - absent maps are cached as absent, so a crash full of system binaries
///   doesn't re-query them on every view.
/// Other instances fall back to the TTL — it's a cache, not truth.
actor SymbolicationCache {
    struct Key: Hashable, Sendable {
        let appID: UUID
        let binaryUUID: String
    }

    private struct Entry {
        let map: LoadedSymbolMap?
        let bytes: Int
        let generation: Int
        let insertedAt: Date
        var lastUse: UInt64
    }

    let maxBytes: Int
    let ttl: TimeInterval

    private var entries: [Key: Entry] = [:]
    private var inFlight: [Key: Task<LoadedSymbolMap?, Error>] = [:]
    /// Per-key invalidation counters; a missing key reads as 0.
    private var generations: [Key: Int] = [:]
    /// Bumped by `bumpGeneration()`: invalidates every key at once.
    private var epoch = 0
    private var totalBytes = 0
    private var tick: UInt64 = 0

    init(maxBytes: Int = 256 << 20, ttl: TimeInterval = 600) {
        self.maxBytes = maxBytes
        self.ttl = ttl
    }

    /// The maps for `binaryUUIDs` (normalized UUIDs), loading what isn't
    /// cached with one call to `load`. Absent maps are simply missing from
    /// the result.
    func maps(
        appID: UUID, binaryUUIDs: [String],
        load: @escaping @Sendable ([String]) async throws -> [String: LoadedSymbolMap]
    ) async throws -> [String: LoadedSymbolMap] {
        var result: [String: LoadedSymbolMap] = [:]
        var waiting: [(String, Task<LoadedSymbolMap?, Error>)] = []
        var missing: [Key] = []
        let now = Date()

        for uuid in Set(binaryUUIDs) {
            let key = Key(appID: appID, binaryUUID: uuid)
            if var entry = entries[key], entry.generation == generation(of: key),
                now.timeIntervalSince(entry.insertedAt) < ttl
            {
                tick += 1
                entry.lastUse = tick
                entries[key] = entry
                if let map = entry.map { result[uuid] = map }
            } else if let task = inFlight[key] {
                waiting.append((uuid, task))
            } else {
                missing.append(key)
            }
        }

        var started: [(key: Key, task: Task<LoadedSymbolMap?, Error>, generation: Int)] = []
        if missing.isEmpty == false {
            let uuids = missing.map(\.binaryUUID)
            let batch = Task { try await load(uuids) }
            for key in missing {
                let task = Task<LoadedSymbolMap?, Error> {
                    try await batch.value[key.binaryUUID]
                }
                inFlight[key] = task
                waiting.append((key.binaryUUID, task))
                // Captured now, before the load can race an invalidation.
                started.append((key, task, generation(of: key)))
            }
        }

        var failure: Error?
        for (uuid, task) in waiting {
            do {
                if let map = try await task.value { result[uuid] = map }
            } catch {
                failure = failure ?? error
            }
        }
        // The caller that started a load settles it, success or not, so a
        // failed load never strands its in-flight entry.
        for load in started {
            settle(load.key, task: load.task, result: await load.task.result, startedAt: load.generation)
        }
        if let failure { throw failure }
        return result
    }

    /// Drops the given UUIDs (an upload just wrote them) on this instance.
    /// A load already in flight for one of them finishes for its callers but
    /// is never cached, and later callers start a fresh load.
    func invalidate(appID: UUID, binaryUUIDs: [String]) {
        for uuid in binaryUUIDs {
            let key = Key(appID: appID, binaryUUID: uuid)
            generations[key, default: 0] += 1
            inFlight[key] = nil
            if let entry = entries.removeValue(forKey: key) {
                totalBytes -= entry.bytes
            }
        }
    }

    /// Invalidates everything (paths that don't know which UUIDs changed).
    func bumpGeneration() {
        epoch += 1
        inFlight.removeAll()
        entries.removeAll()
        totalBytes = 0
    }

    private func generation(of key: Key) -> Int {
        epoch &* 1_000_003 &+ generations[key, default: 0]
    }

    /// Caches a finished load unless it failed or was invalidated meanwhile.
    private func settle(
        _ key: Key, task: Task<LoadedSymbolMap?, Error>,
        result: Result<LoadedSymbolMap?, Error>, startedAt: Int
    ) {
        if inFlight[key] == task { inFlight[key] = nil }
        guard case .success(let map) = result, generation(of: key) == startedAt else { return }
        insert(key, map: map, generation: startedAt)
    }

    private func insert(_ key: Key, map: LoadedSymbolMap?, generation: Int) {
        let bytes = map?.bytes ?? 64
        if let old = entries.removeValue(forKey: key) { totalBytes -= old.bytes }
        guard bytes <= maxBytes else { return }
        tick += 1
        entries[key] = Entry(
            map: map, bytes: bytes, generation: generation, insertedAt: Date(), lastUse: tick)
        totalBytes += bytes
        while totalBytes > maxBytes,
            let oldest = entries.min(by: { $0.value.lastUse < $1.value.lastUse })
        {
            entries.removeValue(forKey: oldest.key)
            totalBytes -= oldest.value.bytes
        }
    }

    /// Test seam: whether a map (or its absence) is cached for the key.
    func isCached(appID: UUID, binaryUUID: String) -> Bool {
        entries[Key(appID: appID, binaryUUID: binaryUUID)] != nil
    }
}

struct SymbolicationCacheKey: StorageKey {
    typealias Value = SymbolicationCache
}

extension Application {
    /// Created eagerly in configure.swift (single-threaded) so concurrent
    /// requests never race to make it.
    var symbolicationCache: SymbolicationCache {
        if let existing = storage[SymbolicationCacheKey.self] {
            return existing
        }
        let cache = SymbolicationCache()
        storage[SymbolicationCacheKey.self] = cache
        return cache
    }
}
