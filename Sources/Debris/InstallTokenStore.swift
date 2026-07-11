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
    private let fileManager = FileManager.default

    init(directory: URL? = nil, now: @escaping @Sendable () -> Date = Date.init) {
        self.directory = directory ?? URL.applicationSupportDirectory
            .appending(components: "Debris", "status")
        self.now = now
    }

    /// The current token, rotating first if the epoch has elapsed. A missing
    /// or unreadable file starts a fresh epoch.
    func current() -> UUID {
        identity().token
    }

    func identity() -> Identity {
        let today = now()
        if var state = read(),
           let expiry = Calendar(identifier: .gregorian).date(
               byAdding: .day, value: Self.epochDays, to: state.createdOn
           ),
           today < expiry {
            if state.roll == nil {
                state.roll = Double.random(in: 0..<1)
                write(state)
            }
            return Identity(token: state.token, roll: state.roll ?? 0)
        }
        let fresh = State(token: UUID(), createdOn: today, roll: Double.random(in: 0..<1))
        write(fresh)
        return Identity(token: fresh.token, roll: fresh.roll ?? 0)
    }

    // MARK: - File (same best-effort contract as StatusStore)

    private var fileURL: URL { directory.appending(component: "install-token.json") }

    private func read() -> State? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return try? JSONDecoder().decode(State.self, from: data)
    }

    private func write(_ state: State) {
        guard let data = try? JSONEncoder().encode(state) else { return }
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        #if os(iOS)
        try? data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try? data.write(to: fileURL, options: [.atomic])
        #endif
    }
}
