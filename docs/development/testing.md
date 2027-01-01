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

For the Windows app, `bash script/test_windows_suites.sh` runs the type check, the frontend and provider tests, and the Rust core and CLI tests side by side on any computer with the frontend dependencies installed. Rust tests must not read the developer's own history or login shell: give scanners an empty home folder.

## Shared provider fixtures

Shared provider fixtures live in `fixtures/providers/<provider>/`. They pin the engine's `PluginOutput` on
synthetic inputs with a fixed clock, fixed time zone assumptions, and no credentials or real history. The
layout and manifest fields are documented in [fixtures/providers/README.md](../../fixtures/providers/README.md).

- Each provider has a base `fixture.json`, input files, and a golden `expected.json`. Extra cases live in
  `cases/<name>/fixture.json` and cover missing, corrupt, truncated, malformed, boundary, rotation, and empty
  inputs. Hermes is the pilot and covers every category.
- `python3 script/check_provider_fixtures.py` validates the fixture tree, paths, categories, goldens, and
  checks for accidental secrets or personal paths. Add `--self-test` to run the negative fixtures for the
  checker itself.
- `bash script/check_provider_fixtures.sh` runs the static checker and the Rust harness: `provider_fixtures`
  (golden, legacy, negative-diff, and live rotation/truncation tests) and `engine_bridge_fixture`.
- `legacy.expected.json` is the saved output of the old Windows plugin, captured with
  `node script/capture_provider_fixture_legacy.mjs fixtures/providers/hermes --plugin <legacy-plugin-dir>` (Node 22+); shared plugins are no longer in `windows/plugins`. CI does not run
  Node for this; the Rust harness compares the normalized semantics of the engine golden and that saved
  file. `legacy-diff.json` lists every presentation difference and says which side is right.
- After an intentional engine change, update goldens with
  `(cd windows && QUOTABAR_BLESS_PROVIDER_FIXTURES=1 cargo test --locked -p quotabar-core --test provider_fixtures)`,
  review every changed `expected.json`, and run the two checks above. Never bless a failure that should be
  fixed, and never add real credentials or personal paths to a fixture.
- The provider owner owns the fixture inputs and goldens; the shared-core owner reviews new directories,
  routing, and deletions.
- `python3 script/check_cross_platform_parity.py` is the #351 guardrail. It fails if a retired Windows
  duplicate module or provider plugin reappears, if Windows pricing math or rate tables are duplicated,
  if engine metadata drifts from the shared provider list, or if a shared provider lacks fixture
  coverage. Run `--self-test` to exercise its synthetic failure cases.
- `fixtures/accounting/` holds pricing/accounting parity fixtures (day boundaries, time zones,
  retention, model attribution, estimate provenance, duplicate rows, and export precision). The
  engine and Windows history adapter tests consume the same golden facts.

CI runs the Rust fixture harness on Windows (native job), Linux (CLI job), and macOS (the
`Shared provider fixtures` stage of `verify_rust_port.sh`). `fixtures/providers` changes route to the
Windows and Linux suites, and macOS routing already includes shared fixtures and engine changes. The static
checker and its self-tests run with `bash script/test_suites.sh --scripts` on Linux for every change.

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
