# Memory and SSD audit (macOS)

This audit looked for RAM and disk growth in QuotaBar without replacing or restarting the installed
app. Measurements were read-only on one macOS arm64 machine, using `footprint`, `heap`, `vmmap`,
`leaks`, `ps`, `sqlite3` PRAGMAs, and file listings. The installed app data and caches were not
modified during the audit. The changes below are verified by the repository tests; they have not
been run inside an installed app.

## Findings

- **Installed app memory.** After about 8h39m of uptime (version 0.7.0-dev), `phys_footprint` was
  187 MB with a 350 MB peak, while RSS was 82 MB. `Malloc Small` held 163 MB dirty (28 MB resident,
  132 MB swapped) across about 420,000 allocations. `leaks` reported 1,323 leaks totaling 42,320
  bytes, almost all tiny system objects, so the footprint is retained live state and allocator
  fragmentation rather than a large object leak.
- **Retained Token Speed chart data.** The live heap held eight
  `GenerationSpeedReading.Point` arrays totaling 10.2 MB. The shared `GenerationSpeedStore` kept the
  whole last report, including per-response chart points, after the panel closed.
- **Scan cache and WAL.** The app data directory held 336 MB: 204 MB in the Swift
  `log-scan-cache` and 126 MB in `engine-cache`. The Rust scan cache (79 MB database plus a 43 MB
  WAL) had 5,766 file rows in 372 partitions (~23.4 MB encoded) and 113 result rows (~26 MB raw).
  Nothing pruned unused rows, and `journal_size_limit` was unset, so the WAL grew with the lifetime
  of the long-lived connection.
- **Test cache pollution.** 471 one-row partitions in the production cache pointed at deleted
  `/private/var/folders/.../.tmp*/claude/projects/log.jsonl` fixtures. Rust unit tests that scanned
  temporary homes resolved `ScanStore::shared()` to the real app cache.
- **Repeated writes and copies.** Storing an unchanged folded result rewrote its multi-megabyte
  row. Warm partition loads materialized every encoded blob before decoding any row. The JSONL
  reader always zeroed a 256 KiB buffer per file read. The Capy Chromium reader copied each
  LevelDB file twice (up to ~2.7 MB per file, 36 MB of database files). `LogFile.append` issued a
  second `fstat` after every write even though the next append re-stats before its rotation check.

## Changes

- **Bounded scan cache** (`Rust/quotabar-engine/src/scan/store.rs`,
  `scan/store_maintenance.rs`): SQLite now sets `wal_autocheckpoint = 4000` and
  `journal_size_limit = 4 MiB`. A daily maintenance pass, checked before store operations as well
  as on open, truncates the WAL, removes partitions and results unused for 35 days (matching the
  Swift JSONL cache retention), and runs `VACUUM` only when pruning freed at least 8 MiB and a
  quarter of the file. Last use is kept in a small `scan_usage` table and refreshed at most once a
  day, so keeping a cache alive never reads or rewrites its large rows. Entries from older builds
  start their 35 days at the first maintenance pass, so existing warm caches are kept.
- **Streaming warm load** (`scan/store.rs`, `scan/incremental.rs`): a partition is visited row by
  row, so encoded blobs are freed before the next row is decoded instead of coexisting with the
  whole decoded partition.
- **Smaller transient buffers** (`scan/reader.rs`, `sqlite.rs`): read chunks are sized to the bytes
  requested, and `query_text` trims trailing whitespace in place without copying the result.
- **Test isolation** (`scan/store.rs`): `ScanStore::shared()` uses a per-process temporary database
  under `#[cfg(test)]`, and removes stale test caches older than a day.
- **Token Speed trim** (`GenerationSpeedStore`, `GenerationSpeedReport`, `AppContainer`): closing the
  panel cancels an in-flight read-ahead and prevents its result from being published. A synchronous
  local scan already underway may finish. While the panel is closed, chart points are dropped
  from a report older than the ten-minute read-ahead limit.
  The next popover open reads such a report again anyway, so the trim never causes an extra scan.
  Totals and model rows stay.
- **Bounded shared ZCode cache** (`Rust/quotabar-engine/src/providers/zai/zcode.rs`): the scanner
  keeps one in-memory record and one JSON cache file capped at 64 MiB. It writes the file only
  after a stable source change, coalesces frequent changes to at most one disk write every five
  minutes while memory stays current, never persists recently changed or incomplete reads, and
  removes temporary files when an atomic write fails. The Windows Z.ai plugin adapter uses the
  same cache as engine opt-in, so the two paths do not create separate cache copies.
- **Fewer system calls** (`LogFile.append`): the post-write `fstat` is removed.

## Verification

- `cargo test --release --manifest-path Rust/quotabar-engine/Cargo.toml --tests` covers
  WAL pragmas, retention pruning, once-a-day use stamps, no-op commits, long-lived connection
  maintenance, databases without usage records, streaming loads, and a seeded >8 MiB cache that shrinks under
  `VACUUM` with its WAL truncated. Integration targets pass; the three opt-in measurement tests
  stay ignored as before.
- `swift test -j 2 --disable-index-store --filter 'GenerationSpeedStoreTests|LogFileTests'`
  covers the Token Speed trim and read-ahead behavior and log rotation.
- ZCode cache tests cover no writes on memory or disk hits, coalesced writes for frequent source
  changes, no writes for recent or unstable sources, and schema invalidation. Atomic-write tests
  cover temp-file cleanup on failure.
- Not run: an installed-app run, memory measurements after a long session, or `malloc_history`
  attribution of the dirty allocator pages.

## Remaining opportunities

- The 163 MB dirty `Malloc Small` footprint was not attributed to particular call sites. A debug
  build with Instruments or `malloc_history` after a long refresh cycle is needed before changing
  more app-side caches; SwiftUI/AppKit state and retained model arrays are the largest measured
  groups.
- The Swift `log-scan-cache` (204 MB) still has many aggregate files, identities, and lock files.
  Active Swift providers still use it, so pruning it needs its own retention check rather than a
  blind delete.
- The Rust engine keeps parsed Token Speed samples and pricing catalogs warm on purpose; they are
  released under memory pressure. Trimming the Token Speed cache on panel close would trade memory
  for slower reopens and needs a measurement first.
