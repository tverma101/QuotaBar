# Hermes Fixtures

These inputs are synthetic. They contain no account data or usable credentials.

The state.sql file creates the database used by the shared engine and the retained Windows
plugin comparison. The expected.json file contains hand-checked Windows presentation output
at 2026-07-15T11:30:00Z. Its noon session dates are stable from UTC minus 11 through UTC plus 12;
it does not prove behavior near local midnight.

The day-zone-cases.json file checks explicit day zones independently of the machine running
the test. It selects only the today session from state.sql, recorded at 2026-07-15T11:20:00Z.
Its 1,000 input, 200 output, 8,000 cache-read, and 100 cache-write tokens total 9,300 tokens and
$0.50. The 50 reasoning tokens are already included in output and must not be added again.
The expected dates cover UTC, both sides of the date boundary, and half-hour offsets.
Each case runs twice to cover a fresh scan and a repeated read. Live scanners continue using
the user's local calendar, including its daylight-saving rules; fixed offsets do not model DST.

Run the shared cases from the repository root:

    cargo test --locked --manifest-path Rust/Cargo.toml -p quotabar-engine --lib shared_day_zone_fixtures

The ordinary engine suite runs these cases in macOS, Windows, and Linux CI. Changes under
fixtures/providers also select those CI jobs. The Windows bridge/plugin comparison command is:

    cargo test --locked --manifest-path windows/Cargo.toml -p quotabar-core --test engine_bridge_fixture

When changing expected output, derive the new values from the SQL inputs and documented counting
rules, review the change, then run both commands. Do not copy actual output into the expected
files without checking its meaning.

## Database Changes And Clock Boundaries

The adversarial-cases.json file replays nine portable sequences against one scanner per sequence.
Every step runs twice, checking changed data and then a repeated read. Each starts
with only the today session from state.sql. The adversarial-expected.json file supplies exact
period, daily, model, error, cost-completeness and partial-session facts. No pricing feed, network,
real credentials or user history is used.

- Replacement and in-place rewrite preserve file size and modification time. Changing input
  from 1,000 to 2,000 makes 10,300 tokens; changing the recorded cost makes $0.75. These cases
  must invalidate the old 9,300-token, $0.50 cache.
- Corruption preserves size and modification time too. Truncation, removal and subsequent valid
  restoration check that errors never publish old history and recovery needs no restart.
- An older row inserted after the newer row adds 600 tokens and $0.25 on July 14, making the
  week and month 9,900 tokens and $0.75. Today stays 9,300 and $0.50. An OpenCode-billed row
  contributes neither tokens nor dollars to Hermes.
- Negative, fractional, text and excessive counts, negative cost, malformed/future timestamps
  and malformed model accounting must fail as unreadable data. Restoration must recover.
- An active session with no recorded cost retains 9,300 measured tokens, absent dollar amounts,
  incomplete daily cost and partial flags on the day, periods and model.
- Midnight clears Today while retaining the week, month and daily history. Moving the clock
  back invalidates the cache. Cancellation publishes no history, and a later refresh succeeds.
- Deleting every session produces empty history and empty periods, rather than old cached totals.

Two additional Unix cases run in a child process with an explicit POSIX daylight-saving rule.
They cover a 23-hour spring day, both occurrences of the repeated fall hour, the following
midnight and clock rollback. Their three rows measure 10, 20 and 30 tokens, with exactly
representable costs $0.125, $0.25 and $0.50. The transition day contains 50 tokens and $0.75;
the preceding day has 10 tokens and $0.125. March's week/month include all 60 tokens and $0.875.
November's month excludes the October 31 row, while the week still includes it. Each following
Monday starts a new day and week.

The child uses Command::env and must emit a completion marker; the parent environment and
machine time zone stay untouched. Windows runs the nine portable sequences and the earlier
fixed-offset cases. These do not certify native Windows DST behavior. The existing retained
plugin comparison above remains a separate baseline; the new adversarial facts are canonical
engine expectations, not a claim of legacy parity for every case.

Run the additional engine and Windows history-adapter checks from the repository root:

    cargo test --locked --manifest-path Rust/Cargo.toml -p quotabar-engine --lib hermes::fixture_support
    cargo test --locked --manifest-path windows/Cargo.toml -p quotabar-core --lib hermes_fixtures_tests

The Windows check reuses the same corpus and checks raw daily totals, cost-completeness,
partial/saturation flags, empty/error history suppression and friendly error output. Native
engine tests also check preserved-mtime rewrites of the database, WAL and rollback journal.
Recent metadata is deliberately ineligible for caching for two seconds: consecutive writes can
share one filesystem timestamp tick. Eligibility is captured with the stamp, so an old cached
result cannot become reusable merely as time passes. A newly eligible stamp forces a fresh read.
Pure clock-controlled tests cover this rule; one credential-cache integration test waits for
settled metadata to check a real cache hit before a new write invalidates it.
Concurrent-writer tests commit between the first period total and its model query. All period,
model and daily facts must still use the original snapshot; the next scan must show the new facts.
Rollback-mode tests check that the writer cannot commit until the scan releases its read lock,
including when the scan is cancelled. An initially sidecarless WAL test also checks that a writer
cannot checkpoint newer pages over an active read snapshot. These tests use explicit query
boundaries and SQLite lock results, with no timing sleeps. Native Windows DST remains separate
fixture work in issue 343.
