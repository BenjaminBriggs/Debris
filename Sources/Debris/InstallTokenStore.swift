import Foundation

/// The 30-day rotating install token: a random, app-scoped UUID attached to
/// every diagnostic and metric report so the dashboard can count distinct
/// devices ("users affected", crash-free users).
///
/// The privacy guarantee lives here, on the client, where it is verifiable:
/// the token rotates every `epochDays` days and the old value is destroyed,
/// so reports more than one epoch apart are unlinkable no matter what the
/// server stores. The token is never derived from hardware (no IDFV), never
/// shared across apps, and resets on reinstall. A device reporting on both
/// sides of a rotation counts as two "users" that month — accepted; counts
/// read slightly high at epoch boundaries rather than linkability reading
/// long.
actor InstallTokenStore {
    static let epochDays = 30

    private struct State: Codable {
        var token: UUID
        var createdOn: Date
        /// Uniform 0..<1, rolled with the token: the install is in the
        /// reporting cohort while `roll < sample_rate`, so a rate change
        /// applies immediately without re-rolling, and each rotation re-rolls
        /// so no install is silently excluded forever. Optional for files
        /// written before sampling existed — backfilled on first read.
        var roll: Double?
    }

    /// The token plus the sampling roll it was minted with.
    struct Identity {
        let token: UUID
        let roll: Double
    }

    private let directory: URL
    private let now: @Sendable () -> Date
    private let randomRoll: @Sendable () -> Double
    private let fileManager = FileManager.default
    /// A token minted while its file couldn't be written (disk full). Kept
    /// so every call this process returns the same token — minting afresh
    /// per call would make one device look like many — and re-saved on the
    /// next call.
    private var unsaved: State?

    init(
        directory: URL? = nil,
        now: @escaping @Sendable () -> Date = Date.init,
        randomRoll: @escaping @Sendable () -> Double = { Double.random(in: 0..<1) }
    ) {
        self.directory = directory ?? DebrisContainer.base.appending(component: "status")
        self.now = now
        self.randomRoll = randomRoll
    }

    /// The current token, rotating first if the epoch has elapsed. Nil while
    /// the token file exists but can't be read.
    func current() -> UUID? {
        identity()?.token
    }

    /// The current identity, rotating first if the epoch has elapsed. A
    /// missing or corrupt file starts a fresh epoch.
    ///
    /// Nil while the file exists but can't be read — data protection before
    /// the first unlock. Minting a replacement then would re-roll sampling
    /// and hand the same device a new token on every call; callers wait for
    /// the file instead (`readyIdentity()`).
    func identity() -> Identity? {
        let today = now()
        let stored: State?
        switch read() {
        case .unreadable: return nil
        case .state(let state): stored = state
        case .missing, .corrupt: stored = nil
        }
        // A failed write left this process's token unsaved: it stays the
        // token (re-minting or re-rolling per call would make one device
        // look like many) and is re-saved.
        if let unsaved, isCurrent(unsaved, today: today) {
            save(unsaved)
            return Identity(token: unsaved.token, roll: unsaved.roll ?? 0)
        }
        if var state = stored, isCurrent(state, today: today) {
            if state.roll == nil {
                state.roll = randomRoll()
                save(state)
            }
            return Identity(token: state.token, roll: state.roll ?? 0)
        }
        let fresh = State(token: UUID(), createdOn: today, roll: randomRoll())
        save(fresh)
        return Identity(token: fresh.token, roll: fresh.roll ?? 0)
    }

    /// `identity()`, waiting out an unreadable token file (before the first
    /// unlock, nothing Debris writes is readable or writable either) rather
    /// than stamping a report with a throwaway token. Nil only if cancelled.
    func readyIdentity(retryInterval: TimeInterval = 10) async -> Identity? {
        while Task.isCancelled == false {
            if let identity = identity() { return identity }
            try? await Task.sleep(nanoseconds: UInt64(retryInterval * 1_000_000_000))
        }
        return nil
    }

    /// Within its epoch. A creation date in the future means the clock went
    /// backwards (or the token was minted while it ran ahead): treated as
    /// expired, or such a token would never rotate.
    private func isCurrent(_ state: State, today: Date) -> Bool {
        guard state.createdOn <= today,
              let expiry = Calendar(identifier: .gregorian).date(
                  byAdding: .day, value: Self.epochDays, to: state.createdOn
              )
        else { return false }
        return today < expiry
    }

    // MARK: - File

    private enum ReadResult {
        case missing
        case unreadable
        case corrupt
        case state(State)
    }

    private var fileURL: URL { directory.appending(component: "install-token.json") }

    private func read() -> ReadResult {
        guard fileManager.fileExists(atPath: fileURL.path) else { return .missing }
        guard let data = try? Data(contentsOf: fileURL) else { return .unreadable }
        guard let state = try? JSONDecoder().decode(State.self, from: data) else { return .corrupt }
        return .state(state)
    }

    private func save(_ state: State) {
        do {
            let data = try JSONEncoder().encode(state)
            // Excluded from backup like every data directory: a restored
            // token would be shared by two devices for the rest of its epoch.
            try DebrisContainer.prepareDataDirectory(directory)
            #if os(iOS)
            try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try data.write(to: fileURL, options: [.atomic])
            #endif
            unsaved = nil
        } catch {
            unsaved = state
        }
    }
}
