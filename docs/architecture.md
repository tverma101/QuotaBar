# Architecture

A high-level map of how QuotaBar is put together, for people working on the code. For what the app
*does*, start with the [behavior docs](README.md).

## The shape of the app

QuotaBar is a SwiftPM package with a shared module and two thin executables — there is no Xcode project.
The main executable is a menu-bar app: a SwiftUI interface hosted inside an AppKit status item and panel.
The code is grouped by role:

- `App/` — startup and the AppKit bridge (status item, panel, the app entry point).
- `Models/` — the small value types the rest of the app speaks in (`MetricLine`, `WidgetData`, descriptors).
- `Providers/` — one folder per provider (Claude, Codex, Cursor, Devin, Grok, OpenCode, …).
- `Stores/` — the mutable state the UI observes.
- `Services/` — shared infrastructure (HTTP, the local API, process running).
- `Support/` — small shared helpers (formatting, parsing, animations).
- `Views/` — the SwiftUI screens (dashboard, customize, settings, menu-bar strip).
- `CQuotabarCore/` — C ABI for the [Rust core](rust-core.md): a static library of hot primitives
  (today, the Claude usage-line parser) that Swift calls over FFI.

## Composition root

`AppContainer` is the one place that wires everything together. At launch it builds the list of
providers, turns it into a `WidgetRegistry`, creates the stores, starts the periodic refresh loop, and
starts the local HTTP API. Everything else receives what it needs from here rather than reaching for
globals, which keeps the pieces testable in isolation.

The `quotabar` executable imports the same module. A normal invocation reads `ProviderSnapshotCache`
and exits; `--force` constructs the canonical `ProviderCatalog` and calls `WidgetDataStore`'s forced
refresh path before reading. Providers annotate the scalar resources they export through the stable
limits contract; the CLI and `/v1/limits` share one serializer over those same normalized snapshots.
It never launches the GUI or duplicates provider, auth, pricing, or mapping logic.

## The provider pipeline

Each provider is a small module that conforms to `ProviderRuntime`. A refresh flows through three parts:

1. **Auth store** — reads credentials that already exist on the machine (config files, keychain). QuotaBar
   never asks the user to paste tokens.
2. **Usage client** — makes the HTTP calls to the provider's API.
3. **Mapper** — turns the provider's response into the app's own vocabulary: a `ProviderSnapshot`
   containing typed widget values (`.progress`, `.values`, `.badge`, `.chart`) plus `.text` notices that
   remain available through the local API but do not render as widgets.

Because every provider produces the same normalized `MetricLine` shapes, the UI renders them all the same
way and doesn't need to know provider-specific details. To add one, see
[Adding a provider](adding-a-provider.md).

Claude, Codex, and pi share `IncrementalJSONLScanner` for local JSONL history. Its per-file parsed events
are cached by path, size, content modification time, and attribute modification time in a versioned
Application Support store, partitioned by provider/home identity. Provider instances reading the same
home share one scanner actor, which avoids duplicate parsing across cards; the disk store provides the
reuse across process launches. Claude also path-deduplicates overlapping config roots, and the OpenCode
gateway fold shares Claude's source identity so a cold refresh does not parse the same terminal sessions
under a second cache key. Scans drop source-file records as their modification dates leave the requested
history window, while aggregation and pricing still run on every refresh from the cached events.

The launch refresh serializes provider starts once, then returns to concurrent refreshes for the normal
cadence. This preserves stale-while-revalidate display while preventing a large multi-account local
corpus from competing with every network provider during app startup.

## Stores

The UI reads from a few observable stores:

- `WidgetDataStore` — the latest snapshot per provider, plus refresh and caching. It keeps machine-local
  cached snapshots separate from rendered snapshots so peer history can never be written back out and
  counted again.
- `LayoutStore` — which metrics are shown, the provider/metric order, and which metrics are starred for the
  menu bar.
- `ProviderEnablementStore` — which providers the user has turned on or off.
- `ICloudUsageSyncStore` — one coordinated, atomic history file per Mac, iCloud metadata notifications,
  and the visible device/error state. File access is injected for lifecycle and failure tests.

Refresh runs on a timer in `AppContainer`; each pass respects the cache, so the network is only hit once a
snapshot has actually expired.

The AppKit panel remains mounted after it is ordered out, but time-driven SwiftUI content does not run in
the background: `VisibilityGatedPeriodicTimeline` structurally mounts low-frequency countdown/age clocks
only while `PopoverTransparencyStore.popoverShown` is true. Continuous easter-egg animation uses the same
visibility gate. This keeps the panel responsive when opened without leaving display links or periodic
timers consuming idle CPU while it is hidden. The menu-bar image observer separately coalesces rapid
observable writes into one delayed render and skips reapplying the same memoized image.

Providers with spend tiles carry an explicit history scope beside their export descriptors. Machine-local
sources can be summed across device files; account-wide sources such as Cursor cannot. `WidgetDataStore`
re-renders only the spend rows from the union, leaving quota and error state local.

## The AppKit bridge

macOS menu-bar apps live in an `NSStatusItem`. QuotaBar shows its content in a custom, key-capable
`NSPanel` rather than an `NSPopover`: a popover's window is only key while the whole app is active, and
activating a menu-bar (accessory) app is asynchronous and unreliable on recent macOS, so a popover
ends up unable to receive keystrokes until a second click. A non-activating `NSPanel` whose
`canBecomeKey` is `true` takes key focus the instant it opens, so keyboard navigation and the Settings
shortcut recorder just work. `App/` owns that AppKit layer and hosts the SwiftUI views inside it, so
the bulk of the UI can stay plain SwiftUI.

SwiftUI measures each screen's content and drives panel resizing on the same animation clock as screen
navigation. The panel's shadow updates once its size settles. The dashboard and Customize keep reorder
frames relative to the scrolling content. Each row reports changes directly and scrolling moves a
single shared origin. Drag handlers use content coordinates for hit testing and panel coordinates
for the floating preview. These measurements stay outside observable view state. The dashboard
owns its scroll position locally. While it scrolls, the panel holds its height and applies the
latest measured target when scrolling ends.
Settings stays mounted after its first visit so returning to it reuses its native controls.

## Windows panel rendering

The Classic panel observes when the end of the scroll content becomes visible to update its fade.
The browser handles scrolling without measuring the panel on each scroll event.
Modern keeps metric placement available in Customize. It formats dashboard rows only on the
dashboard, and its display clock runs on the dashboard and History.

## Platform support

QuotaBar runs on macOS 15 (Sequoia) and later. It is built against the latest SDK and back-deploys:
on macOS 26 (Tahoe) it uses the system's Liquid Glass controls, and on macOS 15 it falls back to the
standard controls with the same behavior (the footer still pins, the buttons keep their states). Every
one of those version checks lives in a single file — `Support/LiquidGlassFallbacks.swift` — so the views
stay free of `#available` checks.

The development build (`script/build_and_run.sh`) stays host-architecture only. A production build with
`RELEASE=1` requires an exact `v…` Git tag, derives the app version from that tag, and packages universal
arm64 + x86_64 app and CLI binaries for distribution.

## Local HTTP API

A small loopback server exposes the current usage as JSON on `127.0.0.1:6736` for other local tools. See
[Local HTTP API](local-http-api.md) for the endpoints and the privacy tradeoff.
