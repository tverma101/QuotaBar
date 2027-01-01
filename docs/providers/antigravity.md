# Antigravity

Shows your Antigravity (Google's AI IDE) token usage and estimated spend from the conversation history
Antigravity already keeps on your Mac.

## Public builds and Google's terms

Google's [Antigravity terms](https://antigravity.google/terms/) (section 6) and
[FAQ](https://antigravity.google/docs/faq/) do not allow third-party apps to use Antigravity's
Google sign-in or call its internal quota service. Since Antigravity CLI 1.5.22 there is an official,
read-only command that users can run directly: `agy usage --json`. QuotaBar's macOS engine
may run the installed command during refresh, but the public presentation policy currently hides
Antigravity quota meters. The card shows local usage history and estimated spend only.

| Metric | Meaning |
|---|---|
| Usage Trend | Daily token usage from local Antigravity conversations |
| Today / Yesterday / Last 30 Days | Local token usage and estimated API-equivalent spend |

The engine may launch your own installed `agy` during refresh, subject to local activity, reset
and retry scheduling. `agy` handles its own sign-in and network requests; QuotaBar never reads,
copies or refreshes its sign-in or contacts Google directly in public builds. Automatic updates
are disabled for these runs.

Public builds never read Antigravity's Keychain login, never refresh Google tokens, never look for
Antigravity's local language server, and never wrap any other `agy` command. Setup detection only
checks whether a conversation database or an `agy` executable exists; it never launches `agy`.

Private Google access is unavailable in this repository. To sign in again, use Antigravity or its official CLI
directly; do not supply OAuth tokens to QuotaBar.

Extra Antigravity accounts are not supported. Local conversation history belongs to this PC, and
public builds have no Google login for a second card. An extra account shows an error and does not
repeat the main card's history.

## Spend and usage history

Note the daily numbers can be nonzero on days you never opened Antigravity: the fold counts every
generation the IDE recorded locally — including autonomous/background agent turns. QuotaBar cannot
distinguish an agent turn from one you typed, and it will not silently drop either, so the history
is simply what Antigravity's stores hold. Disable the provider to stop refreshing and hide its
dashboard card; switch off **Show Turned-Off Providers** in Settings → **Usage & Spend** to exclude
its saved usage from Total Spend and History. Retained local history is not erased.

QuotaBar reads generation token counts, including the fixed system prompt, from every local
conversation store:

- `~/.gemini/antigravity*/conversations/*.db` — the app, IDE, CLI, and compatible clients.
- `~/.config/antigravity/conversations/*.db` — the XDG location some clients use.
- `~/.t3/userdata/providers/antigravity/<instance>/antigravity-acp/conversations/*.db` — T3 Code
  runs Antigravity with a private home per instance, so this usage never appears under `~/.gemini`.

Discovery only lists these folders; it never reads credentials from them. It estimates API-equivalent cost using the shared
[model pricing](../pricing.md). These are estimates, not subscription charges, and conversation
content never leaves your Mac.

Older stores include generation dates directly. Newer stores keep dates in conversation steps.
QuotaBar matches their UUIDs and bot IDs even when row numbers differ. Repeated matches are usable
when they agree on the local calendar day; conflicting days stay incomplete. Records without either
ID can still use the legacy row-number match. Undated records never become today's usage on launch.
If a store supplies neither embedded dates nor usable step dates, its dated totals stay unavailable.
Native stores use measured generation rows only. Explicit T3 ACP stores can additionally count dated
primary steps whose token lanes exist only in step metadata, after removing mirrors represented by a
measured generation row; conflicting or unresolved mirrors stay out rather than being double-counted.
Durable checkpoints also record whether the source was classified as T3 ACP, so a native alias cannot
reuse ACP rows and an ACP store cannot reuse generation-only rows.

Today, Yesterday, Last 30 Days, and Usage Trend combine recent local usage. Usage History retains up
to ten years. Public builds display local history, not quota meters. Local accounting has its own
freshness stamp and warning; opening the panel or Usage History recomputes carried or stale history.

The Rust history scanner keeps a bounded in-memory cache of parsed accounting events and durable
per-database checkpoints in `usage-accounting/antigravity.sqlite3` inside QuotaBar's Application
Support folder, outside the disposable engine cache. The checkpoints contain measured model names,
token counters, and timestamps, not conversation content. When every discovered store, the local
time zone, the pricing list, and the reporting window are unchanged, QuotaBar reuses a persisted
whole-fold result across scan workers without reopening the per-store checkpoint database. When any
source changes, QuotaBar reuses retained, unchanged
sources without reopening them, and every scan prices the measured tokens with the current price
list. Only complete readings are written to memory or durable checkpoints; an incomplete reading
never replaces a good checkpoint. The older engine-cache format could omit oversized tokens, so
QuotaBar deliberately leaves that old file untouched and performs a one-time rescan into the new
format to correct the undercount. After that rescan, saved rows survive memory and disk cache
eviction.

The transcript logs don't include token accounting, so they aren't used. QuotaBar opens Antigravity
databases in SQLite read-only mode and never retries with read-write access; SQLite may still use WAL
sidecars while reading. Large generation records use SQLite's read-only incremental BLOB API to
project accounting fields while skipping conversation payloads. Reads are capped at 512 KiB and the
projected envelope at 64 KiB; ordinary batch limits stay the same. Valid projected rows are counted
normally. Records that exceed these bounds or cannot be projected are skipped, mark that source
incomplete, and produce a warning rather than a silent undercount. The same applies to generation
rows stored as text or numbers instead of blobs and to steps rows with non-blob metadata: those
records are skipped without discarding the rest of the store, which still counts as a lower bound
while the source is marked incomplete. Token counters with the wrong protobuf wire type, duplicated
counter fields, or a total beyond 1e15 per generation are rejected rather than counted with
invented zeros.

While the same physical database file is temporarily unreadable or has incomplete oversized records,
QuotaBar may use that file's last-good checkpointed measurements and marks the combined result as
potentially incomplete. Readable sibling stores continue updating. A store that changes while a
scan is running keeps the fold reused for that pass; the next scan picks up the new revision. This fallback is tied to the
same observed file identity: it is not carried to a replacement or rotated file, and a complete
discovery that finds the source removed deletes its checkpoint. Recovery after confirmed deletion
or rotation is not guaranteed, and sources lost before their first complete checkpoint cannot be
recovered. If no current or checkpointed result is available, the provider keeps its previous visible
history as last known where possible. Missing or unpriced models aren't assigned an invented price.
Rows without a trustworthy timestamp are excluded from dated totals rather than guessed.

## Troubleshooting

- **"No Antigravity usage found yet"** — public builds count tokens only from local conversation
  history, and none was found. Use Antigravity (the app, IDE, `agy`, or T3 Code) on this Mac, then
  refresh.
- **Where are the quota meters?** — the public presentation policy hides them. You can run
  the official `agy usage --json` command yourself if it is installed and signed in.
- **Spend or usage history shows "No data"** — none of the discovered Antigravity stores has usable generation or ACP step records in the current 30-day window. Open Usage History to see older retained records, or run an Antigravity session on this Mac and refresh.
- **Some usage is missing** — a store may be temporarily unreadable or contain records that cannot be projected within the bounded reader. QuotaBar can include last-good measurements only for the same database file while readable stores continue updating; it does not recover confirmed deletions or rotations. Check Settings → Tools & Support → Copy Log Path for a read warning, restore access or repair the store, and refresh.

## Under the hood

Spend history comes from generation-accounting records in local conversation databases.
The official CLI owns its own sign-in and network access.

Thanks to [FelixIsaac](https://github.com/FelixIsaac) for identifying the conversation-database source and contributing the original SQLite/protobuf implementation in [issue #1120](https://github.com/robinebers/openusage/issues/1120) and [pull request #1058](https://github.com/robinebers/openusage/pull/1058).

> Local conversation storage may change without notice.
