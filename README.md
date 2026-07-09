# Debris

Privacy-preserving crash reporting for iOS, built on MetricKit. Debris collects
the diagnostics Apple already generates on-device (crashes, hangs, and
optionally CPU/disk-write exceptions and slow launches), converts them to a
compact JSON wire format, and uploads them to your own
[DebrisServer](../DebrisServer).

- **iOS 18+**, Swift 6, zero dependencies.
- **No identifiers.** No device ID, no install ID, no IPs stored server-side.
  Reports are deliberately uncorrelatable across launches.
- **Offline-safe.** MetricKit persists diagnostics on-device until the next
  launch; Debris then queues reports on disk and retries upload every launch
  until the server accepts them (capped at 100 pending reports).

## Integration

1. Add the package and link the `Debris` product into your app target.
2. In the Debris dashboard, open your app's page and download
   `DebrisConfig.plist`; add it to your app target.
3. Start the reporter early in launch:

```swift
import Debris

@main
struct DemoApp: App {
    init() {
        try? DebrisReporter.shared.start()
    }
    ...
}
```

`start()` reads `DebrisConfig.plist` (`endpoint_url`, `api_key`, optional
`collects` array: `crashes`, `hangs`, `cpu_exceptions`, `disk_write_exceptions`,
`app_launches`). Use `start(configuration:)` to configure in code instead.

## Products

| Product | Use |
|---|---|
| `Debris` | The iOS reporter (imports MetricKit). |
| `DebrisModels` | Platform-agnostic wire models shared with DebrisServer. |

## What gets collected

Per diagnostic: exception type/code/signal, termination reason, hang/launch
durations, the unsymbolicated call stack tree (binary name + UUID + offset),
app version/build, OS version, and hardware family (e.g. `iPhone15,3`). Call
stacks are **not symbolicated** — symbolicate offline with your dSYMs using the
stored binary UUIDs and offsets.

Deliberately not collected: `MXMetricPayload` metrics (battery, location
activity, cellular), NSException `composedMessage` (can embed user content),
region/locale, and any identifier.

## Testing

MetricKit does not produce diagnostics in the Simulator. Unit tests run against
protocol mocks and a captured payload fixture (`swift test`, or via Xcode on an
iOS Simulator destination). To test end to end: run your app on a device, crash
it, relaunch — the diagnostic is delivered on the next launch. Xcode's
Debug ▸ Simulate MetricKit Payload also works on a physical device.

## Development

The sibling checkout layout matters: DebrisServer depends on this package via
`.package(path: "../Debris")` during development.
