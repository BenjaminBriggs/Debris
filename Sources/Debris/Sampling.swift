/// The one install-cohort sampling gate, shared by every collection path
/// (diagnostics, metrics, non-fatals).
enum Sampling {
    /// In the reporting cohort while the epoch's roll is below the rate;
    /// out-of-cohort installs record and send nothing at all.
    static func admits(_ identity: InstallTokenStore.Identity, sampleRate: Double) -> Bool {
        identity.roll < sampleRate
    }

    /// The rate a report carries so the server can scale counts by
    /// 1/rate; nil when unsampled.
    static func wireRate(_ sampleRate: Double) -> Double? {
        sampleRate < 1 ? sampleRate : nil
    }
}
