# Testing QuotaBar

The SwiftPM package contains XCTest and Swift Testing cases. There are also Python pricing codec tests and shell regression tests for the measurement driver and CI workflow. A green `swift test` alone does **not** run those other suites.

## Run the CI-equivalent suites

From the repository root on macOS 15 or later:

```sh
bash script/test_suites.sh --build
```

`test_suites.sh` builds and tests the Rust core, checks the CI workflow, exercises the shell measurement driver using a fake `swift` executable, runs every `*Tests.py` unittest file, then runs the complete SwiftPM test set. Use `--build` to check that the SwiftPM test build produced both the app and CLI. The Rust library and its tests use the same Cargo build directory and optimization settings, so running tests can reuse the compiled engine. All tests run without provider credentials unless they are explicitly opted into live validation.

The default is four Swift build/test jobs on Macs with at least four cores and 16 GB of memory (two otherwise), with indexing disabled and line-table-only debug info to lower peak memory and link time. Override concurrency with `QUOTABAR_TEST_JOBS=1 bash script/test_suites.sh` if needed, or set `QUOTABAR_CI_SWIFT_LINE_TABLES=0` for full DWARF debug info. Lower concurrency reduces memory pressure; it does not fix a real compiler or assertion failure. Hosted macOS CI uses three, one per core. Local fast app builds (`script/build_and_run.sh`) use a separate `.build/fast-local` scratch directory so switching between app builds and tests preserves both build caches.

Run only the script, workflow, and Python checks with `bash script/test_suites.sh --scripts`. They need no Swift or Rust build. CI runs them on Linux for every change, so the macOS job skips them with `QUOTABAR_SCRIPT_CHECKS=0`. In a full local run they run while the Rust core builds, and a failure stops the run before Swift starts.

`test_suites.sh` splits Swift tests across parallel shards by default on multi-core Macs (up to four shards, or `QUOTABAR_TEST_SHARDS=1..4`). The final shard skips the exact union of earlier filters so every new test runs once, and a failure in any shard fails the run. Set `QUOTABAR_SPLIT_TESTS=0` to run in one process.

For the Windows app, `bash script/test_windows_suites.sh` runs the type check, the frontend and provider tests, and the Rust core and CLI tests side by side on any computer with the frontend dependencies installed. Rust tests must not read the developer's own history or login shell: give scanners an empty home folder. Pass fixture roots directly to scanners. Tests that need process environment values run in isolated child test processes with `Command::env`; never change the shared test process environment, even with a restore guard.

`verify_rust_port.sh` runs its stages in order unless `QUOTABAR_VERIFY_PARALLEL=1` is set. Hosted macOS CI sets it so the independent public engine tests run while the shell and Swift build-policy checks run. The script still waits for every stage and reports each result. Local runs keep the sequential default; set `QUOTABAR_VERIFY_PARALLEL=0` to force it.

## macOS CI routing

Pull requests whose entire diff is documentation, Markdown, Windows code, Python tests, or the workflows and routing scripts of other platforms skip the macOS build and test job. Changes to macOS or shared inputs still run the full macOS suite. Manual macOS dispatch and the dedicated benchmark branch remain available. Windows CI inspects the full Git diff for changes to Windows, the shared Rust engine, bundled pricing catalogs, or updater workflows. Changes limited to ordinary, non-executable Markdown files under `windows/` do not start Windows CI, Linux Desktop CI, or Linux CI. Markdown-named symlinks, file-mode changes, code moved to Markdown, and Markdown changes in a build tree with existing symlinks or submodules still trigger relevant builds; other file types under `windows/docs` are not excluded from desktop CI. An unavailable comparison baseline runs the affected platform's suite. Windows release tags and manual runs always build the installer.

A Mac minute lists at about ten times the price of a Linux minute, and the account runs only five Mac jobs at once. Put a check on Linux unless it needs macOS. GitHub does not charge public repositories for standard runners; the usage page shows the full price followed by an equal discount.

macOS CI uses two jobs that run at the same time: **Build and Test** runs the public suite, and **Verify Rust Engine and Build Policy** runs the [Rust port checks](rust-port-verification.md).

macOS CI reuses compiled Rust dependencies from successful `main` runs. The Rust core and engine share one workspace lockfile, and CI builds each public and private configuration in its own directory. Standard CI keeps Rust optimization enabled with a faster link profile and generates Swift line tables for crash locations. Select **performance** on a manual CI run to measure synthetic accounting with the production Rust profile. The existing benchmark branch uses the same profile.

Linux Desktop CI runs when the Windows and Linux app or its shared inputs change. It builds and installs the Debian package, runs the native Tauri app tests, then checks the tray with `windows/scripts/linux-tray-smoke.py`. That script stands in for the desktop panel and confirms that a hidden start stays hidden, and that middle-click, Show Stats, and Quit work after the app replaces its tray menu. Run it on a Linux machine with `xvfb-run -a dbus-run-session -- python3 windows/scripts/linux-tray-smoke.py <path to quotabar>`.

`bun run test` in `windows/` runs both test projects. App tests use jsdom, and provider and script tests use Node without browser setup. Both projects contribute to `bun run test:coverage`. Windows CI runs three jobs at the same time: the frontend/provider suite, the native CLI/runtime tests, and the installer. The installer job builds the installer, checks runtime dependencies, runs the native Tauri app tests, and smoke-tests the installed app. A lightweight upload job publishes the QA installer artifact only after all three pass, and quick update publishing waits for that job. Branch jobs and quick update builds use the faster optimized Rust profile and a 35-minute job limit. Release tags and manual QA runs use the distribution profile and a 45-minute limit.

For local Rust changes in `windows/`, use `cargo test --locked -p quotabar-core -p quotabar-cli`.
Use `--release` for optimized measurements or to match the CI profile.

The CLI TUI tests use synthetic encrypted accounts and temporary history files. They check that a
saved-account edit before acceptance rejects quota, daily history and JSONL measurements, while
renames and valid token rotation still work. Queued results retain the account guard through card,
sparkline and JSONL publication. Receiver drop, invalid indices, panics and session shutdown must
release it, and waiting for publication must leave a single-thread executor responsive. Run these
with `cargo test --locked --manifest-path windows/Cargo.toml -p quotabar-cli tui::`.

Shared-provider fixtures live under `fixtures/providers/`. Hermes uses a synthetic SQLite schema,
a fixed clock, and hand-checked output. The Windows core integration suite also runs the retained
Hermes plugin on that database and compares daily tokens and costs, including reasoning already
included in output. Run it with `cargo test --locked --manifest-path windows/Cargo.toml -p quotabar-core --test engine_bridge_fixture`
from the repository root. It uses temporary data folders and does not read a real Hermes account.
The engine suite also reads shared day-zone cases that check daily dates against period totals
under UTC, date-boundary offsets, and half-hour offsets. See the
[Hermes fixture guide](../../fixtures/providers/hermes/README.md) for inputs, expected values,
commands, and the review process for changing a golden result.
The same corpus includes preserved-size/mtime replacements and rewrites, truncation, corruption
and recovery, out-of-order rows, malformed accounting, cancellation and clock changes. Unix child
processes also check spring/fall daylight-saving transitions without changing the parent time zone.
Run these with `cargo test --locked --manifest-path Rust/Cargo.toml -p quotabar-engine --lib hermes::fixture_support`
and the shared Windows history-adapter check with
`cargo test --locked --manifest-path windows/Cargo.toml -p quotabar-core --lib hermes_fixtures_tests`.
Native Windows DST and concurrent-writer consistency remain separate work.

OpenRouter's [shared response fixtures](../../fixtures/providers/openrouter/README.md) check exact
engine facts and Windows presentation, then run the retained plugin in QuickJS on the same saved
responses. They cover measured zeroes, missing amounts, partial endpoint success, malformed data,
HTTP errors and saved base/extra accounts. Three documented legacy differences remain explicit.
Run the focused comparisons with `cargo test --locked --manifest-path Rust/Cargo.toml -p quotabar-engine --lib openrouter::fixture_support`
and `cargo test --locked --manifest-path windows/Cargo.toml -p quotabar-core --lib openrouter_fixtures_tests`.
No live requests or provider cutover happen in these tests.

Copilot's [shared response fixtures](../../fixtures/providers/copilot/README.md) check exact engine
facts and Windows presentation, then run the retained plugin in QuickJS on the same saved responses
twice per saved account. They cover paid quotas, org billing and pagination, token-based billing,
malformed data, HTTP errors and saved base/extra accounts. Eleven documented legacy differences
remain explicit. Run the focused comparisons with `cargo test --locked --manifest-path Rust/Cargo.toml -p quotabar-engine --lib copilot::fixture_support`
and `cargo test --locked --manifest-path windows/Cargo.toml -p quotabar-core --lib copilot_fixtures_tests`;
the account dispatch and rollout suites run as `copilot_dispatch_tests` and `copilot_rollout_tests`.
No live requests, credential discovery, default cutover or provider TLS happen in these tests.

Z.ai's [shared response fixtures](../../fixtures/providers/zai/README.md) check exact engine facts
and Windows presentation twice per saved account, with three documented legacy differences. Run
the focused comparisons with `cargo test --locked --manifest-path Rust/Cargo.toml -p quotabar-engine --lib zai::fixture_support`
and `cargo test --locked --manifest-path windows/Cargo.toml -p quotabar-core --lib zai_fixtures_tests`.
Z.ai account dispatch tests run the real provider through the ordinary runtime and acceptance path
with encrypted temporary accounts, a fixed clock, fake HTTP, isolated pricing and synthetic ZCode
history. They cover saved-key aliases, base-only history and grants, cache isolation, cancellation,
account edits and a JavaScript fallback trap. Run them with
`cargo test --locked --manifest-path windows/Cargo.toml -p quotabar-core --lib zai_dispatch_tests`.
The process-isolated `zai_rollout_tests` suite exercises the production opt-in and restart rollback
through a local CONNECT-rejecting proxy. `QUOTABAR_ENGINE_PROVIDERS=zai` selects the engine, the
bundled plugin remains the default, and full history fixture parity plus live transport
qualification still gate default cutover.

Run `bun scripts/benchmark-reports.ts` in `windows/` to measure six History range changes,
30 selections of one day's model details, and the first Token Speed chart. It measures the
effect of reusing the History index, looking up the selected days directly, and building only
the selected model's timing chart. The fixed synthetic fixtures
exercise 46,800 daily rows and 96,000 timing receipts. The script compares the resulting report values
before printing median wall times. It measures report computation, outside of native reads and rendering.

## Linux CI

Linux CI runs the native CLI and provider-runtime tests from `windows/` plus the full Rust workspace suite on `ubuntu-24.04`. `script/ci_needs_linux.sh` routes it: changes to the CLI crates, either Rust workspace, bundled pricing catalogs, the shared Linux package-install script, or the Linux workflow start the job, and an unavailable comparison baseline runs it too. `script/test_ci_workflow.sh` checks the Linux workflow alongside the macOS and Windows ones. Both Linux workflows install packages with `script/ci_apt_install.sh`, which gives up on a stuck mirror and retries. See [Linux support](linux.md).

## Headless panel tests

The panel tests do not launch QuotaBar or open its menu-bar panel. They host
SwiftUI views offscreen and simulate AppKit presentation where a test needs it.
Run the focused regressions on macOS with:

```sh
swift test -j 2 --disable-index-store --filter 'PanelHeightPersistenceTests|ReorderGeometryTests|UsageTrendPopoverTests'
```

This covers layout and presentation logic, not on-screen animation timing.

## Focused efficiency tests

```sh
bash script/test_efficiency.sh
```

This uses one `swift test` process with a combined filter instead of repeatedly starting SwiftPM. It is a developer convenience, **not** a substitute for the full suites above.

The Rust-core benchmarks are opt-in and print a comparison of the Rust FFI parser against the Swift reference implementation:

```sh
QUOTABAR_CLAUDE_PARSE_BENCH=1 swift test --filter testClaudeParseBenchmarkRustVsSwift
QUOTABAR_CODEX_PARSE_BENCH=1 swift test --filter testCodexParseBenchmarkRustVsSwift
```

## Writing tests that do not flake

Hosted macOS runners have few cores and are often busy, so anything can take many seconds there.

- **Wait for the event, not for time.** Use `waitUntil` or an expectation. A fixed sleep followed by a check that something *did* happen fails on a slow machine.
- **Use `TestLimit.hang` for every wait.** It only ends a stuck test. A passing test returns as soon as the event happens, so a long limit costs nothing. A fake that holds work back uses the longer `TestLimit.hold`.
- **Do not check that something was fast.** Check what it did. To show that cancelling or a deadline ended some work, make that work last far longer than the limit.
- **For CPU or pacing limits, check a rule that extra delay cannot break,** as `ScanCPUGovernorTests` does.
- **Short waits are fine to show that something did *not* happen.** A slow machine cannot make those fail.
- **Await blocking work from the test.** Polling for a detached task to start can wait a long time on a busy machine. `result(of:cancellingWhen:)` cancels work safely once it is running.

## Interpreting skips

A few Swift tests intentionally skip on CI because they require local account state, a real ledger, or an explicit benchmarking/live-validation opt-in. A successful hosted CI run does not certify those environment-dependent checks. Do not inject live credentials into CI just to remove a skip; use local opt-in instructions in the corresponding test when authorized.
