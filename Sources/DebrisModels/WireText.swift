extension String {
    /// The first `limit` Unicode scalars, for trimming free text to a wire
    /// limit. The schema's `maxLength` counts code points, and DebrisServer
    /// counts characters and allows at most 4 UTF-8 bytes per character;
    /// `limit` scalars is within all three. `prefix(limit)` is not: one
    /// character can hold many scalars, so 500 flag emoji are 500
    /// characters, 1,000 code points and 4,000 bytes.
    package func truncated(toScalars limit: Int) -> String {
        guard utf8.count > limit else { return self }
        return String(unicodeScalars.prefix(limit))
    }
}
