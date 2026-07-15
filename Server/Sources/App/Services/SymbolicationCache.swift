import Foundation
import Vapor

/// The symbolicated rendering of one crash's stacks, plus which of its
/// binaries had no map — everything the detail pages derive from the
/// symbol tables.
struct SymbolicatedStacks: Sendable {
    let threads: [CrashesController.ThreadContext]
    let missingSymbols: [String]
}

/// Per-process cache of symbolicated stacks. Symbolication re-resolved
/// every frame on every crash-detail view; during an incident the hot
/// page is exactly the one being reloaded. Entries are keyed by crash id
/// and carry the upload generation: any symbol upload (API or dashboard
/// form) bumps it, invalidating everything at once on this instance.
/// Other instances fall back to the TTL — it's a cache, not truth.
actor SymbolicationCache {
    static let ttl: TimeInterval = 600
    static let maxEntries = 500

    private struct Entry {
        let generation: Int
        let insertedAt: Date
        let stacks: SymbolicatedStacks
    }

    private var entries: [UUID: Entry] = [:]
    /// Insertion order for cheap oldest-first eviction.
    private var order: [UUID] = []
    private var generation = 0

    func bumpGeneration() {
        generation += 1
    }

    func stacks(
        for crashID: UUID,
        compute: () async throws -> SymbolicatedStacks
    ) async rethrows -> SymbolicatedStacks {
        if let entry = entries[crashID],
            entry.generation == generation,
            Date().timeIntervalSince(entry.insertedAt) < Self.ttl {
            return entry.stacks
        }
        let stacks = try await compute()
        if entries[crashID] == nil {
            order.append(crashID)
        }
        entries[crashID] = Entry(generation: generation, insertedAt: Date(), stacks: stacks)
        while order.count > Self.maxEntries, let oldest = order.first {
            order.removeFirst()
            entries.removeValue(forKey: oldest)
        }
        return stacks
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
