---
name: verify-change
description: Run the QuotaBar verification ladder for a change and report exact evidence for the PR Validation section. Use when asked to verify a change, before saying work is done, or when filling the pull request template.
---

# Verify a change

Run the smallest checks that cover the change, in this order. Stop and report
the failure instead of claiming success.

## Ladder

1. Repository audit and script checks (stdlib, seconds):
   `bash script/test_suites.sh --scripts`
   This runs `python3 script/audit_repo.py`, the workflow contracts, the shell
   measurement-driver tests and the Python unit tests. It needs no Swift or
   Rust build.
2. Lint:
   - Swift: `bash script/lint_swift.sh`
   - Rust: `bash script/lint_rust.sh`
   - Windows: `(cd windows && bun run lint)`
   Run only the ones that cover the changed language; run all three for a
   cross-platform change.
3. Focused tests. Pick the test that covers the change; add a regression test
   if none does:
   - Swift: `swift test -j 2 --disable-index-store --filter '<TestClassOrPattern>'`
   - Python: `python3 -m unittest Tests.<File>`
   - Windows: `(cd windows && bunx vitest run <path>)`
   - Rust: `cargo test --locked --manifest-path Rust/Cargo.toml -p quotabar-engine <filter>`
     or `cargo test --locked --manifest-path windows/Cargo.toml -p quotabar-core -p quotabar-cli <filter>`
4. Broad tests only when the change crosses modules or the user asks:
   - `bash script/test_suites.sh --build`
   - `bash script/verify_rust_port.sh`
   - `bash script/test_windows_suites.sh`
   - `bash script/test_efficiency.sh` for a quick Swift subset
5. Interface checks are separate. For a macOS panel, menu-bar, dashboard,
   settings, history or share-card change, build and use the headless panel:
   `swift build --disable-index-store` then
   `.build/debug/quotabar-cli headless-panel --dark --out <scratch folder> ...`.
   Never open, click or screenshot the real menu-bar panel. Anonymize any
   screenshot before attaching it. If the change is visible, it is
   `needs-manual-check` and stays a draft until the steps have been tried.
6. Before publishing or merging into this public repository:
   `python3 script/check_public_history.py origin/main <incoming-ref>` on the
   exact incoming range.

## What to report

For each command: the command line and the result line (pass count, failure,
or the key output line). Name the test that covers the behaviour. End with
`Not checked:` and anything you skipped or could not run, or `none`.

Do not:

- claim a test, build or interface check you did not execute;
- hide a failure behind a broader passing command;
- change tests, skip them, or weaken assertions to get green.
