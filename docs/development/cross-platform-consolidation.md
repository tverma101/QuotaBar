# QuotaBar macOS/Windows Consolidation Proposal

## Executive recommendation

Use a **shared Rust core with two native shells** so both platforms can consume the same provider,
customization, pricing, and accounting logic. The [Rust engine](rust-core.md) serves macOS through a C ABI.
Windows consumes the same engine directly for all 11 shared providers (Antigravity, Claude, Codex,
Copilot, Cursor, Devin, Grok, Hermes, OpenCode/`opencode-go`, OpenRouter, and Z.ai), for pricing and
for usage accounting. Engine provider metadata and icons are embedded in `quotabar-core`; the shared
provider plugin directories are retired. Windows keeps its native Tauri shell, encrypted account store,
QuickJS runtime for long-tail plugins, and platform-owned SQLite history persistence. Its React frontend
consumes the canonical `customization_catalog.json` and runs synchronous TypeScript mirrors verified
against the cross-platform golden fixtures in `fixtures/customization/cases/`.

- **macOS shell:** SwiftUI/AppKit, `NSStatusItem`/custom `NSPanel`, Keychain, Apple notifications, iCloud, Sparkle later.
- **Windows shell:** Tauri/React/WebView2, Win32 tray/window behavior, Windows credential mechanisms, Tauri updater.
- **Shared core:** deterministic usage meaning — pricing, scanners, parsing, aggregation, dedup/fingerprints, usage-history models, settings schema/migrations, diagnostics contracts, and golden fixtures.
- **Shell-owned capabilities:** network execution, secure credential access, file pickers/special directories, tray/menu bar rendering, notifications, updater installation, iCloud, analytics, and OS power/window lifecycle.

The right parity target is **semantic compatibility and single-source behavior**, not pixel or implementation identity: the same account, files, clock, pricing snapshot, and settings should produce the same usage facts on both platforms, while each platform keeps native interactions and visual behavior.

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
| Provider implementation | Swift `ProviderRuntime` adapters call `quotabar-engine` through the C ABI | Direct `quotabar-engine` calls through the Rust bridge for 11 shared providers; QuickJS only for long-tail plugins | Single implementation in the engine; embedded metadata replaces shared-provider plugin directories. |
| Auth/secrets | macOS Keychain, app config files, provider-specific stores | Windows files/credential stores plus QuotaBar account persistence | Create a narrow `SecretStore`/`CredentialLookup` capability; never standardize raw file formats as identity proof. |
| Networking | Rust provider clients with platform host callbacks | Rust host-mediated plugin HTTP | Align error and cancellation behavior before sharing network probes. |
| Local scanning | Rust incremental JSONL and SQLite paths, with isolated accounting workers for heavy folds | Same engine scanners through `engine_bridge.rs`; Windows history SQLite adapter stores the results | Shared provider fixtures verify identical canonical facts on both platforms. |
| Persistence/cache | macOS Application Support snapshot/history/cache stores | Windows app-data stores and SQLite/JSON files | Share schemas and migration logic; do not assume byte-identical storage locations or transactional behavior. |
| History sync | iCloud container, macOS-only | no equivalent | iCloud cannot become cross-platform sync. Treat cross-OS sync as a separate optional encrypted product feature, not as build compatibility. |
| CLI | Swift CLI linked to app module | `quotabar-cli.exe` Rust/Tauri sidecar | Move CLI semantics into the core and keep only executable packaging native. |
| Diagnostics | macOS diagnostics schema | Windows diagnostics schema | Unify report taxonomy and provider status/error codes; retain platform-specific sections. |
| Release/update | Manual macOS builds with no public auto-updater | Signed Tauri updater feed and NSIS installer | Coordinate release tags while retaining native update lanes. |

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

Do not rewrite every provider twice more, and do not treat the current Swift/macOS implementations as the source that Windows manually copies. The canonical implementation must live outside either shell:

1. **Rust-native deterministic providers/scanners** — Claude/Codex/pi/Grok/OpenCode/Amp/Kimi/Copilot local logs, SQLite projections, pricing, and aggregation. A scanner fix or edge-case fix lands once in Rust and is consumed directly by Windows and through the macOS ABI adapter.
2. **Shared plugin-pack providers** — network-centric providers with ordinary JSON APIs. Move the QuickJS runtime into the shared core and embed it in both shells, with identical host capabilities. A provider update ships as one versioned artifact consumed by both platforms.
3. **Platform-exception providers** — rare cases that truly require platform-specific integration. These must be explicit owner-approved exceptions with a migration/expiry plan, never a convenient place for new drift.

After Wave 0, new providers and provider behavior changes are **shared-core-first**. If a change cannot be expressed there, the implementation PR must document why and create the missing core capability instead of adding another shell-only copy. Existing Swift and Windows JavaScript implementations are compatibility adapters or migration sources until their canonical behavior is moved.

The QuickJS engine keeps the current isolation rule: runtime reuse may happen only within a worker, while every provider/account probe gets a fresh context. The host ABI must be versioned and deny ambient access to arbitrary files, environment variables, tokens, or network endpoints.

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

### Phase 2 — shared Rust scanners

Start with one Windows GUI/CLI adapter to the existing Hermes SQLite scanner in
`Rust/quotabar-engine`. The scanner accepts an explicit database path, day zone, and cancellation;
the adapter maps its normalized results to the Windows history format. Compare day boundaries,
missing or partial data, metric labels, stored history, and gateway attribution on the same synthetic
databases before changing the default. Only one path should run per production probe.

After the pilot, migrate Claude, Codex, pi, and Grok one at a time. Keep provider/account cache
paths isolated and verify unchanged scans, append, rotation, cancellation, and native Windows
resource use before removing a legacy path. Keep the macOS C ABI and use direct crate consumption
on Windows.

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

## End-to-end implementation contract

### Canonical domain model

The first shared contract is deliberately small. It exposes usage facts, not provider responses or UI rows:

- `ProviderIdentity`: provider family, account/installation identity, and source kind.
- `UsageWindow`: fixed start/end/reset, time-zone policy, and completeness.
- `UsageFact`: tokens, recorded or estimated cost, request count, model, source provenance.
- `ProviderStatus`: `ok`, `stale`, `partial`, `unauthorized`, `unavailable`, `unsupported`, or `error`.
- `CapabilityState`: `available`, `unavailable`, `permission-needed`, `unsupported`, or `unknown`.
- `ContractVersion`: core behavior, settings schema, plugin ABI, local API, and diagnostics versions.

Rules: every fact carries parser version, source kind, pricing revision, and recorded-versus-estimated provenance; uncertainty is explicit rather than converted to zero; platform adapters transport values but never change accounting semantics; schemas are additive within a major version.

### Core operations

Use coarse batch operations rather than chatty FFI:

```text
scan_usage(request) -> ScanBatch
price_usage(facts, pricing_revision) -> PricedBatch
aggregate_history(facts, window) -> HistoryProjection
migrate_settings(blob, target_version) -> MigrationResult
validate_plugin_pack(pack) -> ValidationReport
run_plugin_probe(request, capability_session) -> ProbeResult
diagnose_provider(request) -> ProviderDiagnostics
```

Internals may be zero-copy Rust, but each FFI crossing serializes one batch. Add streaming only if measurements prove batch serialization is a bottleneck.

### Scoped capability session

Provider execution receives least-privilege capabilities rather than ambient OS access:

```text
provider_instance_id
granted scopes: http hosts, file roots, credential references, persistence namespace
clock/time-zone access
cancellation token
redaction policy
diagnostic context
```

The shell implements operations and returns structured errors. Secrets stay behind references where practical and are redacted by contract in logs, support bundles, diagnostics, and fixtures.

### Settings catalog entry

```toml
[[setting]]
key = "appearance.theme"
type = "enum(system,light,dark)"
default = "system"
introduced = "1.0"
platforms = ["macos", "windows"]
group = "appearance"
machine_local = true
privacy = "non_sensitive"
reset = "default"
```

Generate typed Rust/Swift/TypeScript accessors, migrations, documentation, redaction metadata, and reset behavior from the same catalog.

## Concrete implementation waves

| Wave | Scope | Merge gate |
|---|---|---|
| 0 — Contract freeze | divergence matrix, schemas, fixture runner, compatibility policy | fixtures reproduce current behavior; boundary/non-goals approved |
| 1 — Pricing/facts | shared pricing crate and canonical JSON output | byte-identical canonical facts on fixture corpus |
| 2 — Scanner integration | Windows Hermes adapter, then one scanner at a time | scanner tests plus golden fixtures pass on both platforms |
| 3 — Capability adapters | shell implementations and scoped ABI | no direct OS calls in domain/scanner crates; cancellation/redaction tests pass |
| 4 — Provider pilot | one low-risk network provider through the shared path | same provider definition works on both shells |
| 5 — Settings migration | generated types/docs and migration graph | real legacy blobs round-trip without silent behavior changes |
| 6 — Release train | unified tag workflow and release manifest | dry-run release builds both lanes without publishing |
| 7 — macOS updater | Sparkle keys/appcast/beta/rollback validation | signed beta update and rollback rehearsal pass |
| 8 — Parity hardening | remaining providers/settings/diagnostics | support matrix accurate; exceptions explicitly approved |

Waves 0–2 are prerequisites. Waves 3–5 can overlap after contracts stabilize. Wave 7 must not block core consolidation.

## First pull requests after approval

1. Contract skeleton: schemas, fixture runner, divergence matrix; no production behavior change.
2. Hermes fixture oracle: synthetic databases and canonical-output comparison.
3. Windows direct-core Hermes adapter behind contract types.
4. Verify native Windows CPU, retained memory, and warm/cold parity for the pilot.
5. Adopt shared pricing and JSONL scanners incrementally, keeping the existing macOS ABI.
6. Settings catalog prototype for a small low-risk subset before storage migration.
7. Capability prototype using `Clock`, `Http`, `Persistence`, and `CredentialDiscovery` for one harmless probe.
8. Unsigned release-manifest generator in CI before touching updater feeds.

Every PR must preserve behavior independently and be revertible.

## Verification matrix

| Layer | Required adversarial coverage |
|---|---|
| Schema | invalid, missing, future, removed, and unknown enum fields; migration ordering |
| Scanner correctness | rotation, truncation, copied files, torn writes, malformed UTF-8, empty files, huge lines |
| Time | DST, UTC offsets, mixed seconds/milliseconds, midnight boundaries, clock rollback |
| Pricing | missing models, alias collisions, zero/negative/overflow counts, recorded-vs-estimated precedence |
| Capability security | denied host/path access, redaction, cancellation, timeout, malformed plugin output |
| Concurrency | simultaneous accounts/providers, overlapping scans, stale cancellation, cross-account leakage |
| Persistence | interrupted writes, corrupt caches, downgrade attempts, backup/restore |
| Platform integration | hidden-panel no-work rules, notification permissions, updater validation, CLI parity |
| Performance | metadata-only unchanged scans, append deltas, memory bounds, no hidden recurring UI work |

## Anti-fragility requirements

The shared implementation is not acceptable if it merely deduplicates happy-path code. Every shared scanner/provider contract must survive these failure classes before replacing a platform implementation:

- exact-accounting invariants: no row is counted twice across overlapping files, copied files, hardlink-equivalent sources, retries, or gateway projections; repeated legitimate rows inside one source remain counted;
- mutation invariants: same-size rewrites, unchanged mtimes, truncation, rotation, atomic replacement, torn writes, and out-of-order database rows are detected by fingerprints/revisions rather than guessed from path metadata alone;
- time invariants: fixed-clock tests cover DST, leap dates, negative skew, mixed seconds/milliseconds, reset boundaries, and locale-independent parsing;
- cancellation invariants: cancellation cannot publish partial facts as complete, leave poisoned cache entries, or leak one account's state into another;
- resource invariants: bounded memory, bounded probe concurrency, no recursive reparse storms, no hidden timer/UI work, and explicit degradation under battery/power pressure;
- schema invariants: future unknown fields are preserved or rejected explicitly; corrupt caches never become authoritative usage facts;
- adversarial input invariants: huge lines, malformed UTF-8, invalid numeric ranges, conflicting identities, missing prices, duplicate model aliases, and hostile filenames fail closed with visible diagnostics.

Use deterministic replay, property tests, and fuzzed/corrupt fixture variants in addition to fixed examples. A shared provider replaces a shell implementation only when its canonical output matches the legacy oracle on valid fixtures and its failure classification matches on invalid fixtures.

## Rollout and rollback

Freeze new shell-only provider behavior at the start of migration, then ship contract-versioned adapters before deleting old implementations. Compare old and new outputs in shadow mode during transition, while users still see the old output. Roll out provider-by-provider, starting with read-only local scanners. Keep migration compatibility for two stable releases after the last supported legacy schema. Back up settings before migration; rollback restores the backup and refuses unknown future schemas rather than destroying them. Use explicit logged per-provider kill switches during transition, never silent fallback. Updater rollout remains independent of core merges.

## Security and privacy requirements

No tokens in fixtures, logs, support bundles, or canonical facts. Capability sessions are scoped by host, file root, credential reference, and lifetime. Plugin packs are bundled first; externally distributed packs require signing or hash pinning after ABI stabilization. Updates never point at upstream feeds, and platform signing keys remain separate. Cross-platform user-data sync, if ever approved, is opt-in end-to-end encrypted and excludes credentials by design.

## Ownership model

- Core/domain owner: scanners, pricing, canonical facts.
- macOS shell owner: AppKit/SwiftUI, Keychain, iCloud, notifications, Sparkle.
- Windows shell owner: Tauri/React, Win32 integration, Windows credentials, Tauri updater.
- Provider-pack owner: manifests, API mappings, response fixtures.
- Release owner: tags, manifests, signing keys, channels, rollback drills.
- Documentation owner: generated settings/provider matrices and migration notes.

A cross-platform change is incomplete until the compatibility matrix and generated documentation are updated.

## Final acceptance criteria

1. One canonical fixture corpus proves identical usage facts on macOS and Windows.
2. Scanner and pricing behavior are single-source in Rust, and a provider change requires one implementation change rather than parallel macOS/Windows edits.
3. Accounts, settings migrations, diagnostics, and provider behavior carry compatibility versions.
4. Supported long-tail network providers use shared definitions/artifacts.
5. Native UI differences remain intentional and documented.
6. One release train produces both installers and machine-readable metadata.
7. Windows updates remain intact; macOS Sparkle is either validated or explicitly deferred.
8. No silent fallback hides consolidation failures.
9. Rollback and settings-restore drills pass.
10. Support matrices are generated or mechanically checked.

## Decision log for Wave 0 approval

| Decision | Recommendation | Needed |
|---|---|---|
| UI consolidation | reject; keep native shells | approve non-goal |
| Provider model | hybrid Rust scanner core + shared plugin packs | approve prototype |
| Swift binding path | narrow C ABI first, evaluate UniFFI after Wave 2 | approve sequencing |
| macOS updater | Sparkle later, not prerequisite | approve or defer |
| Cross-platform data sync | separate optional E2EE project | explicitly in/out of scope |
| Settings support window | two stable releases after final legacy schema | approve burden |
| Plugin distribution | bundled first; signed external packs after ABI stabilizes | approve security posture |

## Final consolidation status (2026-12-31)

Completed work (#339–#347, #351):

- **Shared provider routing:** all 11 shared providers refresh through `Rust/quotabar-engine` on Windows
  by default. `QUOTABAR_ENGINE_PROVIDERS` remains a diagnostic allowlist and kill switch and logs
  the active selection at startup; unlisted shared providers are unavailable because their legacy
  plugins are deleted. One probe uses the engine or a plugin, never both.
- **Embedded provider metadata:** engine manifests and icons live in
  `windows/crates/quotabar-core/resources/engine_providers/` and
  `plugin_engine/engine_providers.rs`. Shared provider plugin directories are deleted; a developer
  plugin directory with the same ID can still override metadata.
- **Retained plugin directories:** long-tail providers plus `antigravity-cli` (retired compatibility
  alias filtered by discovery) and `cursor-nightly` (separate Cursor installation; no longer generated
  by `copy-bundled.cjs`).
- **Pricing:** single-source in `Rust/quotabar-engine/src/pricing/`. The Windows `pricing_live`,
  `pricing_fallback`, `pricing_rates`, `model_pricing`, `codex_pricing`, and `pricing_tests` modules are
  deleted. Tauri startup configures the engine store and legacy cache migration; bundled snapshots
  remain shared.
- **Accounting:** pricing and usage-history semantics are engine-owned
  (`Rust/quotabar-engine/src/accounting/`, including `history.rs`). Windows keeps a thin SQLite
  persistence adapter at `usage_history.sqlite3` with its existing schema, retention, debounce,
  ingest, clear, and export commands. `RawUsageDailyRow` decimal strings and backup/restore behavior
  are preserved.
- **Retired Windows scanners:** `claude_usage_scanner`, `codex_usage_scanner`,
  `antigravity_db_usage_scanner`, `antigravity_history_checkpoint`, `antigravity_proto`,
  `hermes_gateway`, `pi_usage_scanner`, `grok_usage_scanner`, `zcode_usage`, `devin_history`, and
  `muse_usage` are deleted. Cursor export/logs/paths helpers remain only while `cursor-nightly` and
  the CLI cursor usage export still use them; removal follows the compatibility window or the
  `cursor-nightly` decision.
- **Parity guardrails and fixtures:** `script/check_cross_platform_parity.py` (with `--self-test`)
  rejects retired modules/plugins, duplicate Windows pricing math, metadata drift, and missing
  per-provider fixture coverage. `script/check_provider_fixtures.py` and
  `script/check_provider_fixtures.sh` validate and run shared provider fixtures on macOS, Windows,
  and Linux CI. New pricing/accounting fixtures live under `fixtures/accounting/` and prove
  byte-identical canonical history facts across platforms.
- **Saved credentials:** `Host::save_saved_credential` persists rotated Claude, Codex, Cursor, and
  Grok tokens atomically into `provider_accounts.json`. Unsupported extra accounts fail closed
  instead of borrowing machine history or login.
- **macOS updater (#189):** implemented in `Sources/QuotaBar/Updates/` with release/update scripts;
  `PUBLIC_KEY` stays empty until the owner creates the key and publishes the first build. No updater
  release has been produced yet.

Remaining owner decisions (open, not part of this completion):

- **#348:** shared QuickJS plugin-host extraction. Windows keeps its platform-owned host for long-tail
  plugins; shared providers no longer depend on it.
- **#349:** Pi/Swift-only retirements. The engine Pi scanner now covers Windows Claude/Codex folds,
  and legacy Swift oracles stay until the owner decides on removal.
- **#350:** macOS plugin execution. No shared plugin runtime is enabled on macOS without an explicit
  owner security/performance decision.

Compatibility and removal schedule:

- Existing Windows `usage_history.sqlite3` schemas, legacy pricing cache migration
  (`windows-*-v1.json` to shared cache), and backup/restore behavior stay supported for at least two
  stable releases after the last supported legacy schema. Unknown future schemas are refused rather
  than discarded.
- `QUOTABAR_ENGINE_PROVIDERS` remains documented as a diagnostic allowlist and kill switch during
  the compatibility window; remove it only after the window closes and the owner approves.
- Retired plugins/scanners/modules stay absent; the parity guardrail prevents reintroduction. Retained
  `antigravity-cli` and `cursor-nightly` directories are documented exceptions, reviewed with the
  owner before removal.

## Research sources

- Mozilla shared Rust components: https://firefox-source-docs.mozilla.org/rust-components/developing-rust-components/index.html
- Mozilla application-services sync strategy: https://mozilla.github.io/application-services/book/design/components-strategy.html
- Crux capabilities/shell architecture: https://redbadger.github.io/crux/latest_master/part-2/capabilities.html and https://redbadger.github.io/crux/latest_master/part-2/shell.html
- UniFFI Swift bindings: https://mozilla.github.io/uniffi-rs/latest/swift/overview.html
- Tauri updater: https://v2.tauri.app/plugin/updater/
- Sparkle security/publishing documentation: https://sparkle-project.org/documentation/ and https://sparkle-project.org/documentation/publishing/
- Cross-platform secure-store precedent: https://github.com/charlesportwoodii/tauri-plugin-keyring
- Native-edges/shared-core architecture discussion: https://tuist.dev/blog/2026/11/02/native-edges
