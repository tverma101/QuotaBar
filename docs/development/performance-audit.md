# Performance audit (T3 Code lessons)

This pass studied T3 Code's performance practice and audited QuotaBar's hot paths against it. T3
Code keeps blocking work off its event loop, writes logs asynchronously on a serial queue with
rotation, projects each live event once for all subscribers, bounds payloads, and compares changes
with same-machine A/B runs and soak tests. This audit applied the first two rules to the macOS
refresh loop and log sink. It did not record before/after timings; treat the changes as removing
blocking work from the main actor, not as a measured speedup.

## What changed

| Hot path | Before | After |
| --- | --- | --- |
| Local-history change probes (`LocalHistoryChangeSchedule`) | The refresh loop ran stat and directory probes synchronously on the main actor: every quota tick checked tracked directories and active files, and every five minutes it walked watched history trees in full. | A `LocalHistoryChangeProbe` actor owns the schedule. The loop captures its inputs and awaits the probe off the main actor. Probe caching and intervals are unchanged. See [scanner-performance.md](scanner-performance.md). |
| Devin history schedule (`DevinHistoryRefreshSchedule`) | The same loop statted the session database, WAL, sessions directory, and active transcript synchronously on the main actor, with periodic directory discovery. | A `DevinHistoryRefreshProbe` actor owns the schedule; the loop awaits its result. |
| Scan queue (`HistoryScanQueue`) | Reading the scan mode, checking the archive backfill, claiming jobs, and finishing jobs all touched queue files (including JSON decode and the cross-process lock) on the main actor every wake. | A `HistoryScanQueueWorker` actor runs those queue operations off the main actor. |
| File log sink (`LogFile`) | Every log line took a lock and ran `fstat`, write, and possible rotation on the caller's thread, including the main actor and the Rust log callback. `open()` also ran the launch trim synchronously. | The shared sink queues open, appends, and rotation on a serial utility queue so lines stay ordered and callers never wait on the disk. The app flushes at termination; the CLI and one-shot app modes flush before exit. See [logging.md](logging.md). Tests and explicit sinks keep synchronous writes. |
| Log bursts (`LogFile`) | The asynchronous sink still took one `fstat` and one write per line, so a debug-level burst cost one syscall pair per line. | Queued lines collect in a buffer owned by the serial queue. A burst that fits under the cap is written with one `fstat` and one write; a burst that crosses the cap falls back to the single-line path so rotation stays byte-for-byte the same. |
| Local usage API (`LocalUsageServer`) | `LocalUsageAPI.respond` built and encoded the JSON response on the main actor when a loopback request arrived. | The main actor now captures the Sendable request state and checks access; response building and JSON encoding run on a detached task, and delivery returns to the main actor. The head timeout marks the received head and cancels its timer once the full request head is parsed, so a slow JSON encode cannot lose the response. |

## What the audit found already healthy

- **Menu-bar strip:** renders are memoized on content and style, return the same `NSImage`
  instance so unchanged images are not re-applied, and bursty snapshot publishes collapse into
  one delayed render. A minute-boundary tick exists only while a countdown is pinned.
- **Change watchers:** FSEvents and ledger watchers watch enabled sources only and coalesce
  triggers into bounded intervals; hidden panels back off.
- **Snapshot cache:** an in-memory mirror plus raw-byte comparison avoids decoding the whole
  provider blob on every read, and cross-process write fencing keeps the app and CLI consistent.
- **Derived UI state:** dashboard rows, staleness, total spend, History timelines, and spend
  window results are computed once per revision and reused across hover and scroll renders.
- **Rust scanners:** incremental checkpoints, streaming warm loads, and bounded scan-cache WAL
  and retention follow the measure-first rules in [scanner-performance.md](scanner-performance.md)
  and [memory-ssd-audit.md](memory-ssd-audit.md).

## Remaining opportunities (measure first)

- Re-encoding the full provider snapshot blob once per changed provider during a batch. Compare
  incremental per-provider encoding with the current memoized whole-blob write on a synthetic large
  history before changing it.
- The refresh loop still calls `PowerSourceInfo.isOnBattery` (an IOKit query) and reads settings
  flags per wake; cache them per tick if a profile shows them.
- Awaiting the local-history probe delays a due pass until the probe answers. If large trees make
  that visible, start the probe in parallel with the meter pass and apply its result next wake.
- Each provider completion in a multi-provider batch calls `rebuildRenderedSnapshots()` on the main
  actor (rendered snapshots, total spend, and widget data maps), so an 11-provider batch repeats
  that work 11 times. Coalescing it changes when partial results publish; measure it first.
- Cold and small-append Rust scan allocation (the scanner target still calls out cold and append
  scans in [scanner-performance.md](scanner-performance.md)).

Use `script/measure_backend_efficiency.sh` for backend changes. Compare refs on the same machine,
interleave runs, and report the median and slow tail, not isolated single runs.
