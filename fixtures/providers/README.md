# Provider fixtures

Shared provider fixtures prove that the Rust engine gives the same usage facts on every platform and
pin the shared providers that replaced Windows plugins and scanners. Every file here is synthetic. Do
not add credentials, tokens, personal paths, or real user history.

## Layout

```text
fixtures/providers/
  README.md
  <provider>/
    fixture.json              # base case
    state.sql                 # base case input (or another input named by the manifest)
    expected.json             # golden PluginOutput for the base case
    legacy.expected.json      # optional legacy Windows plugin output (information only)
    legacy-diff.json          # required with legacyExpected; approved differences and which side is right
    cases/
      <case>/
        fixture.json          # adversarial or edge case
        input files as named by the manifest
        expected.json
```

`fixture.json` has this schema (`schemaVersion: 1`):

| Field | Meaning |
| --- | --- |
| `provider` | Engine and fixture directory ID, e.g. `hermes`. |
| `displayName` | Name passed to the bridge output adapter. |
| `description` | One or two sentences about the case. |
| `categories` | One or more labels: `happy-path`, `missing`, `corrupt`, `truncated`, `malformed`, `timestamp-boundary`, `rotation`, `empty`. |
| `now` | Fixed Unix time in seconds used as the refresh clock. |
| `homeEnv` | Environment variable the test points at the temporary fixture home (for Hermes, `HERMES_HOME`). |
| `inputs` | Ordered setup steps. Each `target` is relative to the temporary home and may not escape it. |
| `expected` | Golden `PluginOutput` JSON, relative to the manifest. |
| `legacyExpected` | Optional saved output from the legacy Windows plugin, with `iconUrl` set to `<icon>`. |
| `legacyDifferences` | Required with `legacyExpected`; lists each presentation difference and says which side is right. |

Input kinds:

- `sqlite-sql`: create a SQLite database at `target` from inline `sql` or a `source` file beside the manifest.
- `write-text`: write `text` to `target`.
- `truncate`: cut `target` to `bytes` bytes.
- `remove`: delete `target`.

The bridge adapter ignores the icon bytes when comparing (`iconUrl` is always `icon.svg` in the engine
golden), so provider icon updates do not churn semantic goldens. Output JSON is compared exactly: objects,
array order, labels, values, model rows, chart points, and error badges must match. Optional metadata that
is absent from the legacy plugin is still part of the engine golden.

## Fixed inputs

- Clock: the manifest's `now` (seconds since the Unix epoch). No test reads the wall clock.
- Time zone: golden cases use midday UTC timestamps that fall on the same local calendar day from UTC-11
  through UTC+12, so CI machines in different zones agree.
- Pricing: fixtures use recorded `estimated_cost_usd` values or fixed model totals. Tests never fetch a
  pricing feed or call a provider API.
- Credentials: none. Provider credential cases will use fake tokens and mocked transports.

## Adversarial coverage

Every shared provider has a base `fixture.json` case for missing history or credentials (all 11
providers: antigravity, claude, codex, copilot, cursor, devin, grok, hermes, opencode-go, openrouter,
zai). The fixture harness runs each case with a deterministic test host and an isolated temporary home,
clears provider environment variables and `PATH`, blocks Windows known-folder lookups and external
CLI tools such as `agy`, and restores the host state after each case, so no OS keychain, persisted
environment path, or real history can leak into a golden.

The Hermes pilot also covers the required minimum categories:

| Category | Case |
| --- | --- |
| normal history | base (`fixture.json`) |
| missing history | `cases/missing` |
| corrupt file | `cases/corrupt` |
| truncated file | `cases/truncated` |
| malformed accounting | `cases/malformed-accounting` |
| timestamp and calendar boundaries | `cases/calendar-boundaries`, `cases/future-row-rejected` |
| rotated history | `cases/rotation`, plus the Rust live-rotation cache test |
| empty history | `cases/empty` |

Future provider groups add cases for their own sources under the same provider directory. The Rust harness
also has a live rotation/truncation test for Hermes because a replacement between two refreshes exercises
cache invalidation, which a single process fixture cannot express.

## Legacy comparison

`legacy.expected.json` is captured from the legacy Windows plugin on the same synthetic inputs with
`script/capture_provider_fixture_legacy.mjs` (Node 22 or later). The Rust fixture harness compares the
normalized semantics of the engine golden and that saved legacy output. It does not run the plugin in CI.
`legacy-diff.json` records every remaining presentation or metadata difference, and says which side is
right. A semantic difference fails the harness with a readable diff.

Hermes also keeps its Swift scanner and mapper as a macOS test oracle
(`Sources/QuotaBar/Providers/Hermes`, covered by `HermesUsageMapperTests`). The engine golden pins the
same semantic totals. The cross-platform harness compares the legacy Windows plugin because it can run
on every CI platform; it does not build Swift.

The capture tool is a developer aid only:

Shared provider plugins were retired from `windows/plugins`, so point `--plugin` at a copy of the
legacy plugin directory that contains `plugin.js`:

```sh
node script/capture_provider_fixture_legacy.mjs fixtures/providers/hermes --plugin <legacy-plugin-dir>
```

Review the resulting file before committing it. Do not capture output from real user data.

## Goldens and ownership

The provider owner adds or updates the fixture inputs and goldens in the same change as provider behavior.
The shared-core owner reviews new fixture directories, CI routing, and delete or rename changes.

To update goldens after an intentional engine change:

```sh
(cd windows && QUOTABAR_BLESS_PROVIDER_FIXTURES=1 cargo test --locked -p quotabar-core --test provider_fixtures)
python3 script/check_provider_fixtures.py
bash script/check_provider_fixtures.sh
```

Bless mode only writes `expected.json` files. Review every changed golden by hand, and update
`legacy-diff.json` if the presentation differences changed. Do not bless a failure that should be fixed.

## Checks

- `python3 script/check_provider_fixtures.py` validates the fixture tree, paths, categories, golden JSON,
  and the secret/personal-path scan. Add `--self-test` to prove the checker rejects bad fixtures for the
  right reason.
- `bash script/check_provider_fixtures.sh` runs the static checker and the Rust runtime harness
  (`provider_fixtures` and `engine_bridge_fixture`).
- Windows CI's native job and Linux CI's CLI job run the Rust harness through
  `cargo test --locked --release -p quotabar-core -p quotabar-cli`. macOS CI runs it in the Rust job.
- Changes under `fixtures/providers`, `Rust/quotabar-engine`, or the fixture checker scripts route to the
  Windows and Linux suites; macOS routing already includes shared fixture and engine changes.
