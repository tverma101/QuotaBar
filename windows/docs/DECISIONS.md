# Decisions

## 2026-12-31 — Windows shared providers, pricing, and accounting use the engine

All 11 shared providers refresh through `Rust/quotabar-engine` on Windows by default. Engine metadata
and icons are embedded in `quotabar-core`; shared provider plugin directories and duplicate Windows
scanners/pricing modules are deleted. Pricing is single-source in `Rust/quotabar-engine/src/pricing/`,
and usage-history accounting semantics are engine-owned behind the thin `usage_history.sqlite3`
persistence adapter. This keeps prices, estimate provenance, day boundaries, retention, and history
rows identical across platforms while preserving the Windows SQLite schema, commands, decimal-string
exports, and backup/restore behavior.

`QUOTABAR_ENGINE_PROVIDERS` remains a diagnostic allowlist and kill switch and logs the active
selection at startup; unlisted shared providers are unavailable because their legacy plugins are
deleted. Existing Windows history schemas and legacy pricing caches stay supported for at least two
stable releases after the last supported legacy schema; the parity guardrail prevents retired
modules/plugins from returning. `antigravity-cli` (retired alias) and `cursor-nightly` (separate Cursor
installation) remain documented plugin exceptions. Shared QuickJS host extraction (#348), Pi/Swift
oracle retirement (#349), and macOS plugin execution (#350) remain open owner decisions.

## 2026-11-04 — Identify the Antigravity CLI quota client with a versioned User-Agent

QuotaBar sends `antigravity/cli/1.5.0` to `retrieveUserQuotaSummary` for the Antigravity CLI provider. On a Windows account with `agy` 1.5.0, the previous unversioned `antigravity` identity returned only `3p-5h` and `3p-weekly`. The versioned identity returned `gemini-5h`, `gemini-weekly`, and the same third-party buckets. This changes quota presentation only; the existing Google credential and Cloud Code endpoint order remain in use.

The version string reflects the CLI version tested on 2026-11-04. Reconsider it when Google changes the accepted client identity, when `agy` advances, or when a supported host API can provide the installed CLI version without adding an unreliable filesystem or process scan. A partial summary must not be treated as proof that the absent buckets do not exist.
