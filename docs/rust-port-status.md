# Rust backend port — integration status

Working notes for adopting `t3/complete-rust-port` onto `main` (the macOS menu-bar app).
Not a permanent doc; delete when the port lands.

## Proven

- `Rust/quotabar-engine` (54k LOC, 12 provider runtimes) builds on the current `main` tree and
  passes **394/394** `cargo test --release` tests.
- `Rust/quotabar-core` (the `qb_engine_*` C ABI over the engine) links into the Swift app.
- The port branch builds standalone (`swift build --target QuotaBar` clean in a scratch export).

## Merge shape

The port branched from a content-equivalent base `99aeba16` (its own history root diverged from
`origin/main`'s, so a plain `git merge` refuses). The integration branch uses an explicit 3-way
merge: `git merge-recursive 99aeba16 -- <main> t3/complete-rust-port`.

Remaining conflicts: 64 files / 115 hunks, partitioned by area (see below).

## The real decision: main's post-base provider work

`main` added provider features *after* the port's base that the engine does not have. These are
**feature ports into Rust**, not merge resolutions. Confirmed missing from the engine:

| Main addition | File | Engine status |
|---|---|---|
| Configurable spend periods | `Models/SpendPeriodSettings.swift`, `Views/SpendPeriodSettingsSection.swift` | missing |
| Antigravity extra conversation roots | `Providers/Antigravity/AntigravityConversationRoots.swift` | engine only reads `~/.gemini/antigravity/conversations` |
| Antigravity private-access gating | `Providers/Antigravity/AntigravityQuotaAccess.swift` + `Support/GoogleTermsPolicy.swift` | **not gated in the engine at all** |
| Devin native pricing | `Providers/Devin/DevinNativePricing.swift` | missing (engine has transcripts/sessions only) |
| Devin dated SWE estimates | `Providers/Devin/DevinSessionUsageReader.swift` | partial — transcripts exist, native pricing does not |
| Grok plan-label hourly cache | `Providers/Grok/GrokAuthStore.swift` | missing |
| Grok per-entry pricing cache | `Providers/Grok/GrokLogUsageScanner.swift` | missing |
| Z.ai / OpenRouter auth-store fixes | `Providers/ZAI/ZAIAuthStore.swift`, `Providers/OpenRouter/OpenRouterAuthStore.swift` | deleted by port; engine has its own copies |

Two guardrails constrain how these land:

1. **Google's terms** (`AGENTS.md`): a public build must never read Antigravity's Google sign-in,
   refresh Google tokens, or call Cloud Code. That access belongs only behind
   `QUOTABAR_GOOGLE_PRIVATE_ACCESS`. The port branch dropped `GoogleTermsPolicy.swift` entirely
   and its engine has no gate — this must be restored before any public build ships.
2. **The private build comes first.** The owner's private build is what has to work; the public
   gate then has to be *proven* to fence off what it must.

## Conflict partitions

- **Rust crates** — `Cargo.toml` (merged: main's memchr/serde + engine dep), `Cargo.lock`
  (regenerated with `cargo update`). Done.
- **Swift providers** (36 files) — main's post-base logic vs the thin Rust wrappers.
- **Tests** (12 files) — main's new tests for providers now implemented in Rust; most need to be
  retargeted at the engine or dropped with the Swift implementation they covered.
- **Docs** (10 files) — the port rewrote them for the Rust architecture; main's newer facts must
  be re-applied on top.
- **Scripts/config** (2 files) — `script/build_and_run.sh`, `CHANGELOG.md`, `CONTRIBUTING.md`.

## Deleted-by-port Swift files (UD)

The port deletes these because their logic moved into the engine:

```
Sources/QuotaBar/Providers/Grok/GrokLogUsageScanner.swift
Sources/QuotaBar/Providers/Hermes/HermesUsageMapper.swift
Sources/QuotaBar/Providers/Hermes/HermesUsageScanner.swift
Sources/QuotaBar/Providers/OpenRouter/OpenRouterAuthStore.swift
Sources/QuotaBar/Providers/ZAI/ZAIAuthStore.swift
Sources/QuotaBar/Providers/ZAI/ZCodeUsageScanner.swift
Sources/QuotaBar/Services/ScanWorkerClient.swift
Sources/QuotaBar/Services/ScanWorkerCommand.swift
```

The scan-worker pair is intentional: `refreshBatch` inside the engine replaces the out-of-process
scan worker, so `EngineFoldBatchClient` takes over. `main` gained tests for the worker
(`ScanWorkerClientTests`, `ScanWorkerCommandOptionsTests`) that no longer have a subject.

## Where things run

- `Sources/QuotaBar/Engine/RustEngine.swift` — Swift client for the JSON-over-FFI engine.
- `Sources/QuotaBar/Engine/RustEngineHost.swift` — Keychain/env/log host callbacks.
- `Sources/CQuotabarCore/include/quotabar_core.h` — the C ABI (parsers + `qb_engine_*`).
- `Sources/QuotaBar/Providers/<X>/Rust<X>Provider.swift` — thin Swift wrappers holding provider
  identity, widget descriptors, and the engine config.
