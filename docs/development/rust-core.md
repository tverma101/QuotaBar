# Rust core

QuotaBar is a SwiftUI menu-bar app with a Rust backend. The Swift layer owns the AppKit bridge,
SwiftUI views, and the observable stores that drive them. Every provider refresh — authentication,
HTTP clients, local scanners, accounting, pricing, and mapping — runs in Rust and reaches the app
over a C ABI. A few platform workflows remain in Swift (launch-time account discovery, the
Keychain/environment host shim, and telemetry); they are listed below.

## The two crates

- `Rust/quotabar-core/` — the macOS static library (`staticlib` + `rlib`). It exposes the C ABI in
  `Sources/CQuotabarCore/include/quotabar_core.h` and depends on `quotabar-engine`. It also keeps the
  line parsers and compact pricing-catalog codec that Swift still calls directly.
- `Rust/quotabar-engine/` — the cross-platform backend (`rlib`). It is linked into the macOS archive
  through `quotabar-core`. It contains provider runtimes, the in-process SQLite reader, the
  incremental JSONL scanner, pricing, the accounting fold, and the shared `customization` core
  (canonical catalog, non-destructive layout/order reconciliation, identity migration, checksummed
  backup envelopes, and portable layout profiles). Windows uses the engine directly for OpenCode-billed
  Hermes history, for the shared pricing store, resolver, feed merge, and caches and, in its Rust
  backend, for settings schema validation (`settings_persistence.rs`)
  plus thin Tauri commands (`windows/src-tauri/src/customization.rs`); its React frontend reads the
  same canonical `customization_catalog.json` / `portable_layout.json` files and runs synchronous
  TypeScript mirrors pinned against the shared golden fixtures (`fixtures/customization/cases/`). Its
  QuickJS provider runtime and account storage stay platform-owned.
  See [the consolidation proposal](cross-platform-consolidation.md).

`Sources/CQuotabarCore/` is a clang target whose header declares the ABI; the `.c` shim is a link
probe. `Sources/QuotaBar/Engine/RustEngine.swift` is the Swift client, and
`Sources/QuotaBar/Engine/RustEngineHost.swift` supplies platform services the engine cannot own:
Keychain reads/writes, environment values, and log forwarding.

## The boundary

Requests and replies are JSON:

```json
{"method":"refresh","params":{"providerId":"cursor","scope":"full","requestId":42}}
{"ok":{"providerID":"cursor","displayName":"Cursor","lines":[...],"refreshedAt":...}}
```

Asynchronous calls run on an engine-owned thread (`qb_engine_call_async`), so a slow network or disk
read never blocks Swift concurrency. Cancelling the Swift task cancels the engine request by ID; a cancelled Rust HTTP request drops its in-flight reqwest future before the request timeout, starts no retry, and closes an incomplete HTTP/1.1 connection (an HTTP/2 request stream is aborted without necessarily closing the multiplexed connection). A few synchronous calls remain — credential status and in-process SQLite — and return immediately or
run on a scanner's background actor; none performs network I/O. The reply's snapshot JSON is
byte-compatible with the Swift `ProviderSnapshot` / `MetricLine` `Codable` shape, so the UI decodes
it with the same models it already renders.

The host callbacks let the engine read Keychain items through the app's signed identity (keeping
"Always Allow" grants and the manual-refresh interaction budget intact) and ask for environment
values captured from the login shell. The host sends its home and app-data directories before
the built-in providers are created, so their scanners use the configured locations. A provider never shells out to `security`, `sqlite3`, or `zstd`.

### Refreshing a Windows provider in the engine

See the [provider path matrix](shared-provider-paths.md) for native roots, overrides, search order,
and the remaining Windows discovery work. The [shared account contract](shared-account-contract.md)
records credential precedence, history ownership and the remaining account lifecycle work.
The [Hermes](../../fixtures/providers/hermes/README.md),
[OpenRouter](../../fixtures/providers/openrouter/README.md) and
[Copilot](../../fixtures/providers/copilot/README.md) fixtures compare the engine and retained
Windows plugin on saved data. The [HTTP transport contract](http-transport.md) describes
host-selected routing and proxy policy.

`windows/crates/quotabar-core/src/engine_host.rs` gives the engine the app's log, environment values
and saved credentials. `engine_bridge.rs` runs a refresh and converts the snapshot to plugin output,
so the app, CLI and local API read it in the same shape. `plugin.json` and the icon still describe the
provider, and one refresh uses the engine or the plugin, never both. If a selected provider has no
installed descriptor, the host loads its compiled canonical manifest and writes its icon under
`engine-providers/<id>/` in app data for notifications. Existing disk and development descriptors
win. Metadata is prepared for Hermes, OpenRouter, Copilot and Z.ai; `serves()` decides which
providers refresh in the engine. The CLI runs its existing embedded-plugin installation fallback first; `read` lists
selected engine IDs without touching their assets until a refresh needs them. A failed metadata
write is logged and cannot replace a valid installed provider or block an unrelated cached read.

Hermes refreshes in the shared engine by default on Windows. OpenRouter, Copilot and Z.ai support
explicit engine opt-in, and every other provider stays on its plugin. `HERMES_HOME` still selects
Hermes' data folder; without an override, Windows checks `%LOCALAPPDATA%\hermes\state.db` before
`~/.hermes/state.db`, and macOS keeps `~/.hermes/state.db`. `QUOTABAR_ENGINE_PROVIDERS` is a
comma-separated provider list limited to `PROVIDERS` in `engine_bridge.rs`. When unset, only the
default Hermes selection uses the engine. When set, the list replaces that default: set
`QUOTABAR_ENGINE_PROVIDERS=openrouter` to run only OpenRouter in the engine,
`QUOTABAR_ENGINE_PROVIDERS=copilot` to run only Copilot,
`QUOTABAR_ENGINE_PROVIDERS=zai` to run only Z.ai, or
`QUOTABAR_ENGINE_PROVIDERS=hermes,openrouter,copilot,zai` to run all four. An empty value returns
every provider to its plugin. Startup logs each provider that uses the engine, warns when an explicit list
removes a default provider, and warns about unsupported IDs.

OpenRouter uses each card's saved key; only an unconfigured base card may discover config or
environment credentials. It does not rotate keys or contribute machine history. Its opt-in preserves
specific network/HTTP errors, reports unreadable configuration, and accepts numeric tier flags as
described in its fixture corpus. Hermes keeps its existing error messages and history qualifications
from the shared fixture corpus. Copilot uses each card's saved token; only an unconfigured base
card may discover Windows editor/GitHub credentials including the retained plugin caches and state
file. It retries rejected discovery candidates, keeps org billing state per credential, writes no
local history and does not rotate tokens. Its opt-in keeps the engine's saved-token diagnostics,
HTTP categories, org pagination and count display as described in its fixture corpus. Z.ai uses
each card's saved key; only an unconfigured base card may discover local config or environment
keys. The base card keeps local ZCode history and entitlements, and extras never scan, cache or
display machine history. Its subscription cache is keyed by the selected API key, and it writes or
rotates no keys. Its opt-in keeps the engine's quota errors and plan handling described in its
fixture corpus, including decimal numeric input and an explicit error for no Coding Plan. Live
provider TLS and remote proxy behavior remain unverified. OpenRouter's, Copilot's and Z.ai's
bundled plugins and defaults remain in place pending their separate default cutovers; Hermes'
retained plugin remains for rollback.

For rollback, set `QUOTABAR_ENGINE_PROVIDERS` to a list without the provider to return it to its
retained plugin (for Hermes, `openrouter`, `copilot`, `zai` or an empty value; for OpenRouter,
Copilot and Z.ai, leave it out or unset it), then fully quit and restart the app or CLI. The
retained plugin resumes using the same saved accounts and history; no credential or data migration
is needed.

The desktop app collects Hermes daily history in its bounded deferred queue. It saves accepted successful results
only when Save History is enabled and the account's probe generation is still current, preserving
cost coverage, active-session partial days, and token saturation. The engine probe itself never
writes the history database. CLI batch probes save daily rows only after their timeout receiver
accepts the result; the TUI admits a separate background save after its timeout check, keeping SQLite
off the dashboard input loop. Failed probes and results rejected before acceptance cannot save daily
rows. App probes and CLI `read` refreshes also recheck the saved account under its cross-process store lock before
publishing quota or history. Removed, cleared, replaced or unreadable accounts are rejected;
renames and the probe's own guarded token rotation remain valid. Verified Claude/Codex history
identities are published at acceptance, so discarded results cannot claim history ownership.
These writes follow the desktop Save History preference, separate
from the TUI's optional JSONL snapshots. Both paths count Hermes reasoning
once, within output tokens. The checked input
and output for each such provider is in `fixtures/providers/<id>/`.
Hermes and Devin database caches include file identity and metadata-change time alongside size
and modification time for the database, WAL and rollback journal. A same-size replacement or
rewrite with a restored modification time invalidates cached results. These checks read only
metadata; unavailable revision metadata disables cache reuse and leaves errors to the ordinary
reader. Metadata must also have settled for two seconds before its captured stamp can be reused;
same-tick writes stay uncached, and a later eligible stamp requires a fresh read. Windows uses
attribute-only handles shared with readers, writers and deletion.

The engine discards results when a refresh is cancelled, even if a provider finishes its final
operation before observing cancellation. Hermes SQLite queries observe the caller's cancellation
and deadline while running, and cancelled scans do not populate its result cache.

Windows Codex rollout accounting also reuses the engine's `providers::codex::service_tier` module
for tier updates and model-specific multipliers. Both scanners distinguish a missing update from
an invalid one, retain measured tokens when a tier is unknown, and apply recorded Flex/Batch and
Ultrafast pricing consistently.

## What runs in Rust

Engine-backed providers — credentials, API calls, mapping, and their local history:

- Antigravity, Claude, Codex, Copilot, Cursor, Devin, Grok, Hermes, OpenCode, OpenRouter,
  and Z.ai. `ProviderCatalog` constructs these thin Swift wrappers; their former Swift
  implementations remain only as test oracles.
- Codex folds native rollout logs, FCC's SQLite proxy ledger, CodexRouter's JSONL ledger, and pi
  usage in the engine, including account fingerprints, pool aliases, status filtering, cross-source
  model identity, and the per-day merge. The account-scoped merge prefers Router metering and keeps
  native logs/proxy rows as gap fillers; the default card keeps logs → FCC → Router ordering.
- Codex reset-credit reads and claims (credential candidate selection and Keychain fallback, the
  credit-list GET, the idempotent consume POST, expiry matching, replay, and outcome parsing) run in
  `providers/codex/reset_claim.rs` behind cancellable `codexResetCredits` / `codexResetClaim`
  methods. Swift keeps only the popover's orchestration and the state it renders.
- OpenCode's gateway history folds from the engine's OpenCode, Codex Router, Claude, and Muse scan
  sources through the batch path; the Swift scanner survives as a test oracle.
- Muse and pi local scanners are engine modules: pi folds into the Claude and Codex histories, and
  Muse folds into OpenCode's gateway history. Neither has a standalone provider wrapper.
- The Windows Z.ai plugin's ZCode local history and entitlement scan is a thin adapter over the
  engine `providers/zai/zcode` scanner. It preserves the plugin JSON shape (`daily`, `plan`,
  `damagedRows`, `entitlement`) while using the shared SQLite queries, LevelDB parsing, pricing,
  source signatures and persistent scan cache.
- The cancellable `generationSpeedScan` method folds local TPS samples by provider, model, and period.
  Swift supplies the local-calendar boundaries. Sources are read on parallel threads, and
  Antigravity's conversation databases are read on up to six worker threads, so a cold scan waits
  for the slowest store rather than the sum. Claude, Codex, and Pi stream up to 1,024 recent
  transcripts line by line (at most the last 512 MiB of each), then read only what was appended. Per-response
  `points` stay empty unless the request sets `includePoints`; they are most of the reply size.
  The engine caches parsed timing samples in memory using file identity, size, modification time,
  and change time. Claude, Codex, and Pi each keep up to 1,024 cached files, so scanning one source
  never evicts another's. A shared limit of about 262,000 cached responses bounds memory.
  An unchanged file with no usable timing can hit the
  same cache. A replacement or edit triggers a fresh check, including for unknown formats. Partial
  reads stay out of the cache. Parsed timing from Claude, Codex, Pi, Antigravity, and OpenCode is
  also saved in the scan cache (`generation_speed_store.rs`), one entry per file, so a restart reuses
  every unchanged file and OpenCode's database is queried only after it changes. Raise `RULES` there
  whenever a source's parsing changes, or old entries keep the old results. Antigravity reads planner steps; Freebuff reads auto-run manager
  receipts; OpenCode reads `session_message` first-token and stream-end times; ZCode queries
  recorded timings. Each goes through read-only SQLite, so reads include changes still in the WAL.

- Token Speed borrows transcript payloads until their timing fields are needed and skips unrelated
  response content. Antigravity reuses complete scan results while the database, WAL, and journal
  revisions match. A non-empty WAL or journal counts as a change; Antigravity empties every WAL on
  launch, so an empty one does not. A changed database or an earlier window cutoff triggers another
  read. Its timing and model records are read in one SQLite transaction. Custom provider receipts
  share a local SQLite store across app and CLI. Receipts are unique within a provider
  subscription, and indexed by completion time for the Token Speed scan.
- The macOS app asks for Token Speed points in a packed form (`packedPoints`): one base64 string per
  source instead of a JSON array per reply. Each 28-byte little-endian point carries finish (i64),
  duration (u32), output tokens (i64), model index (u32), and writing time (u32), in that order.
  Swift also accepts legacy arrays; Windows keeps the arrays. Every Token Speed cache,
  including the Muse and Grok Build scanners, is dropped by `unloadTimingCaches` once the screen has been idle for ten
  minutes, and by `unloadCaches` when macOS reports memory pressure. The rows stay in the scan store.

Shared engine infrastructure:

- In-process SQLite with bounded queries and a read-only path for closed WAL databases that
  leaves the source directory untouched.
- In-process zstd decoding for compressed Codex archives.
- Model pricing catalogs, resolution, and spend imputation.
- Accounting folds, spend tiles, day buckets, and presentation rows.
- Shared customization core (`customization/`): canonical provider/metric defaults and retired-metric
  catalog (`customization_catalog.json`), non-destructive order/subset merging, family-to-account
  identity migration, checksummed backup envelopes (`quotabar.customization.envelope`), and portable
  profile parsing/export. On macOS, `CustomizationEngine.swift` calls the Rust engine synchronously
  through `customization*` JSON-RPC methods. On Windows, the Rust backend links the crate for
  `settings.json` validation (`settings_persistence.rs`) and exposes matching Tauri commands
  (`windows/src-tauri/src/customization.rs`), while the React frontend consumes `customization_catalog.json`
  and runs synchronous TypeScript mirrors pinned by the cross-platform golden fixtures under
  `fixtures/customization/cases/`.
- Production local/accounting folds run inside a short-lived scan-worker child. The child uses the
  same Rust-backed provider runtimes and shared disk caches, while process exit reclaims transient
  parse memory that a long-lived allocator cannot reliably return. The engine's `refreshBatch` remains
  the lower-level batched-fold API and test path; if a worker member is missing or the worker cannot
  run, the store falls back to that provider's ordinary Rust-backed runtime refresh.
- CPU limits for scans (`cpu_budget.rs`). `CancelToken::is_cancelled` and SQLite's progress hook charge
  the calling thread's CPU time to one shared allowance and wait when it is spent. Inside a scan
  worker the app enforces the limit instead (`ScanCPUGovernor`), and the engine does not wait again.
- Scan progress (`scan/progress.rs`). Parsed files reach the on-disk cache during a scan, not only at
  the end, so a cancelled scan continues on the next pass.
- Scan cache bounds (`scan/store.rs`). The shared SQLite cache checkpoints every 4,000 WAL pages
  and sets `journal_size_limit` to 4 MiB so the WAL cannot grow with connection uptime. Once a day
  (checked on open and before store operations, so a long-lived connection is covered) it truncates
  the WAL, removes partitions and results unused for 35 days, and vacuums when enough pages are free.
  Any use of a partition or result refreshes its stamp in the small `scan_usage` table at most once a
  day; the cached rows themselves are not rewritten. Warm loads stream rows through `for_each_file`. Unit tests use a
  per-process temporary store so fixture rows never enter the app cache. See the
  [memory and SSD audit](memory-ssd-audit.md).

Swift owns the UI, account discovery and identity selection, the Keychain/environment host
callbacks, and iCloud history reconciliation. Freebuff keeps its receipt and model-identity
handling in Swift and uses the shared read-only Rust SQLite engine and verified accounting cache
for Desktop scans. Its service boundary is enforced by the installed transport. Total Spend
selects the local calendar window in Swift and aggregates its numeric daily rows in Rust.

## The parser fallback contract

The Claude and Codex line parsers are also exposed as direct C functions for the retained Swift
reference scanners. Their bridge may return nil, and the oracle then runs its Swift reference path,
**never a different answer**:

- a timestamp that is a string but is not one of the canonical UTC shapes this module accepts,
- a line with more than 64 entries (parent + advisor iterations, Claude only),
- any internal failure (a panic is caught at the FFI boundary and reported as "fall back").

For Codex the scope is **one whole file, not one line**: the engine is stateful across the file's
lines, so a line it cannot emulate makes the entire file re-parse with the Swift engine. Lines the
parser skips as damaged are counted exactly like the Swift parser's `damagedLineCount`.

The Claude parser runs a **borrowed typed fast path** before that fallback: a `TypedLine<'a>`
deserializes only the fields the parser reads (strings as zero-copy `&'a str`, ambiguous tokens as
a `RawField` tri-state distinguishing absent from present-null from present-value, `usage` as a
`Map<String, Value>` small enough to keep exact). Lines with JSON escapes in any watched string, or
in shapes the typed model cannot express, drop into the `Value` implementation with byte-for-byte
the pre-typed result. `is_sidechain`/`version`/`requestId`-style literal `null` is treated as an
error there exactly as the reference does — `Option<Box<RawValue>>` alone would swallow it.

Everything else — invalid JSON, non-object JSON, malformed tokens, advisor iterations, SemVer
rules, leap-second calendar math — is implemented identically in both paths and pinned by the parity
suites in `Tests/QuotaBarTests/ClaudeUsageLineRustParserTests.swift` and
`Tests/QuotaBarTests/CodexRolloutRustParserTests.swift`.

## Building

The macOS core and engine share `Rust/Cargo.lock` and the release profile in `Rust/Cargo.toml`.
The Windows workspace has its own lockfile for its installer and CLI.

`script/build_rust_core.sh` builds `quotabar-core` (and therefore `quotabar-engine`) with `--locked`
and places the public archive in `Rust/quotabar-core/target/release/`. The app build script, test script, and CI
call the Rust build automatically. Create the archive first when running SwiftPM directly.
Local builds use the faster code generation settings from regular CI. With `--test`, the core tests
reuse the build's target directory and optimization settings. Shipping builds use `RELEASE=1`.

`QUOTABAR_RUST_UNIVERSAL=1` builds arm64 + x86_64 and lipo-combines them. `QUOTABAR_RUST_TARGET`
builds a specific triple for cross-compilation checks.

Private Google access is unavailable in this repository; legacy build flags and the
Cargo feature are rejected rather than producing private artifacts. Antigravity refresh reads
local conversation history and may read official `agy usage --json` output, once for the main
account and once per account folder in `~/.quotabar/antigravity-accounts.json`. Setup detection checks local history and
the installed CLI without launching it. See [Antigravity](../providers/antigravity.md).

The macOS target uses the system TLS stack (Security.framework) and links Security,
SystemConfiguration, CoreFoundation, and iconv, as declared in `Package.swift`.

## Testing

```sh
bash script/build_rust_core.sh --test
cargo test --locked --manifest-path Rust/Cargo.toml -p quotabar-engine --lib
swift test --filter RustEngineBridgeTests
```

Windows CI also runs the shared engine's library tests through the Windows workspace. Building the
engine as a dependency alone does not compile its test fixtures; this separate step catches native
path and test portability regressions. Shell-execution fixtures run only on Unix, while parsing and
cache-policy tests run on both platforms.
Windows history discovery reports an existing invalid or unreadable OpenCode root as an error; only
missing roots are treated as an empty history. Cache fixtures use discovered path spellings and
close Windows SQLite handles before removing cache directories.

The Rust suites cover provider behavior and the engine's parsers/scanners. The Swift bridge suite
pins the JSON contract and the C ABI round trip. Where a Swift reference implementation is kept as
an oracle (for example `ClaudeSwiftReferenceProvider`, `CodexSwiftReferenceProvider`, or the retained
Antigravity and OpenCode scanner tests), public provider wiring is tested separately through
`ProviderCatalog`. Freebuff uses the native SQLite reader and its existing Swift receipt fold.

## Measuring

```sh
script/measure_backend_efficiency.sh
```

prints the refresh hot path, end to end:

- `BENCH batch_all_providers` — all providers through `refreshBatch`, cold and warm, with total
  allocations and allocated bytes from a counting allocator. The `localAccounting` line measures the
  same fold work the scan worker performs one provider at a time in production.
- `BENCH opencode_scan` — a synthetic 100k-row OpenCode SQLite database, cold (cache cleared) and
  warm, so the parsed-row cache's effect is visible.
- `BENCH c_abi_large_reply` — an 8 MiB SQLite reply through the C ABI, plus the extra copy the old
  boundary paid.
- `SWIFT_BENCH fold_refresh` — the same fold batch through the Swift bridge on the signed-in
  profile's own local history: wall time per refresh, snapshot decode and request encode time,
  main-actor ticks during the call (the engine runs off the main thread), and per-provider wall
  times.

`QUOTABAR_BENCH_ROWS` and `QUOTABAR_BENCH_ITERATIONS` tune the synthetic scan. The Swift line reads
local history only; it does not contact provider APIs or the Keychain.

```sh
QUOTABAR_CLAUDE_PARSE_BENCH=1 swift test --filter testClaudeParseBenchmarkRustVsSwift
QUOTABAR_CODEX_PARSE_BENCH=1 swift test --filter testCodexParseBenchmarkRustVsSwift
```

print `CLAUDE_PARSE_BENCH` / `CODEX_PARSE_BENCH` with Rust vs Swift CPU/wall for the synthetic
corpora in those tests.

### Refresh cost

Engine-backed refreshes run on Rust worker threads. The bridge encodes one request and decodes
the resulting snapshot. Providers share one Rust pricing catalogue. Revision-keyed scanners reuse
unchanged input: OpenCode caches parsed rows by source
signature, and Antigravity caches decoded conversation folds for the whole database set (its byte
budget, not a small database-count cap, bounds memory). Antigravity reuses file metadata for
deduplication and lookup, and derives dates from cached timestamps using the current local
calendar. Devin transcript rows are shared immutable
vectors and are aggregated file by file, so warm folds do not deep-copy the local corpus. Devin's
first full session-database fold is
split into row-id chunks so no statement hits SQLite's per-query interrupt; the one-time build gets
a longer connection budget, persists its winner map, and every later pass verifies the record. Cache
entries are dropped on memory-pressure `unloadCaches` and on account changes where the scanner
exposes that hook.

## Extending it

A provider moves when its auth store, HTTP client, mapper, and local scanners can be expressed in
the engine and covered by tests. Keep the JSON ABI additive: new methods do not change the C layout.
Engine failures are returned as typed error snapshots. Provider catalog tests cover the production
runtime in each build. Keep hosted access explicit when adding provider capabilities. Freebuff's
macOS runtime reads saved measurements.
