/// The `sampleRate` values both ends of the wire accept. The server weights
/// counts by `1 / sampleRate`, so the floor keeps that weight finite and its
/// integer aggregates in range; the SDK clamps configured rates into it.
public enum SampleRateLimits {
    public static let range: ClosedRange<Double> = 0.001...1
}
