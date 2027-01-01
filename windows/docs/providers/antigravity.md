# Antigravity

QuotaBar on Windows and Linux reads local Antigravity conversation history to show Today, Yesterday,
Last 30 Days, and Usage Trend. On Windows, this provider refreshes through the shared Rust engine
(`Rust/quotabar-engine/src/providers/antigravity/`); the legacy plugin and duplicate scanner are
deleted. Public builds do not read Google sign-in credentials, probe the local language server, or
make direct Google quota requests. Windows hides Antigravity quota meters and refreshes only local
conversation history; it does not run `agy usage`.

Antigravity and the former Antigravity CLI card now use a single combined history provider.
Both previously read the same app, IDE, CLI, XDG and T3 conversation stores. The old base
`antigravity-cli` request ID is a compatibility alias, not another scanner. Additional
account instances do not borrow the machine history. Existing provider settings and layout
are kept as migration backups; the combined card is enabled if either old base card was
enabled and otherwise remains disabled. An explicit CLI probe or interactive selection is
a manual opt-in; implicit CLI scans honor the combined setting.

Retained daily records are not rewritten or deleted. History, charts, rollups and the daily
local API use a combined daily observation: identical overlapping observations count once;
if observations differ, the largest measured token observation is used as a token lower
bound, with its own cost and token split rather than independently chosen maxima.
Its cost is uncertain, not a guaranteed cost lower bound. The API identifies such rows
with source `antigravity_legacy_overlap`. Old extra-card rows marked as local logs join this
machine-history projection, not an account-login attribution. Rows from other sources on
retired extra accounts remain separately recorded. Original stored observations (including their
source, account ID and ingestion time) remain available in the separate original-daily CSV
export; those observations may overlap and must not be added together. The projected
and original daily files are derived from one read transaction so a concurrent refresh
cannot make them disagree about the retained daily snapshot.

History processes one conversation database at a time and groups usage by local calendar date.
It formats each date once and keeps one subtotal per model per day. Token counts above
2,147,483,647 in a day are capped while the cost estimate still includes all accounted usage.

Legacy OAuth exchange has been removed. Existing legacy cached access credentials are read-only
and cannot be renewed by QuotaBar. Use Antigravity or its official CLI directly to sign in again.

See [Antigravity on macOS](../../../docs/providers/antigravity.md) for the official
`agy usage --json` engine path attempted on macOS; public quota meters are currently hidden there too.
