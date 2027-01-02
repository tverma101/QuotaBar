# Code conventions

House style for QuotaBar, for people and agents changing this repository.

The rule of thumb: when a review comment repeats, turn it into a check (a lint
rule, an audit check, a test) instead of another paragraph of prose. Prose is
for judgment that cannot be checked.

## Taste

- Build the smallest model that makes the correct behaviour unsurprising. Do
  not keep complexity just because it already exists, and do not add machinery
  because it looks impressive.
- Fix the cause before adding a step, setting, retry or badge.
- Keep the diff the size of the ask. If it doubles, stop and look for a
  simpler design.
- One behaviour per change. Do not mix a refactor or reformat with a behaviour
  change: they are reviewed differently and are hard to revert together.
- Read the code, not only the tests. Tests prove what we thought to test.
- Match the surrounding code before importing a style from somewhere else.
- When a review comment repeats, add a check. Add a rule to `.swift-format`,
  `windows/biome.json`, `script/audit_repo.py` or a test; only put what cannot
  be checked in this file or `AGENTS.md`.

## Swift (macOS)

- Target Swift 6 with strict concurrency. The app is a SwiftPM package with a
  `QuotaBar` library and the `quotabar-cli` product; see
  [Architecture](architecture.md).
- 4 spaces, no tabs, no trailing whitespace, one newline at end of file, one
  statement per line. Prefer `guard` and early exits to deep nesting.
- `UpperCamelCase` for types, `lowerCamelCase` for members and functions,
  `leadingLowercase` for locals. Keep files under ~500 LOC and split by role.
- Put new files in the folder for their area: views under
  `Sources/QuotaBar/Views/<Area>/` (Dashboard, Accounts, Details, Customize,
  Settings, History, ShareCard, Popover, Components), preference types in
  `Stores/Settings/`, layout state in `Stores/Layout/`, shared helpers in
  `Support/` and infrastructure in `Services/`.
- Each Settings section is its own view in `Views/Settings/`, built from
  `SettingsComponents` (`SettingsSection`, `SettingsRow`,
  `SettingsToggleRow`, `SettingsCaption`, …) rather than hand-rolled padding
  and fonts. Give every control a real title so VoiceOver reads it.
- Use title case for hardcoded copy used as a title. Match the existing design
  language; only add tooltips (`hoverTooltip`) when explicitly asked to.
- Avoid adding force unwraps (`!`) or `try!` in app paths; prefer `guard let`
  or `if let` and propagate the failure. Existing uses are legacy debt: remove
  them when you touch that code.
- Validate only at the boundary (user input, external APIs). Trust internal
  code and framework guarantees.

### Comments and docstrings

- Public types and non-obvious functions get a `///` doc comment that says
  what it does, the units, and what it returns when input is bad. Describe how
  it is used; do not narrate every line.
- Comments explain the why and the constraint the code cannot show: a
  calibrated threshold, an API quirk, a platform limitation, the date or
  source it came from. Keep them current when the code changes; a stale
  comment is worse than none.
- Do not leave commented-out code. Do not write a comment that makes a
  known-bad workaround look intentional: fix the cause or add a check.
- A magic number that came from a provider or measurement carries a name, a
  unit and the source it was read from.

### Errors and logging

- Always fail loudly into error logging (`AppLog` and telemetry when
  applicable) and show a friendly error to the user. Do not add silent
  fallbacks that hide real problems.
- Use the `AppLog` subsystem tag that names the area (`[refresh]`, `[cache]`,
  `[http]`, `[auth]`, `[keychain]`, `[config]`, `[localapi]`, …). Include the
  number or state that made the decision, not just "failed". See
  [Logging](logging.md).
- Never log or commit credentials, tokens, cookies, account emails, real usage
  history, personal home paths, or private session links. Pre-redact URLs and
  response bodies through the existing `LogRedaction` helpers.
- A provider failure returns `ProviderSnapshot.error(provider:error:)` with a
  typed provider error when possible; never return stale or empty data
  silently.

## Rust

- The shared engine lives under `Rust/quotabar-engine` and `Rust/quotabar-core`;
  the Windows crates live under `windows/crates/` and `windows/src-tauri/`. See
  [Rust core](rust-core.md).
- Shared engine formatting is enforced with `cargo fmt --check` in
  `script/verify_rust_port.sh`; `script/lint_rust.sh` runs rustfmt and the
  clippy correctness ratchet for the shared and Windows crates.
- Propagate errors with context instead of panicking on untrusted input.
  Existing C ABI pointer-entry functions are a known boundary; do not add new
  raw-pointer entry points without a comment and a test.
- Tests must not read the developer's own history or login shell: give
  scanners an empty home folder and pass fixture roots directly. Tests that
  need process environment values use `Command::env` in an isolated child
  process; never change the shared test process environment.

## Windows (TypeScript and React)

- The frontend lives under `windows/src/`; the Tauri/Rust backend lives under
  `windows/src-tauri/` and `windows/crates/`. See
  [Windows README](../../windows/README.md).
- `tsc --noEmit` is strict (`noUnusedLocals`, `noUnusedParameters`,
  `noFallthroughCasesInSwitch`). Match the surrounding double-quote,
  no-semicolon style; do not reformat unrelated lines.
- `bun run lint` runs Biome with the ratchet in `windows/biome.json`. Do not
  remove a rule to land a change; fix a violation in code you touch. Rules
  with many existing violations stay off until a dedicated cleanup makes the
  tree clean.
- Components live under `windows/src/components/`, hooks under
  `windows/src/hooks/`, stores under `windows/src/stores/`, and helpers under
  `windows/src/lib/`. Tests sit beside their source as `*.test.ts` or
  `*.test.tsx`; provider plugins live in `windows/plugins/<id>/` with
  `plugin.js`, `plugin.json` and `plugin.test.js`.
- Never log or commit credentials, tokens, account emails, real player data
  or personal paths. Keep Windows and macOS provider behaviour aligned where
  the shared engine covers both.

## Modules and files

- One module, one job. Put shared pure logic in `Support/`, provider work in
  `Providers/<Name>/`, and UI state in `Stores/`. See
  [Architecture](architecture.md) and [Adding a provider](adding-a-provider.md).
- Keep files under ~500 LOC; split or refactor as needed.
- No new dependencies without justification. The shared Rust engine is the
  place for logic both platforms need; do not duplicate provider rules in
  Swift, Rust and TypeScript without a shared fixture that pins them.
- User docs live in `docs/` (providers in `docs/providers/`); developer docs
  live in `docs/development/`. Update the matching docs page when behaviour
  changes.

## Tests

- Prove the bug before the fix: add a focused regression test that fails
  before the change and passes after. Extend existing coverage at the right
  layer instead of adding a new file for a single fix. Tests are focused, not
  endless smoke tests.
- The Swift package uses XCTest and Swift Testing; Python helpers use
  `unittest`; Windows uses Vitest; Rust uses `cargo test`. Tests are offline,
  use temporary directories for state, and never read or write real provider
  credentials or history.
- Swift waits use `waitUntil` or `TestLimit` and wait for the event, not a
  fixed sleep; do not assert that something was fast. See
  [Testing](testing.md).
- Run one file or filter while working:
  `swift test -j 2 --disable-index-store --filter '<TestClass>'`,
  `python3 -m unittest Tests.<File>`,
  `(cd windows && bunx vitest run <path>)`, or
  `cargo test --locked --manifest-path Rust/Cargo.toml -p quotabar-engine <filter>`.
  Do not run the full suites for a one-file change.

## Verification

- Before saying a change works, run the smallest checks that cover it, in this
  order:
  1. `bash script/test_suites.sh --scripts` — repository audit, workflow
     contracts, shell measurement-driver tests and Python tests.
  2. `bash script/lint_swift.sh`, `bash script/lint_rust.sh` and
     `(cd windows && bun run lint)` — the lint ratchets for the languages you
     touched.
  3. Focused tests for the changed behaviour.
  4. `bash script/test_suites.sh --build` (or `verify_rust_port.sh`,
     `test_windows_suites.sh`) only when the change crosses modules or the
     user asks.
- For a macOS panel, menu-bar, dashboard, settings, history or share-card
  change, use the headless panel (`quotabar-cli headless-panel`) and never the
  real panel; see [Check the Interface Headlessly](debugging.md#check-the-interface-headlessly).
  Anonymize screenshots before attaching them.
- In the PR Validation section, list each command and its result line, name
  the test that covers the change, and end with `Not checked:` and what you
  did not run (or `none`). Never claim a check you did not run.
- Before publishing or merging, run
  `python3 script/check_public_history.py origin/main <incoming-ref>` on the
  exact incoming range.

## Docs

- `AGENTS.md` is instruction for agents changing the repository. `README.md`
  is for people using it. `docs/<TOPIC>.md` holds behaviour docs;
  `docs/development/` holds developer docs and decisions.
- Correct outdated guidance in place. Most changes need no new doc.
- Use plain words, and mark estimates or unverified values as unverified.
- Leave function names, file names, config keys and log lines out of issue and
  PR titles and summaries; put them in Validation only when they help.

## Checks that enforce this

- `.swift-format` + `script/lint_swift.sh`: swift-format lint rules that pass
  today, enabled as a ratchet. Formatting rules stay advisory until the tree
  is formatted in one pass; do not remove a rule to land a change, and fix a
  violation in code you touch.
- `windows/biome.json` + `bun run lint`: Biome lint rules that pass today, as
  a ratchet. The formatter is disabled until a dedicated formatting pass.
- `script/lint_rust.sh`: rustfmt for the shared engine and the clippy
  correctness ratchet for the shared and Windows crates. Existing C ABI
  pointer-entry warnings stay allowed until that boundary is made unsafe
  explicitly.
- `script/audit_repo.py`: stdlib audit of Python and shell syntax, JSON
  validity, trailing whitespace and final newlines in code, private session
  links and personal paths, relative Markdown links, and skill front matter.
- `script/test_suites.sh --scripts`: runs the audit, workflow contracts, shell
  tests and Python tests on Linux CI for every change.
- `.github/workflows/pr-size.yml`: labels a PR by changed non-test lines;
  `AGENTS.md` sets the size limits.
- `.agents/skills/` holds the repository skills `code-review`,
  `simplify-code` and `verify-change`; they point at these rules and the
  verification ladder.
- `script/check_public_history.py`: gates the incoming commit range before
  publishing or merging.
