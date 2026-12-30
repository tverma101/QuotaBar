# Refreshing & Caching

On launch, QuotaBar shows a small loading icon while it captures shell settings and resolves account
identities. Provider cards and cached usage appear only after that identity scan finishes, so cached
data is never shown under an unverified account. Claude Desktop account discovery reuses one decoded
credential cache across its organizations rather than rereading it for each card.

## When data updates

- QuotaBar checks every enabled provider at launch. Routine live-quota checks run every minute on AC or every two minutes on battery or in Low Power Mode, whether the panel is open or closed. Most routine ticks cover pinned and notification-relevant meters; every five minutes, the next regular check also covers all other enabled providers. Opening the panel shows cached values and never advances these deadlines or schedules provider work. Antigravity's limits come from `agy usage --json`. QuotaBar launches it only when local Antigravity history changed (at most every 2 minutes), a limit window reset, 30 minutes passed, or you pressed Refresh (at most once a minute) — never on every quota tick. Time asleep counts toward the quota deadline, measured on a sleep-aware monotonic clock: when the Mac wakes, QuotaBar re-checks immediately, so meters refresh promptly if the interval passed during sleep (the footer no longer sits at 0s over stale meters), while a short sleep does not refresh early. Waking does not by itself start a history scan — accounting keeps its own schedule.
- By default, QuotaBar runs a full usage-history sweep every four hours. Between sweeps, lightweight file checks watch active local history sources (OpenCode, Claude including nested subagent logs and Cowork sandboxes, Codex including archived rollouts, router homes and FCC's proxy database, Antigravity, Grok, Hermes, pi, Z.ai, and Capy) and Cursor meter changes. When a provider's local usage actually moves, QuotaBar queues a provider-only fold (at most once per minute while the panel is visible, every five minutes on AC while hidden, or every ten minutes on battery / Low Power Mode) and skips unchanged providers. Changes to Claude, Codex, Hermes, pi or the OpenCode Muse bridge also queue enabled OpenCode cards because OpenCode folds those local sources; Cursor waits for its five-minute remote export cache and queues a refresh when its meters move, its history is missing or overdue, or local Grok Build usage files update. While Grok Build's export is unavailable, changes to Grok Build usage saved on this Mac refresh its card and clear stale-history notices once local usage is current. A visible manual retry or visible narrow fold uses the interactive CPU budget, while scheduled full-history sweeps stay paced. Routine scans and CodexRouter ledger changes share a five-minute worker cooldown, even after quitting and reopening QuotaBar. A warm launch can show local cached history without starting a scan. When iCloud Sync is enabled, its five-minute history schedule still applies. History folds run independently of quota checks. The panel countdown tracks the same power-aware quota deadline in every view.
- The provider header displays Outdated when a quota check or a usage history update is overdue. Each uses its own freshness window, so a healthy background history cycle does not show a stale badge.
- Refresh requests that need all providers run in two phases: fetch every enabled provider's live quota meters, then recompute local accounting (spend tiles and history) and merge it with those meters. Accepted explicit background triggers follow the same ordering. A due history scan runs even if the previous snapshot is still fresh, preserving the recovered meters and normal failure backoff. A visible CodexRouter usage change queues a narrow Codex/OpenCode fold without quota API rereads. Freebuff cloud activity and changes to Devin's local session database or session logs each queue a provider-only fold at most once every 15 minutes while automatic history is enabled. Refresh Now, the one-shot CLI, and the local API can refresh directly.
- While a pass is running, repeated wakes of the same kind coalesce, while distinct causes (ledger changes, provider toggles, and refresh requests) are all retained for the next pass.
- A cached value's freshness also tracks its **meters**: a fold-only pass recomputes spend/history while reusing the meters from the previous quota fetch. Meter-only scopes use a 50-second freshness window, while full/history scopes keep the five-minute window. Providers with no quota meters use the fold timestamp as their freshness stamp. The scheduler moves its deadline after a live quota attempt (or a due no-work tick); an early pass that only hits cache or scans a local-only provider moves neither the deadline nor the footer countdown. Together these prevent equal-deadline cache hits from stretching subscription refreshes to every other minute. Full-refresh cache checks include both history and meter stamps, so recovered meters age on their own clock and the next quota pass re-reads the API instead of cache-hitting on old percentages. Fold-only accounting checks the history stamp alone; otherwise old recovered meters would make every completed fold look stale and restart accounting continuously.
- Local JSONL folds treat an oversized discarded record as an incomplete source. They keep the prior complete history and do not advance the byte checkpoint over data that may contain usage.
- Quota and local-history failures have separate retry windows. A failed quota request does not hold back a local fold, and a local scan failure does not postpone the next live meter request. The provider’s **Retry** button in **Customize → Provider Health** runs meters first and then folds providers that export local history; both phases retain the same one-dialog Keychain allowance and use the interactive CPU budget. The card header shows a spinner while the retry runs. If a newer manual action supersedes the meter phase, silent recovery keeps the interactive accounting budget without reopening Keychain. The error remains until the work that failed succeeds. Full-refresh failures share backoff with those component passes. Forced retries keep their requested scope through the provider deadline, so a meter retry does not unexpectedly start a slow full-history scan. Hermes local history runs in the accounting phase of the automatic schedule. An interactive two-phase retry that already scanned Hermes in its first phase skips the duplicate fold. Deferred history retries keep their cache, backoff bypass, and manual Keychain context when a meter pass finishes first; disabling that provider invalidates its queued history request, including a request already handed to the scheduler. Explicit deferred requests can resume as a narrow provider-only batch in their original scope. An automatic scan that collides with work already running can try again in its next scheduled slot.
- Every local scan has a CPU limit, described in [CPU limits for scans](#cpu-limits-for-scans). A menu-bar tick only refreshes providers that can actually put something in the menu bar: those with a starred metric, plus any with a visible bounded metric while quota notifications are on. A provider you've hidden from the strip with **Show in menu bar** is skipped, since nothing it produces can be drawn there — and a provider with nothing starred is never woken just to recompute a value nobody displays. Opening the panel does not refresh anything by itself. Persisted summaries make unchanged CodexRouter and OpenCode refreshes skip event bytes.
- Fold-only passes (the periodic history refresh and accepted ledger wakes) run in a short-lived **scan worker**: QuotaBar re-launches its own executable with `--scan-worker`, the child folds the requested providers against the same shared disk caches, prints the refreshed snapshots, and exits. A fold's parse working set — the JSON decoding churn of large local logs — therefore settles into the child's memory and dies with the process instead of piling up inside the menu-bar app. One pass folds its whole provider set in a **single child** instead of one child per provider — account discovery, the login-shell capture, silent Keychain metadata queries, and process startup are paid once per pass, not per provider — folding light providers concurrently and heavy local-corpora providers one at a time (their parse working sets never stack in the child either). Discovery itself is scoped to the families being folded: a child folding only providers with no Claude/Codex account cards reads neither family's credential stores and does not capture the login shell for CodexRouter discovery (OpenCode still discovers both families, since its gateway fold reads their saved-enabled corpora). The child inherits the pass's scope and pacing (scheduled and hidden narrow passes run paced; manual refreshes, retries, and folds running while the panel is visible keep the interactive CPU budget). The parent publishes the returned snapshots, so the worker cannot supersede the refresh that launched it. A child that cannot start can fall back to a local fold. A timeout or unsupported worker response appears as a history error and preserves the last verified snapshot. If one member of a batch is unreadable, the app can still use the valid members. The child folds only the requested cards on top of saved enablement: requesting one Claude or Codex account card does not switch on its sibling cards, so OpenCode's gateway fold in the child sees the same enabled accounts as the app itself. `QUOTABAR_DISABLE_SCAN_WORKER=1` turns the worker off and always folds in-process.

Background refreshes reuse unchanged spend and trend rows until the local day or history
changes. A history batch reserves the order of its results together, without changing when quota or
alerts refresh. Quota updates reuse the saved encoding for unchanged providers. Maintenance for
old parse-cache directories runs at most once a day per provider cache, even across relaunches. The app waits for the worker to finish or reach its deadline without polling;
cancellation still stops the worker.
- After local midnight, Today, Yesterday, and 30 Days are calculated for the new date from the saved daily history. Midnight does not start a scan. History scans cover the **lifetime** window, and the recent-period tiles select the relevant days. Parse and aggregate caches make the lifetime scan incremental after its first pass.
- Turning a provider on in Customize schedules quota checks promptly. Its local history is included in the next automatic sweep or can be requested immediately. Turning one off cancels its in-flight refresh; cancellation checks stop later scanner and API stages, a cancelled Rust HTTP request aborts its in-flight request instead of waiting for the timeout (closing an incomplete HTTP/1.1 connection, not necessarily a multiplexed HTTP/2 connection) and starts no retry, and disabled cards are never selected by later passes. Disabling the last Codex card also disarms the CodexRouter file and directory watches, so a turned-off source is not even monitored; enabling a Codex card arms them again. Disabling a Codex card cancels sibling scans that captured its peer-home list. Codex managed-home deduplication walks only enabled peer homes. Claude account ownership metadata is cached across enabled cards; a shared-root candidate is read only through its ownership preamble and first usage row to classify it, then nonmatching usage rows stay out of the enabled card's parser. A CodexRouter ledger wake is ignored when every Codex card is disabled, and OpenCode is not rescanned for that disabled source. Ledger appends collect for at least one minute and use the shared history budget. A pending append survives relaunch. When a full sweep is due within one hour of the next available narrow scan, that sweep handles the ledger.
- OpenCode's combined spend fold also skips Claude, Codex, Hermes, or Muse log sources when that source family is disabled; with multiple Claude or Codex account cards, it folds only enabled Claude scanners and Codex homes. Hermes reads its local database on the history schedule and does not advance the quota deadline.
- Turning a provider on (yourself in Customize, or automatically by first-launch/new-provider detection) fetches it promptly instead of waiting out the interval — even when the change lands in the middle of a refresh that's already running.
- The Dashboard and Settings footer shows `Next update in Nm`. **Clicking it (or pressing ⌘R while that footer is present)** refreshes immediately, skipping the cache.
- Keychain reads on scheduled/background passes are silent. A user-requested Refresh (including a provider's context-menu Refresh) can show at most one Keychain read dialog across all provider cards. Only one interactive Security query may be in flight at a time. A newer Refresh invalidates an older prompt context and cannot start another interactive query until the synchronous read returns. Sibling reads wait while a claimed query is still in cancellable setup; if that setup ends before Security starts, a sibling can use the returned prompt budget. Once the read begins, the budget stays spent. If a prompt is cancelled, QuotaBar suppresses duplicate reads for the rest of that action; a successful grant clears the per-item block, and concurrent reads of that same item retry silently after the granted read returns. A manual Claude Desktop read that joins a silent background load can retry that failed result under the manual action's existing prompt budget. Repeated Keychain refusal and Security status logs are suppressed per item until a successful or missing-item result. Other persistent Security read failures are retried after 15 minutes on background passes; a new manual Refresh bypasses the delay, while follow-up phases of the same action reuse the failed-read result. Credential writes also forbid authentication UI; if a rotated-token write requires interaction, QuotaBar returns a typed Keychain access error rather than prompting during persistence.
- Catalog reloads always start a replacement scheduler with background permissions, even when a reload is triggered during **Refresh Now**. QuotaBar cancels the retired catalog's in-flight provider work before replacement, preventing an old manual Keychain grant from reaching background work or duplicate requests from running beside the new catalog.
- If a newer manual Refresh supersedes a provider while it is loading credentials, QuotaBar discards that load before trying fallback credentials or publishing its stale result.
- Canceling a provider load or starting a newer manual Refresh invalidates the LocalAuthentication context attached to an active Keychain read. Security.framework's `SecItemCopyMatching` call is synchronous, so macOS does not guarantee when the call returns or the prompt disappears after invalidation. QuotaBar keeps the interactive-query slot occupied until the call returns.
- The one-shot `quotabar` command reuses this same persisted cache for five minutes, refreshes missing or stale entries without starting the app, and exits. Its account identity scan runs off the main actor along with provider credential loads. `quotabar --force` runs the same forced provider refresh as ⌘R regardless of cache age.

## CPU limits for scans

Scans never get the whole processor, however large the history is or which scanner reads it.

| Scan | Limit |
|---|---|
| Scheduled or started by a file change | A quarter of one CPU core |
| The same, in Low Power Mode or when the Mac is hot | An eighth of one core |
| Requested by you, or waiting on screen | One core |

A short burst above the limit is allowed after a quiet spell, so a small refresh finishes at once.

- **The app enforces the limit.** History scans run in a separate process. QuotaBar measures that
  process and everything it starts, and pauses them when they overspend. A scanner does not have to
  cooperate, so a new or misbehaving one is limited too. If QuotaBar quits, the scan ends with it.
- **Scans inside the app share one limit.** Capy history, Token Speed (including its custom providers) and
  refreshes you start by hand run in the app. All their threads share the same allowance.
- **An interrupted scan continues.** Parsed log files are saved as the scan goes, and a large log
  keeps the lines already read. A scan that is cancelled, times out or is cut short by a restart picks up
  from there instead of starting over.
- **Time limits are a safety net.** A background scan may take up to 5 minutes per provider and
  15 minutes in total. The other limits are 2 and 5 minutes.

## On-demand history

Run `quotabar scan mode on-demand` to pause automatic history scans and keep live quota checks
running. Cached daily history still rolls over at midnight. Use `quotabar scan enqueue` to request
a background scan, or **Refresh Now** to refresh directly. The queue runs when the app is open and
survives app restarts. See the [CLI guide](cli.md#history-scan-mode-and-queue) for commands and retry
behavior.

## Background refresh without opening the menu

After updating to a build that reads Codex Router archives, automatic history mode queues one
local backfill for enabled Codex and OpenCode cards. Their previous History stays visible until
the new scan is saved. On-demand mode does not queue that backfill; a manual history scan still
reads the archives.

Ask the running app to refresh meters and usage history with this local notification.

```sh
swift -e 'import Foundation; DistributedNotificationCenter().postNotificationName(Notification.Name("com.quotabar.refresh"), object: nil, deliverImmediately: true)'
```

Bursts collapse into one request, and accepted requests are at least 15 seconds apart. Posts during
the cooldown queue one pass at its end. The pass can run with the panel closed and keeps normal
failure backoff. Enabled history cards rescan their sources, and quota refreshes can call provider
APIs. Use Foundation's distributed notification channel for this request.

Router accounting keeps compact daily checkpoints. An unchanged ledger reads no event bytes, and
an append reads its new bytes. CodexRouter keeps the pricing dependencies of its completed fold, so
changes to unrelated catalogue models reuse the checkpoint. A used rate, alias, or dated fallback
change rebuilds it. Rotation, rewriting existing data, or a new accounting window can also require
rebuilding. The app and CLI keep up to two recent priced checkpoints for a fold, so temporarily
different rates do not repeatedly replace their only saved copy. The initial compact router fold runs without the pacing delay so it
can finish within the provider deadline; the rest of instrumented automatic accounting remains paced.
A fold reads only through the EOF captured at its start. A concurrent append keeps the completed
prefix and leaves its new bytes for the next refresh, instead of discarding the fold and reparsing the
whole ledger. Inode changes, truncation, and same-size rewrites still require a new fold.
Successful request records with no token measurement do not block the rest of the Router ledger.
Measured usage stays visible, affected days are marked partial, and missing counts are never treated
as measured zero or estimated from text. A malformed or half-specified measurement still rejects the
fold. Native session rows remain eligible to fill gaps left by unmeasured requests.
Freebuff Desktop history reads only when its database or WAL revisions change; meter-only passes skip
that history, and history-only passes skip the session API and Keychain.
- While a provider is fetching, a small spinner appears next to its name (and one shows in the footer beside the countdown), so you can tell a refresh is in flight rather than wondering if the numbers are stale.
- With [iCloud Sync](icloud-sync.md) on, a refresh batch writes one machine-history file after the whole
  batch finishes. Manual provider refreshes write after that provider finishes, and adjacent changes are
  debounced into one write.

## Idle behavior

The panel window stays ready between opens. Its dashboard content mounts only while visible and is
released when hidden. Opening it reads cached usage for the cards in view. Scrolling loads more
cards, and expanding a card loads its On Demand metrics. A closed panel has no dashboard timers or
animation loops running.

Each completed history result reaches its card while the worker continues scanning other providers.
Cursor's remote history export runs after the local folds.
Unfinished providers report their own accounting timeout, and successful quota readings stay visible.
The app decodes the worker output off the UI thread.

Lightweight provider refreshes remain active while the panel is closed so the menu-bar strip stays
current. They honor the snapshot cache and failure backoff, normally fetch pinned provider meters
concurrently (serializing under memory pressure), and coalesce menu-bar image updates when several
accounts publish state together. Notification and telemetry evaluation runs right after a refresh
pass lands (so meters are fresh when pace alerts are judged) and, between passes, at a bounded
30-second cadence — not on every wake of the periodic loop, so pace alerts and the once-a-day
analytics beat stay timely while idle ticks stay free. (When all notification triggers are off,
metric resolution is skipped entirely, with just the deduplication state pruned.) Allocator free-page relief runs after an actual accounting pass, not on
a no-work wake. Routine passes do not evict warm parse caches or clear HTTP responses. Closing the panel releases display caches and keeps accounting and pricing caches warm; OS memory pressure and the memory ceiling release the rest.

## Caching

Completed provider results are saved as they arrive, using the same write lock as the CLI.
A slow provider in the batch no longer delays saving results that are ready.

Snapshots are cached on disk and load at launch. OpenCode reuses its daily database totals
when the database, journal, and date windows match, and incrementally folds only new or updated
`session_message` rows as the database grows. It still checks gateway usage (reusing persisted
Claude and Muse gateway folds across workers when their source files are unchanged) and
updates rolling Go windows. Codex gateway scans reuse completed projections for
unchanged rollouts, and the parser resumes an appended rollout from a saved position.
Antigravity reuses its completed daily fold across unchanged workers before checking per-database
checkpoints. A database or journal change triggers a source
read. Antigravity applies current prices and local dates when it builds history.
Cursor reuses its completed 30-day spend export for five minutes across routine refreshes —
including between scan-worker processes — when the account, local day, and pricing are
unchanged. Refresh Now always downloads a fresh export. Grok Build checks saved account exports
and local SDK runs separately. Changes to either source can update the combined totals while the
current account's export is still cached.

Claude and Codex cache entries also remember which account produced them. If you swap the account
signed in at the provider's default home between launches, the previous account's cached values are
discarded at the next launch (the card starts empty and fills on its first fetch) instead of briefly
showing the old account's limits and plan under the new login. Grok Build also sets the previous
account's history aside but keeps counting it on the one Grok Build card. OpenCode fingerprints its complete Go
key inventory, including a single key or an empty inventory. At launch, a changed or unreadable
inventory clears cached quota meters while retaining machine-local spend history. During a refresh,
an unreadable credential source withholds new Go quota requests and clears caps whose account owner
cannot be verified, while retaining machine-local spend history.

A cached value only counts as *fresh* (skip-a-refresh fresh) when it was fetched **during the current running session**. So a value cached in an earlier session always re-fetches on the first pass after launch — you still see it instantly, but the app never waits out the old interval before getting live numbers. This matters after an update: a new app version refreshes right away instead of showing the previous version's data until its interval lapses. Within a session, live quota meters count as fresh for 50 seconds; the scheduler requests them every minute on AC or every two minutes on battery / Low Power Mode while closed. Full/history data keeps the five-minute interval.

Claude, Codex, and pi spend history has a separate local-log parse cache under
`~/Library/Application Support/QuotaBar/log-scan-cache/`. It stores parsed usage events before QuotaBar
applies model-rate estimates, so pricing updates take effect without re-reading unchanged JSONL. On
relaunch, an entry is reused only when its path, size, modification time, and parser version still match.
Same-home cards share parsed data, and changing one source file rewrites only that file's record. Old files
leave the cache as the history window advances, and identities unused for 35 days are removed. Saved
Codex Router fold records older than a week are pruned during later saves. App writes
are debounced until after refresh; the one-shot CLI drains pending writes before it exits. Freebuff
Desktop uses three checks so a refresh can reuse work across app and worker restarts:

- File identity, size, and write and change times cover each project database and its WAL. A match
  can reuse the saved daily totals without opening SQLite.
- For a changed project, SQLite reads only the accounting fields. The fingerprint of that
  projection can match even after an unrelated title edit or WAL checkpoint. If it matches,
  QuotaBar reuses the saved totals without opening the other projects' cached turns.
- If accounting fields changed, each receipt's fingerprint includes its ID, timestamp, measurements
  and model selection. Existing receipts keep their parsed values, in-place edits replace them,
  and deleted receipts leave the totals. The saved result also checks pricing, model names, calendar,
  and hosted receipts, and expires when a future-dated receipt becomes eligible.

Checks before and after reading keep a concurrent database change from being cached under the
earlier revision. Cache writes are bounded and atomic.
Antigravity does the same for each conversation database: parsed generation events plus the priced
daily aggregate are mirrored to disk and validated against the database's file stamps, so a fresh
process skips the SQLite read and protobuf decode entirely, and an appended database verifies its
cached prefix and folds only the new rows.

On Windows, Claude, Codex, pi, Grok, OpenCode legacy JSON files, Amp threads, Kimi wire logs, and
Copilot session/telemetry logs keep an in-process parsed-file cache. Cursor transcript token estimates
use the same metadata-and-content validation. An unchanged file only needs a metadata check on the
next scan; a changed file is reparsed. Entries are validated by file metadata plus a sampled content
fingerprint, catching same-size rewrites without hashing every log byte on each refresh. Finished
per-day rows are also memoized for the exact fingerprinted input set, lookback window, local time-zone
offset, and pricing revision, so an unchanged provider scan only clones its small day rows instead of
re-folding hundreds of thousands of events. Changed scans fold borrowed cached events rather than
copying every Claude/Codex/Grok/pi entry again. Rows without provider IDs are fingerprinted by timestamp,
model, tokens, and cost so identical rows from overlapping files are not double-counted. Kimi's cache
key includes the configured default model, and Copilot applies cross-session deduplication after
reading cached raw events so replacing cached entries cannot count one response twice.
Muse Code sessions, the Hermes gateway, and the Freebuff, Hermes, and OpenCode Go databases also
reuse their last results while their files are unchanged.
Each parsed log cache keeps up to 32 MiB of estimated retained data, favoring newer files. Larger
files and older files beyond the budget still contribute to the scan. Active parsing and the
WebView2 process have separate memory costs.

Windows keeps the tray icon up to date independently of the panel. If only the tooltip changes,
QuotaBar updates the tooltip without drawing another icon. Temporary icon images are released after
the tray takes its copy.

Windows plugin probes reuse the QuickJS runtime belonging to their worker thread, while still creating
a fresh isolated JavaScript context for every provider and account. A worker runtime is retired after
a bounded number of probes (or replaced if context creation fails), bounding accumulated runtime state
without paying runtime construction cost for every refresh.

QuotaBar keeps the capped native Codex session tail and Claude append cache warm between scans so
appends do not reparse unchanged history. The larger CodexRouter index also stays warm between scans. When the process crosses its memory budget or macOS reports memory pressure, QuotaBar saves
pending parse-cache writes and releases those arrays in the background. This cleanup does not require
the main thread and keeps the app running without clearing the usage values already on screen.
Between cycles QuotaBar prefers to keep these caches warm: releasing them every pass would make each
accounting cycle cold-rebuild the provider databases, which costs CPU and leaves the rebuilds' parse
churn parked in the heap as fragmentation.
Antigravity's in-memory database rows and step-date index are evicted together under memory pressure;
a later scan reloads rows and the priced aggregate from the disk mirror instead of rebuilding them
from SQLite, re-deriving the step-date index only when a scan needs to resolve undated rows.
Freebuff's cached receipts and completed accounting fold are also released; the next history scan
re-reads its local databases. After each cleanup (and at the end of every refresh cycle) the app also
asks the allocator to hand its free pages back to the system, so the settled footprint tracks the
live caches instead of the scan's transient peak. Long log scans check in as they go: once the
footprint has grown a threshold past the last hand-back, the allocator's freed pages are returned
mid-scan, so a history fold's peak stays near its live aggregates instead of piling up parse scratch.

Claude and Codex daily spend history has one more layer on top: after a scan finishes, the finished
per-day totals are persisted under `~/Library/Application Support/QuotaBar/log-usage-aggregates/`,
keyed by cheap file fingerprints. On the next refresh, unchanged log files are only statted — the
day-by-day spend is read back from that aggregate instead of replaying tens of thousands of parsed
events through pricing again. Any change (append, rewrite, truncate, or a rotated log file), a pricing
update, or simply more than ~36 hours passing recomputes the aggregate through the normal incremental
path.

## When a fetch fails

A failed refresh **never wipes your data**: the last good values stay on screen, and **Customize → Provider Health** shows the error message. The error clears on the next successful refresh.

Repeated scheduled failures with the same message are logged once until the provider recovers; a forced refresh still logs its result so an explicit retry remains visible.

A provider that stops responding altogether is given up on after two minutes. Its spinner stops, the
Provider Health reads "Refresh timed out after 120s", and it is tried again on a later pass — so one
stuck provider can't leave a spinner turning for the rest of the session. The wait is deliberately long:
a healthy provider on a slow network can legitimately take over a minute, and it should be reported as
slow, not as broken.

The last good normalized history is preserved too, so a temporary provider failure—or a successful
limit refresh whose local log scan is temporarily unavailable—does not remove this Mac's previous
contribution from an iCloud-combined spend total. When a provider publishes the readable subset of a
partly unreadable source together with its history warning, the cache fences that subset against the
retained history: days it reports lower (or not at all) keep their retained values, while days it
covers at higher tokens still update. At equal tokens, missing cost, cost completeness, model rows,
unknown models, API estimates, or provenance are kept from the last good history.

A recorded day keeps its total when its source later forgets it, for example after a chat or log
cleanup, or when an export only covers the last 30 days. Every completed scan is compared with the
saved history one day at a time: a higher or equal total takes the new scan, including corrected
prices, and a lower or missing one keeps the saved day with its models and cost. If this Mac's time
zone or the set of accounts sharing a source changes, usage can move between days or cards, so only
saved days older than everything the new scan covers are kept. Switching to a different account still
starts that card over, except for OpenCode and Antigravity, whose history belongs to this Mac.

Rows that have never had data show "No data" rather than made-up numbers.

## Stale data

Because a failed refresh keeps the last good values on screen, those values can persist if refreshes keep failing — so a plan or limit that changed on the provider's side could otherwise keep showing the old figures indefinitely. To make that obvious, a small **"Outdated"** tag appears next to the provider's name once its data is more than a couple of refresh cycles old (about ten minutes); hover it for the precise age ("Last updated 3h ago"). For providers that refresh quota and local usage history separately, the tag and full-refresh cache gate follow the oldest visible data domain so a fresh meter poll cannot hide a stalled history scan, or a fresh history fold hide stale meters. Meter-only refreshes still check quota freshness alone. The tag stays short so it never crowds a long plan name. When you see it, the numbers below are from that earlier time, not live — usually because the provider is failing to refresh (check Provider Health) or the Mac was asleep. A turned-off provider kept on screen by **Show Turned-Off Providers** carries an **Off** tag beside its name instead of a live refresh: its Outdated tag is expected and permanent until you turn it back on. For a provider that is on, it clears when all visible data domains are fresh again.

Router ledger records with an explicit status of zero are canceled or failed transport attempts;
they do not contribute tokens or invalidate measured history. Successful records that omit all
measurements retain a coverage flag without forcing a full rescan. Malformed or half-specified
measurements still prevent publishing an unverified checkpoint.

Queued scans run one at a time, and the next ready job starts as soon as the previous one finishes.
Scans you request run at full speed. Automatic scans and the one-time archive backfill stay paced,
and failed jobs keep their retry delays.
