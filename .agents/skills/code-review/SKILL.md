---
name: code-review
description: Review a diff, branch, or pull request in QuotaBar against the repository's coding conventions, tests, and verification rules. Use when asked to review code, check a PR, or audit changed files for convention problems before merging.
---

# QuotaBar code review

Review the change, not the author. Report only defects you verified against the
source; do not edit the branch unless the user asks you to fix findings.

## 1. Get the diff and the claim

- `git status --short`, `git diff --stat origin/main...HEAD` (or the base the
  user names), and the PR body or commit messages.
- State the behaviour the change claims to fix or add, in one sentence. If you
  cannot, that is a finding.
- Check the size: changed non-test lines decide `size:XS` to `size:XXL` (see
  `AGENTS.md`). A change that mixes a refactor or reformat with behaviour is a
  finding; ask for the split.

## 2. Read the changed code with its neighbours

- Read the whole function or module around each hunk, not only the added
  lines. Look for callers, config keys, docs, and the other platform or Rust
  mirror that also change.
- Check the conventions in `docs/development/code-conventions.md` and
  `AGENTS.md`:
  - smallest model; fix the cause, not a new step, setting or badge;
  - new logic in a focused module or helper; files under ~500 LOC; views under
    `Sources/QuotaBar/Views/<Area>/`, preferences in `Stores/Settings/`, layout
    in `Stores/Layout/`;
  - Swift: 4 spaces, no new force unwraps or `try!` in app paths, `AppLog` with
    a subsystem tag, fail loudly and show a friendly user error, no silent
    fallbacks; Rust: keep the shared engine and Windows crate boundaries
    explicit and propagate errors; TypeScript/React: strict `tsc`, the Biome
    ratchet, match surrounding patterns;
  - doc comments explain purpose and failure behaviour; comments explain a
    constraint or calibrated value, not a workaround; name magic numbers with
    their unit and source;
  - no credentials, tokens, account emails, personal paths, private session
    links or unmasked usage screenshots;
  - user-visible changes update the matching `docs/` page; a new dependency is
    justified.

## 3. Check the proof

- The change has a focused regression test that fails before the fix and
  passes after, or an existing test extended at the right layer.
- Tests are offline, use temporary state, and never read real credentials or
  usage history. Swift waits use `waitUntil` or `TestLimit`, not fixed sleeps;
  Rust tests that need environment values use `Command::env`; Windows tests
  use Vitest fixtures.
- The PR Validation section lists each command and its result line, names the
  test that covers the change, and ends with `Not checked:` (or `none`). A
  check that was not run is not claimed.
- A `needs-manual-check` change names its platform and numbered steps under
  Manual check and stays a draft until someone has tried them.

## 4. Run what is cheap

- `bash script/test_suites.sh --scripts`
- `bash script/lint_swift.sh`
- `bash script/lint_rust.sh`
- `(cd windows && bun run lint)`
- Focused tests:
  - Swift: `swift test -j 2 --disable-index-store --filter '<TestClassOrPattern>'`
  - Python: `python3 -m unittest Tests.<File>`
  - Windows: `(cd windows && bunx vitest run <path>)`
  - Rust: `cargo test --locked --manifest-path Rust/Cargo.toml -p quotabar-engine <filter>`
- For a docs-only change, `python3 script/audit_repo.py` is enough; say what
  you ran.

## 5. Report

Order findings by severity, each with `file:line`, what breaks and the
smallest fix. Use a bad and good example for convention findings:

- Bad: `let value = dictionary["key"]!`
- Good: `guard let value = dictionary["key"] else {\n    return nil\n}`

Say plainly when the change is ready and what you did not check. If the only
problems are nits, say that instead of padding the list.
