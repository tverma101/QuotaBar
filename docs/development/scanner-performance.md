# Faster Local Accounting Scans

The performance target is a 4.5× reduction in median worker-tree CPU on the selected macOS workloads.
The workloads cover a cold Claude and Codex scan, a warm scan in a fresh worker, and a small append to
an established corpus. Report each workload separately, including wall time, bytes read and written,
peak memory, and accounting results. The target is a benchmark goal. The measurements below cover
specific operations and fixtures.

## Production Path

The app schedules local accounting and publishes the resulting snapshots. It batches provider folds
in a short-lived scan worker so process exit reclaims temporary memory. The worker calls the same
provider runtimes used for in-process refreshes. Most providers fold history in the Rust engine.
Standalone Muse and Freebuff still have Swift accounting paths. See the [Rust engine](rust-core.md)
and [refresh behavior](../refreshing.md) for the current entry points.

The Rust incremental scanner reuses the parsed prefix of an appended JSONL file. Some warm scans
still decode the durable parsed records before checking the aggregate cache. One small append can
also clone, encode and rewrite a whole file's parsed records, then re-aggregate the full history.
These costs grow with retained history even when raw transcript reads are already incremental.

The app and worker share a CPU allowance. Measure work removed under the same allowance. Compare
ungoverned, interactive and scheduled runs separately. Increasing worker parallelism does not
increase the scheduled CPU allowance.

## Shipped Local Refresh Work

Between four-hour history sweeps, `LocalHistoryChangeSchedule` uses stat-only probes to decide which
providers need a narrow fold. Watched sources include OpenCode databases, Claude trees (including
nested subagent logs, Cowork sandboxes, and user-selected history folders), Codex session and
archived trees, router homes, FCC's proxy SQLite database, Antigravity conversations, Grok sessions,
Hermes's state database, pi sessions, the OpenCode Muse bridge, Z.ai's SQLite/LevelDB stores, and
Cursor meters. Recursive probes cache directory mtimes plus the newest active file per directory
and a small global active set, so new files, nested subdirectories, and appends to concurrently
active files are detected without reading logs. Changes to Claude, Codex, Hermes, pi, or the OpenCode
Muse bridge also queue enabled OpenCode cards because OpenCode folds those sources. The probes, the scan-queue file work, and Devin's session checks run on background actors, not the
main thread, so a large history tree does not block the main thread. The refresh loop awaits a
probe result before it starts a due pass.

Warm folds reuse persisted compact results or incremental state. Claude gateway folds, Muse,
Antigravity, Codex sessions/router scans, and Devin's session database (binary cache with automatic
legacy-JSON migration) all avoid full decoding while their source revisions and fold inputs match.
The shared Rust scan cache caps its SQLite WAL at 4 MiB after checkpoints, prunes entries unused for
35 days once per day, and streams partition rows during a warm load instead of materializing all
encoded blobs first. The [memory and SSD audit](memory-ssd-audit.md) records the measured cache
sizes and the remaining opportunities.
OpenCode v2 SQLite sessions keep a frozen prefix plus a bounded tail, verified by row counts, rowids,
file identity, and `time_updated`/`time_created` aggregates; only changed tail rows are decoded.
Cursor's usage CSV parser streams records instead of materializing the whole file. Windows local
usage scanners share window-filtering and file-fingerprinting helpers. The normal scan path
fingerprints each in-window log file once and builds the scan-result key from those values, then
reuses the same fingerprint for the per-file parse cache, so the fingerprint pass no longer opens
and samples each file twice before parsing. OpenCode rechecks fingerprints when it verifies fresh
SQLite sources after a completed scan. Local non-release
builds and ordinary CI skip fat LTO for parallel incremental codegen; shipping builds and the
benchmark scripts use the LTO profile.

## Design

1. **Validate before loading parsed records.** Discover the eligible sources once for the requested
   accounts. Use complete source revisions, including relevant SQLite sidecars, to check a durable
   aggregate before decoding parsed records. The check must cover ownership, effective source set,
   parser version, date range, local calendar, pricing and the most recent contributing timestamp.
   If discovery is incomplete, the clock moves back, or any dependency cannot be checked cheaply,
   use the existing validated scan path. A removed or replaced source invalidates the result.
2. **Keep append work proportional to the change.** Reuse the existing ScanStore and scanner. Keep
   progress at the last complete line with the parser state and the prefix verification required by
   that provider. Benchmark persisting bounded appended segments so a short write does not
   re-encode an entire transcript. A corrupt segment, truncation or incompatible parser version
   must trigger the existing recovery path. Preserve all-or-nothing publication where the provider
   requires it, even when parsed progress is safely saved between attempts.
3. **Reduce repeat aggregation without changing accounting.** Reuse completed aggregates with
   exact dependency checks. When an append changes a result, incremental aggregation is safe only
   where retained request identities and reconciliation rules can prove which rows replace or add
   usage. Otherwise refold the verified records. Measure local date and pricing lookup reuse with
   event-time rates, service tiers and context thresholds included in the comparison.
4. **Keep one implementation per proven source contract.** Share the reader, checkpoint and pricing
   engine where behavior matches. Keep provider-specific attribution, source precedence and
   reconciliation in their adapters. Change cold parsers or move a Swift-only source only after a
   measured bottleneck and parity fixtures justify it.

Apply these changes first to one normal macOS worker path. Claude's durable aggregate is a starting
point for checking a complete cached result before loading parsed records. OpenCode's SQLite
history is a separate pilot for changed-source work. Expand a proven change to comparable providers
after its recovery and accounting tests pass.

## Unknown and Incomplete Usage

| Evidence | Required result |
| --- | --- |
| Measured tokens and a known applicable rate | Keep the measured tokens and the priced amount with its existing provenance. |
| Measured tokens and no applicable rate | Keep the tokens and unknown model identifier. Mark cost incomplete and preserve any qualified priced subtotal. |
| Missing or inconsistent counters | Keep the measurements that can be justified. Distinguish the incomplete result from a measured zero. |
| Ambiguous account, duplicate identity or unreliable date | Follow the provider's attribution and deduplication rules. Avoid guessing an account, date or extra usage. |
| Corrupt, interrupted or unreadable source | Retain the last verified result where available and propagate the existing freshness or incompleteness indication. |

Pricing changes should invalidate derived spend without reopening an unchanged transcript when its
verified measurements are available. Cache recovery and storage migrations must preserve these
distinctions for the app and CLI.

Freebuff hosted history is stored per run in an app-owned SQLite store
(`FreebuffHostedReceiptStore`), replacing the JSON cache whose 10,000-run and 8 MiB ceilings
froze every later pass once crossed. Each run's original time, receipt and retry state are kept
exactly — no compaction or folding of older runs — and each finished chat is persisted as soon as
it is read, so history is never rewritten wholesale on a fetch. Receipts are keyed by
(account, run), which keeps exact account-scoped deduplication with Desktop copies (including
the placeholder local-wins rule) unchanged from the JSON cache. A monotonic scan generation is
allocated before any network fetch and stamps every write, so a stale overlapping pass cannot
overwrite or delete a newer pass's copy of the same run, while disjoint runs commute. Excluding
or expiring a run deletes its row, so fencing the row alone would let a late stale pass resurrect
it; exclusions and prunes therefore leave a durable per-account tombstone at their generation,
and a write only lands when no newer tombstone exists for that run. Tombstones are collected once
they fall more than 1,000 generations behind the newest allocation (the generation-ledger
horizon), which bounds the table to recent exclusions and prunes. Reads are keyset-paged (500 rows
at a time) so no single query materializes the whole history, and each page is a separate
connection, so receipt paging is bracketed by a per-account revision that every `fb_runs` write
transaction bumps in the same commit: a mismatch discards the torn snapshot and retries, up to four
attempts, after which the read fails as temporarily unavailable rather than publishing rows mixed
across commits; the provider merge retains the previous complete history. Previous-run lookups for
a changed chat are one indexed query per 500 candidate runs, not one store open per run. The legacy
JSON cache migrates into the store once, in a single transaction, and stays on disk as the
last-good fallback when the store cannot be opened; a failed migration leaves the JSON untouched
and the next pass refetches. The remaining bound is downstream, not storage: a refresh still
returns every receipt to the Desktop fold, so folding memory grows with retained history even
though the store itself has no count or size ceiling (expiry is still the ten-year window).

## Verification

Use synthetic homes, databases and accounts so benchmarks cannot touch the installed app's cache or
call providers. Pin the fixture, commit, hardware, build profile and pacing mode. Run baseline and
candidate serially on the same machine and interleave at least seven runs. Record the median and
the slow tail. Keep the in-process comparison as a diagnostic and include a fresh worker sharing
the saved cache for the production comparison.

| Workload | Expected evidence |
| --- | --- |
| Cold corpus and fresh worker with saved cache | Exact totals and completeness match. The warm worker avoids source bytes and parsed checkpoint decoding where the aggregate is valid. |
| Warm same process and one-row or small batch append | Preserve exact totals. Measure raw reads, checkpoint writes, ordered reconciliation and peak RSS separately. |
| Rotation, truncation, edit and stale file identity | Rebuild the affected scope or retain qualified last good when verification fails. |
| Partial tail, cancellation, malformed row and corrupt cache | Confirm durable progress can resume without duplicate tokens and without publishing incomplete data as complete. |
| Unpriced model, missing tokens, account change, time-zone change and clock rollback | Check exact account, day and model totals and all completeness flags before and after. |

Do not trade away correctness, bounded memory or responsiveness to meet the throughput target.
Keep cold measurements visible even if warm and append cases improve much more. One confirmed
operation win is the Freebuff Desktop fingerprint over unchanged accounting rows after a WAL
revision change. On a synthetic 205,000-row fixture, it returned 259 bytes in 196–211 ms, compared
with 56,537,781 bytes in 670–749 ms for the full projection and hash. Changed accounting rows
still need the full read, and this measurement does not represent the entire refresh pipeline.

The Claude warm-restart checkpoint check has a separate offline benchmark. Run it with
`QUOTABAR_BENCH_CLAUDE_ONLY=1 bash script/measure_backend_efficiency.sh`. On a synthetic
200,000-row, 20-file corpus, total bytes allocated per unchanged warm scan fell from 68,608,349
to 119,831. The candidate's seven-run median was 6.02 ms. Earlier baseline medians were
17.9–23.3 ms under a different background load, so use interleaved runs for a wall-time comparison.
Both versions counted 25,620,000 tokens, including 1,320,000 from the unpriced model. Cold and
append scans allocate roughly 755 MB and 201 MB respectively. Those workloads need separate
improvements to reach the 4.5× target.
