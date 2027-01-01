# Architecture

A high-level map of how QuotaBar is put together, for people working on the code. For what the app
*does*, start with the [behavior docs](../README.md).

## The shape of the app

QuotaBar is a SwiftPM package with a shared module and two thin executables — there is no Xcode project.
The main executable is a menu-bar app: a SwiftUI interface hosted inside an AppKit status item and panel.
The code is grouped by role:

- `App/` — startup and the AppKit bridge (status item, panel, the app entry point).
- `Models/` — the small value types the rest of the app speaks in (`MetricLine`, `WidgetData`, descriptors).
- `Providers/` — one folder per provider (Claude, Codex, Cursor, Devin, Grok, OpenCode, …).
- `Stores/` — the mutable state the UI observes. `Stores/Settings/` holds each preference's type and
  storage key; `Stores/Layout/` holds the dashboard layout (order, visibility, stars, undo).
- `Services/` — shared infrastructure (HTTP, the local API, process running).
- `Support/` — small shared helpers (formatting, parsing, animations).
- `Updates/` — the updater that only public builds turn on: feed, verification, replacement, and state.
- `Views/` — the SwiftUI screens, one folder per area:
  - `Dashboard/` — the provider cards, metric rows, and Total Spend.
  - `Accounts/` — the combined card for several accounts of one provider, and its sign-in rows.
  - `Details/` — the hover and click detail popovers (trends, model usage, reset credits).
  - `Customize/` — choosing providers and metrics, reordering, API keys.
  - `Settings/` — one file per Settings section, built from the shared `SettingsComponents`.
  - `History/`, `ShareCard/` — the history dashboard and the shareable screenshot cards.
  - `Popover/` — the popover chrome: header, footer, scrolling, and panel sizing.
  - `Updates/` — the dashboard's update question.
  - `Components/` — small reusable pieces (tooltips, pills, blurred account names, drag reordering).
- `CQuotabarCore/` — C ABI for the [Rust engine](rust-core.md), which handles macOS provider refreshes
  and also exposes local scanning and pricing primitives.

## Composition root

`AppContainer` is the one place that wires everything together. At launch it builds the list of
providers, turns it into a `WidgetRegistry`, creates the stores, starts the periodic refresh loop, and
starts the local HTTP API. Everything else receives what it needs from here rather than reaching for
globals, which keeps the pieces testable in isolation.

The `quotabar-cli` executable imports the same module. A normal invocation reads `ProviderSnapshotCache`
and exits; `--force` constructs the canonical `ProviderCatalog` and calls `WidgetDataStore`'s forced
refresh path before reading. Providers annotate the scalar resources they export through the stable
limits contract; the CLI and `/v1/limits` share one serializer over those same normalized snapshots.
It never launches the GUI or duplicates provider, auth, pricing, or mapping logic.

The app can prepare large, immutable provider snapshot JSON fragments on a dedicated serial queue.
The final cache merge and write remains synchronous with in-memory publication on the app's actor:
a canceled, disabled, or superseded request cannot write after its ownership is lost. The cache
still takes its cross-process lock around load, merge, and save, so the app and `quotabar-cli` cannot
overwrite each other. A prepared fragment is reused only if it exactly matches the final snapshot;
otherwise the normal encoder runs. This offloads candidate encoding, not the shared blob write.

When a single provider refresh changes one snapshot on the same local day, `WidgetDataStore` patches
that provider's widget entries in the derived view state plus session countdowns, which depend on
the current clock. Headers and totals still rebuild fully, and day rollovers, calendar/time-zone
changes, or any layout or display-setting change force all widgets to rebuild.

## The provider pipeline

On macOS, Swift provider adapters conform to `ProviderRuntime` and route refreshes to the Rust engine
through the C ABI. A refresh flows through three parts:

1. **Auth store** — reads credentials that already exist on the machine (config files, keychain). QuotaBar
   never asks the user to paste tokens.
2. **Usage client** — makes the HTTP calls to the provider's API.
3. **Mapper** — turns the provider's response into the app's own vocabulary: a `ProviderSnapshot`
   containing typed widget values (`.progress`, `.values`, `.badge`, `.chart`) plus `.text` notices that
   remain available through the local API but do not render as widgets.

Because every provider produces the same normalized `MetricLine` shapes, the UI renders them all the same
way and doesn't need to know provider-specific details. To add one, see
[Adding a provider](adding-a-provider.md).

The engine reuses incremental checkpoints for local accounting. Large folds can run in an isolated
worker process, while the parent owns publication of the resulting provider snapshot. See the
[Rust engine documentation](rust-core.md) for the ABI, host callbacks, and supported scan paths.
The [scanner performance design](scanner-performance.md) defines how to measure and reduce the work
in those paths while preserving accounting accuracy.

The launch refresh serializes provider starts once, then returns to concurrent refreshes for the normal
cadence. This preserves stale-while-revalidate display while preventing a large multi-account local
corpus from competing with every network provider during app startup.
Claude and Codex individual refreshes and setup checks use each card's configured account identity,
including cards for additional accounts.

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

AppKit keeps the panel window between opens. Closing it detaches the SwiftUI dashboard, stops its
clocks, and cancels pending Token Speed work. The menu-bar image observer separately coalesces rapid
changes into one delayed render and skips reapplying the same memoized image.

Token Speed waits 450 ms before a speculative scan. Opening the report starts any required read
immediately. The store consumes a manual refresh once, even across screen changes. Visible cards
derive their charts on demand and reuse up to three periods per source until the next report or panel
close. History also builds provider cards as they come into view and sends the chart columns to
Swift Charts in one plot.

Figures that change use `figureTransition()`, a crossfade. Do not use SwiftUI's rolling-digit `numericText`
transition, which can retain font-size-specific drawing caches during repeated updates. The crossfade
avoids that transition path; actual memory behavior depends on the platform and workload.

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

The pager owns a single top bar and adds a footer on Usage and History. Each page reports the height
of its scroll content directly to the panel height coordinator, keyed by screen. This keeps the two
measurements distinct during a slide and avoids rebuilding provider rows as the measurements arrive.
SwiftUI drives resizing and navigation on the same animation clock. The panel's shadow updates once
its size settles. The dashboard and Customize keep reorder
frames relative to the scrolling content. Each row reports changes directly and scrolling moves a
single shared origin. Drag handlers use content coordinates for hit testing and panel coordinates
for the floating preview. These measurements stay outside observable view state. The dashboard
owns its scroll position locally. While it scrolls, the panel holds its height and applies the
latest measured target when scrolling ends.
Settings stays mounted after its first visit so returning to it reuses its native controls.
A fresh panel starts at rest and adopts the stored navigation ID when it appears. It never mounts
the previous session's outgoing page. A newer navigation supersedes pending animation callbacks.

## Windows app

The Windows app is a separate native edge in `windows/`: a Tauri/Rust backend owns the tray,
window lifecycle, probe scheduler, encrypted provider-account store, local HTTP API, updater, and
thin SQLite history persistence, while a React/WebView2 frontend renders the dashboard and settings.
All 11 shared providers refresh in the shared [Rust engine](rust-core.md#refreshing-a-windows-provider-in-the-engine)
through `engine_bridge.rs`; their metadata and icons are embedded in `quotabar-core`, and duplicate
Windows plugins and scanners are deleted. The backend also links the engine for pricing and usage
accounting; `usage_history.sqlite3` keeps the existing schema and commands. Long-tail providers still
run as bundled JavaScript plugins inside a sandboxed QuickJS runtime with Rust host capabilities.
The [cross-platform proposal](cross-platform-consolidation.md) records the completed consolidation,
compatibility window, and remaining owner decisions.

### Panel rendering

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
[Local HTTP API](../local-http-api.md) for the endpoints and the privacy tradeoff.
