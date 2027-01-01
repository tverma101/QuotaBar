# Devin

Tracks your Devin quota using the login from the Devin CLI or the Devin app, plus the token usage the Devin CLI records in its local session database.

## What it tracks

| Metric | Meaning |
|---|---|
| Weekly | Weekly quota used (falls back to the daily figure only when Devin reports neither a weekly percentage nor a usable weekly reset; a valid reset with no percentage means the window is exhausted) |
| Daily | Daily quota used (hidden by default when Devin does not return a daily quota; an explicit Customize opt-in keeps the empty state visible) |
| Extra Balance | Overage/extra-usage balance in dollars |
| Usage Trend | Token usage per day for the last 30 days, from local CLI sessions |
| Today / Yesterday / Last 30 Days | Tokens used that day or across the last 30 days, from local CLI sessions; below the caret |

When Devin reports your plan name, QuotaBar shows it beside the provider name.

## Token usage comes from local sessions

Token usage comes from the Devin CLI's local session database (`~/.local/share/devin/cli/sessions.db`)
and per-session `log.jsonl` files. Ordinary Devin sessions count without an export flag. QuotaBar
counts each measured request once, including requests recorded in both formats. See the
[Windows Devin guide](../../windows/docs/providers/devin.md) for Windows paths. Both apps use the
same source-selection and accounting engine. Session data takes priority over transcript exports.

When the session sources hold no measured calls, QuotaBar uses the ATIF transcript exports in
`~/.local/share/devin/cli/transcripts`. Sessions launched with `devin --export` or run through
Devin Desktop can leave an export there. The tiles show "No data" when the local sources have no usage.

Within and across scan workers, QuotaBar stores its session-usage cache in a compact binary format
(automatically migrating older JSON caches) and reuses totals while the source data, reporting window,
and model prices stay the same. When the session database grows, QuotaBar updates the
saved results and rechecks recent entries for corrections.
In automatic history mode, changes to the session database, its SQLite write-ahead log, or a
session's `log.jsonl` file can refresh Devin's token history between regular sweeps. This
includes sessions recorded only in a log file, before the database has caught up. These local
refreshes run at most once every 15 minutes and reuse the existing quota figures.

Tokens are counted per model call. Reasoning levels for SWE-2, SWE-2 Flash, and SWE-2.1 appear under
one row per model. SWE-2.1 Ultrafast has its own row and rates. These totals sit under the Devin caret.

QuotaBar estimates local Desktop and CLI extra-usage costs from the self-serve rate in effect when
each call ran. These are value-of-usage estimates, not a billing statement: the documented free
promotional windows price at the adjacent discounted rate card rather than zero, so a heavily used
model never reads as missing or worthless. A call with an unpublished rate for one of its token
buckets still counts toward token totals. The internal `compactor` lane has no published rate and
estimates at the SWE-2.1 card. The quota API provides meters and balances. It does not provide a
per-call bill. [Devin model pricing](https://docs.devin.ai/desktop/models)

The Gemini 4 Neon estimate uses the exact public route `google/gemini-4-neon` for both local
reasoning variants.

## Where credentials come from

Checked in this order — whichever works first wins:

1. Devin CLI credentials: `~/.local/share/devin/credentials.toml` (uses `windsurf_api_key`, and `api_server_url` when present)
2. The Devin app's local state database

If the CLI credentials fail but the app is signed in with a different account, the app's auth is used instead.

A saved account session token added in Settings on Windows uses only that token. It does not read the machine's Devin credentials or local Devin session history, and an extra account without its own token fails closed.

## Troubleshooting

- **"Not logged in"** — run `devin auth login`, or sign into the Devin app, then refresh.
- **"Couldn't read Devin's local credentials"** — check read access to `credentials.toml` and Devin's state database, then refresh. An existing but unreadable source is reported separately from a missing login.
- **"Devin's service returned an error (HTTP …)"** — Devin's API answered with an error status. QuotaBar logs the status; try again in a moment.
- **"Devin returned quota data QuotaBar couldn't read"** — the response no longer matches the expected shape. QuotaBar logs this so the change can be diagnosed.
- **"Couldn't reach Devin"** — the request never completed. Check the connection and try again.
- **Weekly shows the daily figure** — only when Devin reports neither a weekly percentage nor a usable weekly reset does the daily quota fill the Weekly row (with no reset time of its own). A valid weekly reset with an absent percentage instead means the weekly window is exhausted, so the row reads 100% used.

## Under the hood

Connect RPC `GetUserStatus` on the configured API server (default `server.codeium.com`). Quota percentages arrive as "remaining" and are flipped to "used". No token refresh — a 401/403 switches to the next auth source instead. The Devin app's stored credential is read from its state database only when that file changes, so a quiet refresh does not re-read it. A reported reset time that is zero, stale, or outside a believable window is ignored, so the row falls back to its own cadence ("Resets in 24h") instead of reading "Resets soon" forever.
