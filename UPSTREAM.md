# Upstream provenance

Status: **owned fork.** The tree was vendored from an internal workspace where it had been
tracked with no commits and no recorded provenance.

## Upstream

- Repository: `https://github.com/robinebers/openusage`
- Author: Robin Ebers
- License: MIT (see `LICENSE`)
- Brand: the OpenUsage name and logo are trademarks of Robin Ebers and are **not** used here, per
  `TRADEMARK.md`. This project is a fork and is not the official OpenUsage.

## Imported revision

The subtree arrived with its history squashed to nothing — 544 tracked files,
zero commits — so the original revision could not be recovered from local Git history.

It is now pinned by this repository's own history instead:

| Commit | What it is |
| ------ | ---------- |
| `3866cd1` | `chore: establish as-is baseline of vendored OpenUsage tree` — verbatim import, before any local change |
| `5818ab1` | `refactor: drop Sparkle auto-update pipeline` |
| `17776c5` | `refactor: rebrand OpenUsage to QuotaBar` |

`3866cd1` is the exact upstream-equivalent tree, so `git diff 3866cd1..HEAD` is the complete local
delta. The upstream version at import was `v0.7.10-beta.3`, per `CHANGELOG.md`.

To recover the true upstream SHA, diff this tree against upstream tags rather than guessing:

```sh
git clone https://github.com/robinebers/openusage /tmp/openusage-upstream
git --no-pager diff --stat 3866cd1 -- /tmp/openusage-upstream   # compare trees
```

## Local deltas from upstream

Local changes that matter when syncing shared code:

1. **Sparkle auto-updates removed** (`5818ab1`). Sparkle fetches its appcast and DMGs anonymously,
   through an upstream-owned, signed update feed. QuotaBar replaces it with a small updater of its own
   (`Sources/QuotaBar/Updates/`) that only public builds enable. The Windows app has its own signed
   Tauri updater. Both read this repository's `update-feed` branch (see
   `docs/development/releasing.md`). Upstream's release and GitHub Pages workflows remain removed.
2. **Rebrand to QuotaBar** (`17776c5`). Required by `TRADEMARK.md`. Build identity, user-facing
   strings, on-disk paths and the bundle id all changed. Internal symbols (`OpenUsageISO8601`,
   `Bundle.openUsageResources`) were left alone deliberately, to keep the upstream diff small.

3. **Shared model pricing catalogue.** QuotaBar adds OpenRouter as a dynamic rate source and places
   verified supplement overrides ahead of it. The supplement still reads from upstream's public URL,
   and the LiteLLM/models.dev snapshots remain local bundled fallbacks. Review pricing precedence and
   its cache behavior when syncing upstream changes to the shared pricing engine.
4. **Snapshot-only menu presentation and incremental accounting.** Opening the panel uses cached
   rows. CodexRouter and OpenCode keep compact local daily checkpoints; background refreshes read
   appended bytes and preserve the provider ownership split. Review these caches and their regression
   tests when syncing provider scanners or refresh behavior.
   CodexRouter checkpoints keep their file identity across catalogue changes and validate the rates,
   aliases, and dated fallbacks actually used before reusing a priced fold.
   Two priced variants share a cross-process write lock so app/CLI snapshots can both resume.
   Claude also reuses completed daily totals and a bounded gateway projection for unchanged sources,
   plus bounded append checkpoints for active session files. Preserve the local source-revision,
   ownership, cancellation, and memory-pressure checks when adapting upstream's tail scanner.
   Claude accepts nullable optional usage fields and ignores non-assistant usage objects. Antigravity
   correlates generation and step identities across row numbers, retaining only proven calendar days;
   undated records never become today's usage on launch. OpenCode reads both SQLite message layouts
   and deduplicates migrated IDs. Reasoning-only Router records keep their measured lower bound
   without blocking independent OpenCode history. Completed Router prefixes remain usable through ordinary appends during the wider fold; rewrites and replacements still invalidate them. Preserve these format-compatibility fixes.
5. **Rust backend (`Rust/quotabar-engine`).** Upstream is Swift-only. QuotaBar's macOS provider
   backends live in a cross-platform Rust engine linked through `quotabar-core` (see
   `docs/development/rust-core.md`): Antigravity, Claude, Codex, Copilot, Cursor, Devin, Grok, Hermes,
   OpenCode, OpenRouter, and Z.ai refresh there, alongside local history folds, in-process SQLite
   reads, and `.jsonl.zst` decoding. When syncing an upstream provider fix, check whether that
   provider now lives in the engine. The SQLite read-only open and
   source-signature techniques are adapted from rsusage (MIT, © 2026 Coobyk,
   https://github.com/coobyk/rsusage); keep that attribution in `Rust/quotabar-engine/src/sqlite.rs`.

6. **Windows shared-engine consolidation.** All 11 shared providers (Antigravity, Claude, Codex, Copilot, Cursor, Devin, Grok, Hermes, OpenCode/`opencode-go`, OpenRouter, and Z.ai) route through `Rust/quotabar-engine` on Windows by default through `windows/crates/quotabar-core/src/engine_bridge.rs`, with engine metadata/icons embedded in `quotabar-core` and the shared provider plugin directories deleted. Legacy Windows duplicate scanners and pricing modules are removed; pricing is single-source in `Rust/quotabar-engine/src/pricing/`, and usage-history semantics live in `Rust/quotabar-engine/src/accounting/` behind the thin Windows SQLite adapter. `QUOTABAR_ENGINE_PROVIDERS` remains a diagnostic allowlist and emergency kill switch during the compatibility window. Preserve this bridge, embedded metadata, fixture guards, and compatibility migrations when syncing upstream provider changes; upstream plugin edits for these providers must be ported to the engine.

7. **Google-terms build gate for Antigravity and Gemini.** Upstream still reads Antigravity's Google
   login and calls Cloud Code. Google's Antigravity terms (section 6) and FAQ forbid third-party apps
   from doing that, so public QuotaBar builds read local conversation history without using those
   credentials or endpoints. On macOS, the public engine may run the user's installed official
   `agy usage --json`, which owns its own sign-in and network access. The public presentation policy
   currently hides quota meters; Windows public builds likewise omit live limit meters. Direct private quota access is unavailable in this repository. On Windows the plugin host also
   blocks Google OAuth, Cloud Code and gemini.google.com requests, Antigravity Keychain and language
   server access, and Google cookies, and skips the `antigravity-ide` and `gemini-apps` plugins. The
   engine's Antigravity provider keeps the same fail-closed policy. When
   syncing upstream Antigravity or Gemini changes, preserve the fail-closed gate
   (`GoogleTermsPolicy`, `google_terms.rs`).

## Selective sync — 2026-10-21

Compared upstream `26132ff48d` (2026-10-18). Adapted these improvements without importing upstream branding, updates, provider activation, or pricing policy:

- `063eb0661ca810905e3f981aaaaff95a7df2e66e` (#1395): Argon Weekly quota, legacy-pool exclusion, and public limit export. Owner defaults: enabled when data exists, On Demand, unpinned, after Weekly; manual off persists. Existing fork Argon pricing already covers the rates and aliases.
- `9e6d36235263e3b06087be7cafc35395ebd8f5ba` (#1407): complementary Cloud Code quota summaries and paid-tier ID mapping. Retains the fork's host order, cancellation/auth classifications, schema diagnostics, and conservative freshness rules. Stops after a complete shared summary; a failed supplemental host cannot clear old omitted meters.
- `eab20cfda184b2743c9c9e3ad561abad92abb4f0` (#1409): identity-safe Cursor membership badges, percent-only org totals, and missing Extra Usage enrichment. Optional requests remain limited to org/team-shaped seats and use the fork's rate-limit/error gates.

Deferred the Claude reset-credit/claim dependency chain (new metric and write workflow), Cursor's replacement day-by-day history stack (overlaps the fork's verified CSV accounting), and deferred snapshot persistence (conflicts with cross-process freshness fences). Registry lookup caching is already present. These are fit decisions, not a blanket upstream merge.

## Update procedure

Refreshing from upstream is now safe and reviewable:

```sh
git fetch upstream
git diff HEAD..upstream/main --stat     # what upstream changed
git merge upstream/main                 # conflicts are expected in rebranded files only
swift build && swift test
```

Expect conflicts in anything that carries the product name. Resolve toward QuotaBar naming.

## Agent modification policy

QuotaBar is a maintained fork, so the old "do not edit this subtree" quarantine no longer applies.
The engineering conventions in `AGENTS.md` govern. The upstream notices — `LICENSE`,
`CODE_OF_CONDUCT.md`, `SECURITY.md`, `CONTRIBUTING.md`, `TRADEMARK.md` — must not be removed or
rewritten, and upstream attribution must be preserved.

## Popup adaptation — 2026-11-07

Adapted upstream `214ba770`: the screenshot action appears while the pointer is over a provider card. The existing single dashboard and customization controls remain in place.

## Claude billing currency adaptation

Adapted upstream `8a883219` to carry Claude Extra Usage's billing currency and minor-unit scale through
the dashboard and local limits API. Existing USD output and the fork's uncapped-row behavior are retained.

## Devin weekly-quota exhausted-window adaptation

Adapted upstream `6a28acec`: a missing weekly percentage paired with a valid future weekly
reset is treated as an exhausted window (100% used), not "no weekly quota" — proto3 JSON
omits zero values. The hidden-daily fallback in the Devin mapper now applies only when
both the percentage and a usable reset are absent, and present-but-unreadable percentages
fail as invalid responses.
