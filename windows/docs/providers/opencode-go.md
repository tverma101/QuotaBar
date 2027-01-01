# OpenCode Go

On Windows, the `opencode-go` card refreshes through the shared Rust engine's `opencode` provider
(`Rust/quotabar-engine/src/providers/opencode/`) by default; the legacy plugin and duplicate local
scanner are deleted. The gateway fold (Claude, Codex, Hermes, Muse) runs in the engine.

> Go plan meters come from OpenCode's official usage API when a local Go API key exists. Without a key, QuotaBar falls back to observed local SQLite spend.

## Overview

- **Provider ID:** `opencode-go`
- **Auth:** The selected OpenCode profile’s `credential` table or its legacy `auth.json` (`opencode-go` entry `key`) or a Settings provider-account API key
- **Account meters:** `GET https://opencode.ai/zen/go/v1/usage` (`Authorization: Bearer <key>`)
- **Duplicate keys:** If local sign-in and one or more configured accounts use the same key, they share one meter request per refresh. Account labels stay intact, and local history is still counted only on the base card.
- **Local fallback:** Assistant usage from every `opencode*.db` in `OPENCODE_DATA_DIR`, `XDG_DATA_HOME/opencode` or `~/.local/share/opencode` (in that order), plus any explicit database file set in `OPENCODE_DB`.

On Windows, QuotaBar uses the same history directories for the OpenCode card, native history scan, and Token Speed, reading user/system Registry environment variables as well as the current process environment. An explicit `OPENCODE_DATA_DIR` is one directory, even when its name contains a comma. If it is not an existing directory, an older comma-separated list is recognized for history only when every entry is an existing absolute directory. Otherwise `XDG_DATA_HOME/opencode` is the primary path, or (with neither override) `~/.local/share/opencode` plus the existing native `%LOCALAPPDATA%/opencode` history fallback. An explicit `OPENCODE_DB` file path (or filename relative to the primary data directory) is included alongside discovered `opencode*.db` files.

Set `QUOTABAR_OPENCODE_HISTORY_DIRS` to comma- or newline-separated absolute data directories for additional local history and Token Speed. Additional and fallback histories and custom `OPENCODE_DB` files outside the primary channel stores are used for history only. The primary OpenCode directory and explicitly configured QuotaBar keys still determine credentials. If a shell-only override differs from the QuotaBar process environment, history reports unavailable rather than mixing different profiles. Restart QuotaBar with the intended environment. If a resolved history directory disappears or cannot be fully enumerated during the card's refresh, QuotaBar reports history unavailable instead of publishing the remaining directories as a complete result and skips that refresh's native post-probe scan. Native scans otherwise read mutable files separately, not as an atomic snapshot.

## Detection

The provider enables when either:

- auth has a non-empty Go key, or
- local history already contains `opencode-go` assistant messages with numeric `cost`

## Data source

**With a key:** Session / Weekly / Monthly are **account-wide percents** from `/zen/go/v1/usage` (same numbers as the OpenCode dashboard), plus ISO `resetsAt`. Local SQLite is not used for those bars.

**Without a key:** bars are observed local dollar spend vs published Go caps (`$12` / `$30` / `$60`), clamped at 100%.

History includes Go and Zen assistant turns from both OpenCode database layouts. The card reuses unchanged local usage while recalculating time windows and reading account meters on each refresh. A busy or changing database is retried on the next refresh. Migrated turns with the same message ID count once. Repeat local scans reuse the last completed result while the database, its WAL file, and the legacy JSON files are unchanged; any change to those sources, the pricing list, or the calendar window triggers a rescan. QuotaBar also projects verified OpenCode bridge usage from the folder set in `QUOTABAR_OPENCODE_MUSE_SESSIONS`, and OpenCode-billed Hermes sessions when Hermes is enabled. Unpriced turns still contribute tokens. Local history belongs to the main OpenCode card, not each configured key.

## API errors

| HTTP | Meaning |
|------|---------|
| 401 | Key rejected — sign into OpenCode Go again |
| 403 `EntitlementError` | No Go subscription on this key |
| other / unreachable | Fail loudly (no silent $0) |

## Window rules (local fallback only)

- `5h`: rolling last 5 hours
- `Weekly`: UTC Monday `00:00`
- `Monthly`: earliest local Go usage as subscription-style anchor

## Port

OpenUsage **v0.7.9** (#1097). QuotaBar 1.4.1.
