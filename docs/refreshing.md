# Refreshing & Caching

On launch, QuotaBar shows a small loading icon while it captures shell settings and resolves account
identities. Provider cards and cached usage appear only after that identity scan finishes, so cached
data is never shown under an unverified account. Claude Desktop account discovery reuses one decoded
credential cache across its organizations rather than rereading it for each card.

## When data updates

<<<<<<< HEAD
- Enabled providers refresh once at launch; disabled provider cards are filtered before any provider refresh begins. Live quota meters refresh every minute while the panel is open and every minute on AC or every two minutes on battery / Low Power Mode while it is closed. Their 50-second cache window expires before each scheduled tick, so the minute tick fetches instead of sometimes landing just inside a 60-second cache boundary. Full history folds have a separate cadence: every five minutes while the panel is open, and every fifteen minutes while it is closed (iCloud Sync, when enabled, keeps five). While the panel is closed, frequent quota ticks cover pinned and notification-relevant meters. Every five minutes, the next regular check also covers the other enabled providers. Quota-only requests normally run concurrently, including at launch, so a slow provider does not hold other pinned meters in line; they serialize when memory pressure requires it. History folds run in a tracked background task and never block the meter scheduler. If a meter deadline arrives during a fold, a meter-only refresh may overlap that fold for the same enabled card. An explicit panel-meter Retry uses the same overlap rule, so a slow history pass cannot hold its visible quota retry. Meter requests still serialize against other meter requests and full refreshes, and folds still serialize against other folds. The popover countdown tracks quota-capable batches, not fold-only accounting. Opening the panel runs no provider work: the store presents the snapshot it already holds, and the periodic loop owns freshness.
- Refresh requests that need all providers run in two phases: fetch every enabled provider's live quota meters, then recompute local accounting (spend tiles and history) and merge it with those meters. The same ordering applies to accepted background triggers and midnight rollover. Scheduled history folds follow their own clock. Each due history deadline reruns the local fold even when its prior snapshot is otherwise fresh, while preserving the recovered meters and normal failure backoff. While the panel stays open, one-minute ticks run only the meter phase. A ledger append runs the narrow Codex/OpenCode local-accounting fold, with no quota API rereads and no unrelated history scans. Refresh Now, the CLI, and the local API keep their direct full-refresh behavior.
- While a pass is running, repeated wakes of the same kind coalesce, while distinct causes (ledger changes, provider toggles, and refresh requests) are all retained for the next pass.
- A cached value's freshness also tracks its **meters**: a fold-only pass recomputes spend/history while reusing the meters from the previous quota fetch. Meter-only scopes use a 50-second freshness window, while full/history scopes keep the five-minute window. Providers with no quota meters use the fold timestamp as their freshness stamp. The scheduler moves its deadline after a live quota attempt (or a due no-work tick); an early pass that only hits cache or scans a local-only provider moves neither the deadline nor the footer countdown. Together these prevent equal-deadline cache hits from stretching subscription refreshes to every other minute. The cache checks both history and meter stamps, so recovered meters age on their own clock and the next quota pass re-reads the API instead of cache-hitting on old percentages.
- Local JSONL folds treat an oversized discarded record as an incomplete source. They keep the prior complete history and do not advance the byte checkpoint over data that may contain usage.
- Quota and local-history failures have separate retry windows. A failed quota request does not hold back a local fold, and a local scan failure does not postpone the next live meter request. A visible Retry runs meters first and then folds providers that export local history; both phases retain the same one-dialog Keychain allowance and use the interactive CPU budget. During the second phase, the warning and Retry action stay visible beside a supplementary spinner. If a newer manual action supersedes the meter phase, silent recovery keeps the interactive accounting budget without reopening Keychain. The error remains until the work that failed succeeds. Full-refresh failures share backoff with those component passes. Forced retries keep their requested scope through the provider deadline, so a meter retry does not unexpectedly start a slow full-history scan. Providers whose meter pass already scans history, such as Hermes, are skipped by the separate fold phase. Deferred history retries keep their cache, backoff bypass, and manual Keychain context when a meter pass finishes first; disabling that provider invalidates its queued history request, including a request already handed to the scheduler. A deferred background request resumes as a narrow provider-only batch in its original scope — one skipped provider never re-runs the whole pass it collided with (a scheduled pass that already covered it simply drops the resume instead).
- Background menu-bar ticks pace instrumented local accounting toward 7.5% of one CPU core. The frequent closed-panel ticks cover providers that can put something in the menu bar: those with a starred metric, plus any with a visible bounded metric while quota notifications are on. A provider you've hidden from the strip with **Show in menu bar** is skipped, since nothing it produces can be drawn there — and a provider with nothing starred is never woken just to recompute a value nobody displays. Opening the panel refreshes everything enabled, so a re-shown provider fills in immediately. Explicit full-history reads (Refresh Now, the one-shot CLI, and the local API) use the 25% interactive budget when their accounting work is instrumented. Visible provider retries use that same interactive budget across their meter and history phases. Panel-open and accepted background accounting folds run without pacing. CodexRouter and OpenCode also read a cold compact ledger without pacing to stay inside the provider deadline; persisted summaries make unchanged refreshes skip event bytes. The pacing target averages work over bounded slices, includes CPU from reaped helper processes, and is not an instantaneous hard cap. The repeatable benchmark covers a synthetic CodexRouter scanner/cache path, not every provider.
- Fold-only passes (the scheduled history refresh, closed-panel ledger wakes, and the panel's accounting phase) run in a short-lived **scan worker**: QuotaBar re-launches its own executable with `--scan-worker`, the child folds the requested providers against the same shared disk caches, prints the refreshed snapshots, and exits. A fold's parse working set — the JSON decoding churn of large local logs — therefore settles into the child's memory and dies with the process instead of piling up inside the menu-bar app. One pass folds its whole provider set in a **single child** instead of one child per provider — account discovery, the login-shell capture, silent Keychain metadata queries, and process startup are paid once per pass, not per provider — folding light providers concurrently and heavy local-corpora providers one at a time (their parse working sets never stack in the child either). The child inherits the pass's scope and pacing (closed-panel wakes run paced, panel accounting unpaced). The parent publishes the returned snapshots, so the worker cannot supersede the refresh that launched it. Delegation is transparent when it works and self-healing when it does not: a child that cannot be spawned, times out, or reports a refresh failure surfaces the error like any failed refresh, an inconclusive child answer falls back to the in-process fold, and a provider the child skipped or dropped from its answer folds in-process on its own. `QUOTABAR_DISABLE_SCAN_WORKER=1` turns the worker off and always folds in-process.
=======
- Enabled providers refresh once at launch; disabled provider cards are filtered before any provider refresh begins. Live quota meters refresh every minute while the panel is open and every minute on AC or every two minutes on battery / Low Power Mode while it is closed. Their 50-second cache window expires before each scheduled tick, so the minute tick fetches instead of sometimes landing just inside a 60-second cache boundary. Full history folds have a separate cadence: every five minutes while the panel is open, and every fifteen minutes while it is closed (iCloud Sync, when enabled, keeps five) — opening the panel always launches a fresh two-phase pass, and only cards whose cache has aged out of the five-minute freshness window re-fold. While the panel is closed, that history deadline does not widen the quota pass to every provider; only pinned and notification-relevant meters are requested. Quota-only requests normally run concurrently, including at launch, so a slow provider does not hold other pinned meters in line; they serialize when memory pressure requires it. History folds run in a tracked background task and never block the meter scheduler. If a meter deadline arrives during a fold, a meter-only refresh may overlap that fold for the same enabled card. An explicit panel-meter Retry uses the same overlap rule, so a slow history pass cannot hold its visible quota retry. Meter requests still serialize against other meter requests and full refreshes, and folds still serialize against other folds. The popover countdown tracks quota-capable batches, not fold-only accounting. Opening the panel runs no provider work: the store presents the snapshot it already holds, and the periodic loop owns freshness.
- Refresh requests that need all providers run in two phases: fetch every enabled provider's live quota meters, then recompute local accounting (spend tiles and history) and merge it with those meters. The same ordering applies to panel opens, accepted background triggers, midnight rollover, and the scheduled history refresh (five minutes open, fifteen closed, as above). Each due history deadline reruns the local fold even when its prior snapshot is otherwise fresh, while preserving the recovered meters and normal failure backoff. While the panel stays open, one-minute ticks run only the meter phase. A ledger append runs the narrow Codex/OpenCode local-accounting fold, with no quota API rereads and no unrelated history scans. Refresh Now, the CLI, and the local API keep their direct full-refresh behavior.
- While a pass is running, repeated wakes of the same kind coalesce, while distinct causes (ledger changes, provider toggles, panel opens, and refresh requests) are all retained for the next pass.
- A cached value's freshness also tracks its **meters**: a fold-only pass recomputes spend/history while reusing the meters from the previous quota fetch. Meter-only scopes use a 50-second freshness window, while full/history scopes keep the five-minute window. Providers with no quota meters use the fold timestamp as their freshness stamp. The scheduler moves its deadline after a live quota attempt (or a due no-work tick); an early pass that only hits cache or scans a local-only provider moves neither the deadline nor the footer countdown. Together these prevent equal-deadline cache hits from stretching subscription refreshes to every other minute. Full-refresh cache checks include both history and meter stamps, so recovered meters age on their own clock and the next quota pass re-reads the API instead of cache-hitting on old percentages. Fold-only accounting checks the history stamp alone; otherwise old recovered meters would make every completed fold look stale and restart accounting continuously while the panel is open.
- Local JSONL folds treat an oversized discarded record as an incomplete source. They keep the prior complete history and do not advance the byte checkpoint over data that may contain usage.
- Quota and local-history failures have separate retry windows. A failed quota request does not hold back a local fold, and a local scan failure does not postpone the next live meter request. A visible Retry runs meters first and then folds providers that export local history; both phases retain the same one-dialog Keychain allowance and use the interactive CPU budget. During the second phase, the warning and Retry action stay visible beside a supplementary spinner. If a newer manual action supersedes the meter phase, silent recovery keeps the interactive accounting budget without reopening Keychain. The error remains until the work that failed succeeds. Full-refresh failures share backoff with those component passes. Forced retries keep their requested scope through the provider deadline, so a meter retry does not unexpectedly start a slow full-history scan. Providers whose meter pass already scans history, such as Hermes, are skipped by the separate fold phase. Deferred history retries keep their cache, backoff bypass, and manual Keychain context when a meter pass finishes first; disabling that provider invalidates its queued history request, including a request already handed to the scheduler. A deferred background request resumes as a narrow provider-only batch in its original scope — one skipped provider never re-runs the whole pass it collided with (a scheduled pass that already covered it simply drops the resume instead).
- Background menu-bar ticks pace instrumented local accounting toward 7.5% of one CPU core. A closed-panel tick only refreshes providers that can actually put something in the menu bar: those with a starred metric, plus any with a visible bounded metric while quota notifications are on. A provider you've hidden from the strip with **Show in menu bar** is skipped, since nothing it produces can be drawn there — and a provider with nothing starred is never woken just to recompute a value nobody displays. Opening the panel refreshes everything enabled, so a re-shown provider fills in immediately. Explicit full-history reads (Refresh Now, the one-shot CLI, and the local API) use the 25% interactive budget when their accounting work is instrumented. Visible provider retries use that same interactive budget across their meter and history phases. Panel-open and accepted background accounting folds run without pacing. CodexRouter and OpenCode also read a cold compact ledger without pacing to stay inside the provider deadline; persisted summaries make unchanged refreshes skip event bytes. The pacing target averages work over bounded slices, includes CPU from reaped helper processes, and is not an instantaneous hard cap. The repeatable benchmark covers a synthetic CodexRouter scanner/cache path, not every provider.
- Fold-only passes (the scheduled history refresh, closed-panel ledger wakes, and the panel's accounting phase) run as one **Rust engine batch** inside the app. The batch shares engine-owned scanner, pricing, and accounting caches across the whole provider set, and engine threads keep the work off the main actor. Revision-keyed scanner caches mean unchanged logs are not decoded again; memory-pressure unloads drop those recomputable caches instead of relying on a sacrificial child process. Heavy local corpora are serialized inside the engine while lighter providers can finish concurrently; per-provider failures are returned as error snapshots, and a member missing from the batch answer falls back to its ordinary Rust-backed runtime refresh. Batch results are published through the same cache fencing as any other refresh, so they cannot supersede a newer pass.
>>>>>>> t3/complete-rust-port
- Across a local-midnight rollover, all enabled live meters refresh first and the local fold runs separately, so Today / Yesterday tiles rebuild with the new day without blocking later meter deadlines. History folds also cover the **lifetime** window — the local log corpus in full — so the Usage History screen's Lifetime card stays current; parse and aggregate caches make the deep fold incremental after its first pass, and the 30-day tiles clip the wide result by day key.
- Turning a provider on in Customize schedules all enabled meters promptly and queues its history fold. Turning one off cancels its in-flight refresh; cancellation checks stop later scanner and API stages, and disabled cards are never selected by later passes. Disabling the last Codex card also disarms the CodexRouter file and directory watches, so a turned-off source is not even monitored; enabling a Codex card arms them again. Disabling a Codex card cancels sibling scans that captured its peer-home list. Codex managed-home deduplication walks only enabled peer homes. Claude account ownership metadata is cached across enabled cards; a shared-root candidate is read only through its ownership preamble and first usage row to classify it, then nonmatching usage rows stay out of the enabled card's parser. A CodexRouter ledger wake is ignored when every Codex card is disabled, and OpenCode is not rescanned for that disabled source. If a closed-panel ledger append lands inside the wake cooldown, one trailing wake runs when the cooldown expires so the final append is not stranded.
- OpenCode's combined spend fold also skips Claude, Codex, Hermes, or Muse log sources when that source family is disabled; with multiple Claude or Codex account cards, it folds only enabled Claude scanners and Codex homes. Hermes remains serialized with heavy local work because its meter refresh reads its local database even in a meters-only pass; that local-only scan does not advance the global quota deadline.
- Turning a provider on (yourself in Customize, or automatically by first-launch/new-provider detection) fetches it promptly instead of waiting out the interval — even when the change lands in the middle of a refresh that's already running.
- The Dashboard and Settings footer shows `Next update in Nm`. **Clicking it (or pressing ⌘R while that footer is present)** refreshes immediately, skipping the cache.
- Keychain reads on scheduled/background passes are silent. A user-requested Refresh (including a provider's context-menu Refresh) can show at most one Keychain read dialog across all provider cards. Only one interactive Security query may be in flight at a time. A newer Refresh invalidates an older prompt context and cannot start another interactive query until the synchronous read returns. Sibling reads wait while a claimed query is still in cancellable setup; if that setup ends before Security starts, a sibling can use the returned prompt budget. Once the read begins, the budget stays spent. If a prompt is cancelled, QuotaBar suppresses duplicate reads for the rest of that action; a successful grant clears the per-item block, and concurrent reads of that same item retry silently after the granted read returns. A manual Claude Desktop read that joins a silent background load can retry that failed result under the manual action's existing prompt budget. Repeated Keychain refusal and Security status logs are suppressed per item until a successful or missing-item result. Other persistent Security read failures are retried after 15 minutes on background passes; a new manual Refresh bypasses the delay, while follow-up phases of the same action reuse the failed-read result. Credential writes also forbid authentication UI; if a rotated-token write requires interaction, QuotaBar returns a typed Keychain access error rather than prompting during persistence.
- Catalog reloads always start a replacement scheduler with background permissions, even when a reload is triggered during **Refresh Now**. QuotaBar cancels the retired catalog's in-flight provider work before replacement, preventing an old manual Keychain grant from reaching background work or duplicate requests from running beside the new catalog.
- If a newer manual Refresh supersedes a provider while it is loading credentials, QuotaBar discards that load before trying fallback credentials or publishing its stale result.
- Canceling a provider load or starting a newer manual Refresh invalidates the LocalAuthentication context attached to an active Keychain read. Security.framework's `SecItemCopyMatching` call is synchronous, so macOS does not guarantee when the call returns or the prompt disappears after invalidation. QuotaBar keeps the interactive-query slot occupied until the call returns.
- The one-shot `quotabar` command reuses this same persisted cache for five minutes, refreshes missing or stale entries without starting the app, and exits. Its account identity scan runs off the main actor along with provider credential loads. `quotabar --force` runs the same forced provider refresh as ⌘R regardless of cache age.

## Background refresh without opening the menu

Ask the running app to refresh local Codex and OpenCode accounting with this local notification:

```sh
swift -e 'import Foundation; DistributedNotificationCenter().postNotificationName(Notification.Name("com.quotabar.refresh"), object: nil, deliverImmediately: true)'
```

Bursts collapse into one request, and accepted requests are at least 15 seconds apart. The pass runs
with the panel closed and keeps the normal cache and failure backoff. Codex and OpenCode snapshots
are invalidated so their accounting actually runs; that can also call their provider APIs. Other
providers refresh only when their normal cache is stale. `notifyutil` uses a different notification
channel and does not trigger this path.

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

Lightweight provider refreshes remain active while the panel is closed so the menu-bar strip stays
current. They honor the snapshot cache and failure backoff, normally fetch pinned provider meters
concurrently (serializing under memory pressure), and coalesce menu-bar image updates when several
accounts publish state together. Notification and telemetry evaluation runs right after a refresh
pass lands (so meters are fresh when pace alerts are judged) and, between passes, at a bounded
30-second cadence — not on every wake of the periodic loop, so pace alerts and the once-a-day
analytics beat stay timely while idle ticks stay free. (When all notification triggers are off,
metric resolution is skipped entirely, with just the deduplication state pruned.) Cache eviction,
HTTP-cache clearing, and allocator free-page relief likewise run after an actual refresh pass, not on
a no-work wake; OS memory pressure and panel closing still release caches immediately.

## Caching

Snapshots are cached on disk and load instantly at launch, so you see your last-known values immediately instead of placeholders — even before the first fetch finishes.

Claude and Codex cache entries also remember which account produced them. If you swap the account
signed in at the provider's default home between launches, the previous account's cached values are
discarded at the next launch (the card starts empty and fills on its first fetch) instead of briefly
showing the old account's limits and plan under the new login. OpenCode fingerprints its complete Go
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
leave the cache as the history window advances, and identities unused for 35 days are removed. App writes
are debounced until after refresh; the one-shot CLI drains pending writes before it exits. Freebuff
Desktop's per-database derived turn cache keeps a disk mirror in the same directory, validated against
each database's revision before use, so a fresh process — a cold process, or this app after a
memory-pressure unload — reloads derived turns instead of re-reading sqlite and re-parsing receipts.
Antigravity does the same for each conversation database: parsed generation events plus the priced
daily aggregate are mirrored to disk and validated against the database's file stamps, so a fresh
process skips the SQLite read and protobuf decode entirely, and an appended database verifies its
cached prefix and folds only the new rows.

QuotaBar keeps the capped native Codex session tail and Claude append cache warm between scans so
appends do not reparse unchanged history. The larger CodexRouter index stays warm while the panel is
open. When the process crosses its memory budget or macOS reports memory pressure, QuotaBar saves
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

A failed refresh **never wipes your data**: the last good values stay on screen, and a small warning triangle appears next to the provider's name — hover it for the error message (e.g. "Not logged in"). The error clears on the next successful refresh.

Repeated scheduled failures with the same message are logged once until the provider recovers; a forced refresh still logs its result so an explicit retry remains visible.

A provider that stops responding altogether is given up on after two minutes. Its spinner stops, the
warning triangle reads "Refresh timed out after 120s", and it is tried again on a later pass — so one
stuck provider can't leave a spinner turning for the rest of the session. The wait is deliberately long:
a healthy provider on a slow network can legitimately take over a minute, and it should be reported as
slow, not as broken.

The last good normalized history is preserved too, so a temporary provider failure—or a successful
limit refresh whose local log scan is temporarily unavailable—does not remove this Mac's previous
contribution from an iCloud-combined spend total.

Rows that have never had data show "No data" rather than made-up numbers.

## Stale data

Because a failed refresh keeps the last good values on screen, those values can persist if refreshes keep failing — so a plan or limit that changed on the provider's side could otherwise keep showing the old figures indefinitely. To make that obvious, a small **"Outdated"** tag appears next to the provider's name once its data is more than a couple of refresh cycles old (about ten minutes); hover it for the precise age ("Last updated 3h ago"). For providers that refresh quota and local usage history separately, the tag and full-refresh cache gate follow the oldest visible data domain so a fresh meter poll cannot hide a stalled history scan, or a fresh history fold hide stale meters. Meter-only refreshes still check quota freshness alone. The tag stays short so it never crowds a long plan name. When you see it, the numbers below are from that earlier time, not live — usually because the provider is failing to refresh (check the warning triangle) or the Mac was asleep. It clears when all visible data domains are fresh again.

Router ledger records with an explicit status of zero are canceled or failed transport attempts;
they do not contribute tokens or invalidate measured history. Successful records that omit all
measurements retain a coverage flag without forcing a full rescan. Malformed or half-specified
measurements still prevent publishing an unverified checkpoint.
