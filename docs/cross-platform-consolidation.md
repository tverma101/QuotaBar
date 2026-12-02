# QuotaBar macOS/Windows Consolidation Proposal

## Executive recommendation

Use a **shared Rust core with two native shells**, not a single cross-platform UI.

- **macOS shell:** SwiftUI/AppKit, `NSStatusItem`/custom `NSPanel`, Keychain, Apple notifications, iCloud, Sparkle later.
- **Windows shell:** Tauri/React/WebView2, Win32 tray/window behavior, Windows credential mechanisms, Tauri updater.
- **Shared core:** deterministic usage meaning — pricing, scanners, parsing, aggregation, dedup/fingerprints, usage-history models, settings schema/migrations, diagnostics contracts, and golden fixtures.
- **Shell-owned capabilities:** network execution, secure credential access, file pickers/special directories, tray/menu bar rendering, notifications, updater installation, iCloud, analytics, and OS power/window lifecycle.

The right parity target is **semantic compatibility**, not pixel or implementation identity: the same account, files, clock, pricing snapshot, and settings should produce the same usage facts on both platforms, while each platform keeps native interactions and visual behavior.

This is the approach validated by public cross-platform systems:

- Mozilla created shared Rust components because separate Firefox sync implementations drifted and produced expensive cross-platform bugs. Its guidance is directly relevant: Rust components reduce duplicate logic, but still need application glue, and Rust is not automatically faster once FFI overhead is included.
- Crux formalizes the same boundary as a behavior core plus thin native shells. Its key lesson is to keep side effects behind a small number of explicit capabilities/ports instead of letting shared code call OS services directly.
- UniFFI is a proven binding generator for Rust-to-Swift, but it should be adopted only after the core boundary is stable; the existing narrow C ABI is simpler for the first migration.
- Tauri and Sparkle are both credible updater systems, but neither is a reason to rewrite the other platform. Use one release train and two platform-native update implementations.

## Why the current applications diverge so much

The macOS and Windows apps are not merely two frontends over the same backend. They differ at every layer.

| Layer | macOS today | Windows today | Consolidation implication |
|---|---|---|---|
| UI framework | SwiftUI hosted in AppKit | React inside WebView2 | Do not consolidate UI toolkits. Consolidate semantic view models and fixture expectations instead. |
| Window/tray model | Custom key-capable `NSPanel`, exact popover measurement, AppKit event/monitors, menu-bar strip | Tauri window/tray commands, Win32 blur/placement logic, modern/classic React layouts | Keep shell implementations separate; define equivalent behavior requirements such as hide/show, focus, keyboard escape, and no hidden recurring work. |
| UI state | Observable Swift stores and value types | React hooks/stores plus Tauri events | Shared state machines are possible only below rendering; direct state sharing would couple two incompatible reactive systems. |
| Provider implementation | Mostly native Swift `ProviderRuntime` modules | Mostly JavaScript plugins executed in QuickJS, plus Rust scanners | Best long-term split: Rust for deterministic/hot/local scanners, shared plugin engine for network-only long-tail providers. |
| Auth/secrets | macOS Keychain, app config files, provider-specific stores | Windows files/credential stores plus QuotaBar account persistence | Create a narrow `SecretStore`/`CredentialLookup` capability; never standardize raw file formats as identity proof. |
| Networking | Swift `URLSession` clients | Rust host-mediated plugin HTTP | Define canonical request/response and error taxonomy; implementation can remain native. |
| Local scanning | Swift scanners plus a small Rust primitive library | Rust scanners heavily optimized and memoized | Move deterministic scanners into one Rust core first; this is the highest-value consolidation. |
| Persistence/cache | macOS Application Support snapshot/history/cache stores | Windows app-data stores and SQLite/JSON files | Share schemas and migration logic; do not assume byte-identical storage locations or transactional behavior. |
| History sync | iCloud container, macOS-only | no equivalent | iCloud cannot become cross-platform sync. Treat cross-OS sync as a separate optional encrypted product feature, not as build compatibility. |
| CLI | Swift CLI linked to app module | `quotabar-cli.exe` Rust/Tauri sidecar | Move CLI semantics into the core and keep only executable packaging native. |
| Diagnostics | macOS diagnostics schema | Windows diagnostics schema | Unify report taxonomy and provider status/error codes; retain platform-specific sections. |
| Release/update | signed/notarized manual macOS DMG; no public auto-updater | signed Tauri updater feed and NSIS installer | One tag/release train, platform-native update lanes. Add Sparkle to macOS instead of porting macOS to Tauri. |

## Product principle: compatibility contract, not forced sameness

A cross-platform feature should declare four things:

1. **Canonical behavior:** what must be identical everywhere.
2. **Native expression:** how each platform presents it.
3. **Capability requirements:** which OS services are required.
4. **Degraded behavior:** what happens when a capability is unavailable.

Example: “usage alerts” must share threshold/pace/spike semantics, but macOS uses Apple notification permission and Windows uses Tauri/Windows notifications. Example: “hide while screen sharing” may be implementable on one OS before the other; it must degrade explicitly rather than pretend parity.

This avoids the two worst outcomes: a lowest-common-denominator product, or fake parity created by fragile platform emulation.

## Target architecture

```text
core/
  quotabar-domain/          canonical usage facts, metric model, errors, history rows
  quotabar-pricing/         catalog decoding, aliases, imputation, estimate provenance
  quotabar-scanners/        deterministic local scanners and database/log projections
  quotabar-settings/        schema, defaults, migration graph, capability metadata
  quotabar-provider-core/   provider manifests, probe state machine, refresh ordering
  quotabar-plugin-runtime/  optional shared QuickJS engine and capability ABI
  quotabar-contracts/       versioned wire/schema types, fixture harness
  quotabar-cli-core/        shared read/diagnose behavior

macos/
  SwiftUI/AppKit shell
  Swift credential/network/notification/iCloud/updater adapters
  C ABI now, generated UniFFI/Swift bindings later if justified

windows/
  Tauri/React shell
  Rust/Win32 credential/network/notification/updater adapters
  direct crate consumption; no FFI boundary for Rust-owned backend pieces
```

### Capability/adapter boundary

Borrow the Crux ports-and-adapters discipline. The core should not know whether it is running on macOS or Windows. It requests capabilities through typed operations:

- `Clock` — current time, monotonic scheduling, time-zone offset.
- `SecureStore` — read/write/delete app-owned secrets where supported.
- `CredentialDiscovery` — read provider-owned local credential sources with explicit authorization rules.
- `Http` — bounded network execution, proxy policy, TLS policy, cancellation.
- `FileSystem` — allowed roots, atomic reads/writes, metadata, directory watching.
- `Persistence` — versioned app-owned state/history.
- `Notifier` — permission, posting, grouping, click routing.
- `Updater` — check/download/install status, without core-owned signing policy.
- `OsIntegration` — login item, power state, screen/panel visibility, global shortcut.

Crux notes that practical apps usually need fewer than ten capabilities. QuotaBar should resist adding provider-specific capability methods; use generic operations with scoped arguments instead.

### Provider consolidation strategy

Do not rewrite every provider twice more. Use three provider classes:

1. **Rust-native deterministic providers/scanners** — Claude/Codex/pi/Grok/OpenCode/Amp/Kimi/Copilot local logs, SQLite projections, pricing, aggregation. These are correctness- and performance-critical and already benefit most from Rust.
2. **Shared plugin-pack providers** — network-centric providers with ordinary JSON APIs. Move the QuickJS runtime into the shared core and embed it in both shells, with identical host capabilities. This preserves the plugin ecosystem and avoids maintaining Swift plus JavaScript implementations for every long-tail provider.
3. **Platform-exception providers** — rare cases that truly require a platform-specific integration. These must be explicit, versioned exceptions, not accidental drift.

The QuickJS engine should keep the current isolation rule: runtime reuse may happen only within a worker, while every provider/account probe gets a fresh context. The host ABI must be versioned and deny ambient access to arbitrary files, environment variables, tokens, or network endpoints.

## Settings consolidation proposal

### Canonical schema with platform overlays

Create one machine-readable catalog, initially TOML or JSON Schema, containing every setting:

- stable key;
- semantic type and default;
- schema version introduced/changed;
- migration from every prior version;
- supported platforms;
- capability dependency;
- UX semantic group;
- privacy sensitivity;
- whether it is machine-local, account-specific, or sync-eligible;
- reset behavior.

Generate from it:

- Rust types and migration tests;
- TypeScript types for Windows;
- Swift types for macOS;
- user documentation tables;
- diagnostics redaction metadata.

Storage stays native. Meaning, defaults, migrations, and reset behavior become shared.

### Better settings information architecture

The current Windows groups are close, but the platforms diverge in both names and placement. Use semantic groups rather than copying either implementation literally:

1. **General** — launch/start behavior, refresh cadence, language/currency, updates.
2. **Appearance** — theme, density/layout, time format, tray/menu-bar presentation.
3. **Providers** — enablement, ordering, accounts, metric visibility, provider-specific credentials/actions.
4. **Alerts** — threshold, pace, spike/reset alerts, sounds, notification permission state.
5. **History & Sync** — retention, export/import, device history, iCloud on macOS, future cross-platform sync if approved.
6. **Privacy** — analytics, account blur, screen-share behavior, local API exposure.
7. **Advanced** — diagnostics, logs, support bundle, reset, developer options.

Windows can keep its compact tabs; macOS can keep its popover sections. The shared requirement is that a user can find the same semantic control under the same conceptual group, even if the native layout differs.

### Settings improvements worth making independently of architecture

- Add a generated **platform support matrix** to docs so platform-only settings are explicit.
- Add an **export/import diagnostics-safe settings bundle** excluding secrets, with schema version and platform.
- Make reset behavior declarative and previewable: exact list of what is and is not reset.
- Separate **machine-local preferences** from **account/provider configuration**; do not synchronize machine-local values accidentally.
- Add migration round-trip tests using real exported preference blobs from older versions.
- Treat update channel/check frequency as a first-class setting on both platforms, but never allow updater signing keys or feed ownership to be user-editable.

## Compatibility and release model

### One release train, two native update lanes

1. Use one version tag for both platforms.
2. Build macOS and Windows from the same commit in one release workflow.
3. Run shared Rust tests, golden fixture tests, Windows installer tests, and macOS build/tests before publishing.
4. Publish one GitHub release with platform artifacts, release notes, hashes, and a machine-readable `release-manifest.json`.
5. Generate Windows `latest.json` and, after approval, the macOS Sparkle appcast from the same manifest.
6. Keep signing keys separate: Tauri updater private key for Windows, Sparkle EdDSA private key for macOS, Apple Developer ID for macOS code signing/notarization.
7. Add channels (`stable`, optionally `beta`) through feed selection, not through forked version numbers.

Tauri’s updater documentation emphasizes that losing the update private key prevents existing installs from updating. Sparkle similarly requires an EdDSA-signed feed/archive plus HTTPS and correct Apple signing/notarization. Key custody therefore needs an explicit operational plan before macOS auto-update ships.

### Compatibility versioning

The shared release manifest should include:

- app version;
- core behavior contract version;
- settings schema version;
- plugin ABI version;
- local API version;
- minimum supported macOS/Windows versions;
- updater channel and artifact hashes.

A platform shell may reject or degrade unknown future contract versions instead of silently misinterpreting them.

## Golden correctness corpus

This is the center of the compatibility strategy.

Build versioned fixtures under a shared `fixtures/` tree:

- Claude/Codex/pi/Grok/OpenCode/Amp/Kimi/Copilot JSONL and SQLite inputs;
- overlapping files, copied files, rotations, truncation, torn writes, hardlink-equivalent cases;
- mixed timestamp units/time zones/dates;
- repeated legitimate rows and exact cross-file duplicates;
- unknown models, missing prices, partial responses, stale cache rows;
- provider API response recordings with secrets removed;
- fixed clock, locale, time zone, and pricing snapshot.

The test harness emits canonical JSON facts. Both shells must consume those facts without reinterpreting business logic. UI snapshot tests can remain platform-specific.

The corpus should be adversarial, not just happy-path: same file size with changed bytes and unchanged mtime, duplicate rows within one file versus across files, database rows written out of order, negative/zero/overflow token counts, malformed UTF-8, empty accounts, revoked credentials, and clock changes.

## Migration plan

### Phase 0 — contract inventory and non-goals

Deliverables:

- complete feature/setting/provider divergence matrix;
- written list of deliberate platform differences;
- initial canonical schemas and error taxonomy;
- fixture harness running existing behavior before code moves.

Exit criteria: no undocumented disagreement about what is shared versus native.

### Phase 1 — pricing and deterministic scan facts

Move pricing and local scan projection types first. They are low-UI-risk and high-drift-risk.

Exit criteria: macOS and Windows produce byte-identical canonical facts for the fixture corpus.

### Phase 2 — unified Rust scanner workspace

Merge `Rust/quotabar-core` and `windows/crates/quotabar-core` into one workspace while preserving the existing macOS C ABI and direct Windows consumption.

Order: pricing → Claude → Codex → pi/Grok → OpenCode/SQLite → Amp/Kimi/Copilot.

Exit criteria: scanner implementations are single-source; platform adapters only provide files, time, and cancellation.

### Phase 3 — capability boundary and provider packs

Define versioned host capabilities. Move network-only provider plugins into a shared plugin-pack format. Embed the same QuickJS runtime on macOS only after a security/performance prototype proves the boundary.

Exit criteria: one long-tail provider runs from the same plugin artifact on both platforms with no provider-specific host branching.

### Phase 4 — settings catalog

Implement generated accessors, migrations, docs, and reset semantics. Migrate low-risk settings first, then provider enablement/layout.

Exit criteria: old real-world settings blobs round-trip through the migration graph on both platforms.

### Phase 5 — release train and macOS updater decision

Unify release versioning and fixture gates first. Add Sparkle only after owner approval, key generation/custody, notarization validation, rollback testing, and a beta-channel trial.

Exit criteria: one release publishes both lanes without either feed pointing at upstream or mixing keys.

### Phase 6 — optional cross-platform sync design

Only if desired separately: design end-to-end encrypted sync for settings/history across macOS and Windows. Do not use iCloud for this. Treat credentials as never syncable by default.

## What not to do

- Do not rewrite macOS in Tauri or Windows in SwiftUI. That maximizes cost and destroys native behavior without solving semantic drift.
- Do not share UI components through abstraction wrappers; the reactive systems and OS interaction models are fundamentally different.
- Do not make FFI wide or chatty. Mozilla’s guidance warns that FFI overhead can erase performance gains; batch operations and keep the interface coarse.
- Do not let plugin JavaScript access platform services directly. Every effect should go through an explicit capability ABI.
- Do not promise automatic updates for macOS before signing, notarization, key custody, appcast generation, rollback, and beta validation are complete.
- Do not equate path presence with authorization or identity on either platform.

## Risk register

| Risk | Impact | Mitigation |
|---|---|---|
| Shared core boundary becomes too broad | slower development, more FFI defects | narrow versioned API, batch calls, capability ports |
| Plugin runtime on macOS introduces attack surface | credential/data exposure | sandboxed runtime, scoped host ABI, signed plugin bundles, security review |
| Golden fixtures miss provider-specific nuance | false confidence | adversarial corpus, live smoke tests, fixture ownership per provider |
| Settings migration drops user intent | user-visible regression | real legacy blobs, round-trip tests, staged migration, backup before write |
| Sparkle key/appcast mishandled | users cannot update or supply-chain risk | offline private key custody, beta channel, signed appcast generation, rollback rehearsal |
| Release train couples unrelated platform blockers | delayed releases | same version train with explicit platform hold/exception process |
| Team must know Rust, Swift, TypeScript, and plugin ABI | higher expertise requirement | keep boundaries small, generate types/docs, avoid wide FFI |

## Synthesis of public prior art

- **Mozilla application-services:** use shared Rust where behavior must agree across platforms, especially sync-like logic. Expect glue code and do not assume Rust is faster across FFI merely because it is Rust.
- **Crux:** keep a pure behavior core and thin shells; represent side effects as explicit capabilities/ports. QuotaBar should copy the boundary discipline, not necessarily the Elm UI architecture.
- **UniFFI:** useful once the Swift-facing API becomes typed and broad; not the first step because the existing narrow C ABI already works and Swift 6 interop still needs care.
- **Tauri updater:** correct choice for Windows; keep its signing key and feed immutable.
- **Sparkle:** correct macOS-native update path if/when approved; use HTTPS, Apple signing/notarization, and an EdDSA-signed archive/appcast.
- **Rust `keyring`-style secure-store abstractions:** validate the port/adapter model for secrets, but QuotaBar should retain provider-specific credential-discovery rules rather than assuming all secrets are app-owned keyring entries.

## Decision needed before implementation

1. Approve the shared-core/native-shell direction.
2. Decide whether shared plugin-pack execution on macOS is acceptable after a prototype.
3. Decide whether macOS auto-update is a product goal; if yes, approve Sparkle key/appcast work separately.
4. Decide whether cross-platform data sync is in scope at all; it is separate from build compatibility.

## Research sources

- Mozilla shared Rust components: https://firefox-source-docs.mozilla.org/rust-components/developing-rust-components/index.html
- Mozilla application-services sync strategy: https://mozilla.github.io/application-services/book/design/components-strategy.html
- Crux capabilities/shell architecture: https://redbadger.github.io/crux/latest_master/part-2/capabilities.html and https://redbadger.github.io/crux/latest_master/part-2/shell.html
- UniFFI Swift bindings: https://mozilla.github.io/uniffi-rs/latest/swift/overview.html
- Tauri updater: https://v2.tauri.app/plugin/updater/
- Sparkle security/publishing documentation: https://sparkle-project.org/documentation/ and https://sparkle-project.org/documentation/publishing/
- Cross-platform secure-store precedent: https://github.com/charlesportwoodii/tauri-plugin-keyring
- Native-edges/shared-core architecture discussion: https://tuist.dev/blog/2026/11/02/native-edges
