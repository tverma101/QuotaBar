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
Each case runs twice to cover a fresh scan and its cached result. Live scanners continue using
the user's local calendar, including its daylight-saving rules; fixed offsets do not model DST.

Run the shared cases from the repository root:

    cargo test --locked --manifest-path Rust/Cargo.toml -p quotabar-engine --lib shared_day_zone_fixtures

The ordinary engine suite runs these cases in macOS, Windows, and Linux CI. Changes under
fixtures/providers also select those CI jobs. The Windows bridge/plugin comparison command is:

    cargo test --locked --manifest-path windows/Cargo.toml -p quotabar-core --test engine_bridge_fixture

When changing expected output, derive the new values from the SQL inputs and documented counting
rules, review the change, then run both commands. Do not copy actual output into the expected
files without checking its meaning. Additional malformed, rotated, truncated, and DST cases
remain part of the shared fixture work tracked in issue 343.
