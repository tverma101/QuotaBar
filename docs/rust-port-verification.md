# Verifying the Rust port

One command checks the whole Rust backend integration and prints a summary table:

```sh
bash script/verify_rust_port.sh
```

The script lives in `script/`, so run it from anywhere — it finds the repository root itself. It does not stop at the first failure, and it exits nonzero if any stage fails. Each stage logs to a temporary folder; set `VERIFY_KEEP_LOGS=1` to keep those logs and have their location printed.

## What each stage proves

| Stage | What it checks |
|---|---|
| 1. Rust formatting | Both Rust crates are formatted (`cargo fmt --check`). Skipped when rustfmt is unavailable. |
| 2. Engine unit tests | The engine's release tests pass with the committed dependency lockfile. |
| 3. Core unit tests | The C-ABI crate's release tests pass. A crate with no tests counts as a pass. |
| 4. Rust static library | `build_rust_core.sh` produces the archive the Swift target links. |
| 5. Private Swift compile | The app compiles in the owner's private configuration (`QUOTABAR_GOOGLE_PRIVATE_ACCESS=1`). This runs first because it is the priority build. |
| 6. Public Swift compile | The app compiles with the default, public configuration. |
| 7. Swift tests | `swift test` runs — but only if stage 5 or 6 compiled. |
| 8a. Release guardrail | Both build entry points refuse `QUOTABAR_GOOGLE_PRIVATE_ACCESS=1` together with `RELEASE=1`, with a Google-terms message. Tested by actually running them. |
| 8b. Feature guardrail | The public core build does not turn on the `google-private-access` Cargo feature. If that feature does not exist yet, the stage reports "currently unsatisfied" instead of pretending to check it. |

Stages 8a and 8b are the two halves of the Google-terms guardrail described in `AGENTS.md` and `docs/rust-port-status.md`.

## Reading the result

Each row shows `PASS`, `FAIL`, or `SKIP` and a short reason. The `DETAIL` column is the first real error line, not a guess.

- `PASS` — the check ran and succeeded. A `SKIP` is not a pass: it means a tool or file was missing (no cargo, no archive, no successful Swift build to test).
- `FAIL` in stages 1–4 means the Rust side is broken or unfinished. The tail of the failing stage's log is printed above the table.
- `FAIL` in stages 5–6 usually means Swift work is still in progress — unresolved merge markers, for example. Stage 7 then skips because there is nothing to test yet.
- `FAIL` in stage 8a or 8b is a guardrail problem, not a build problem. It means a public/release path could enable private Google access. Treat it as blocking.

The final line counts passes, failures, and skips. Run `bash -n script/verify_rust_port.sh` to check the script's syntax without running it.

## CI

`.github/workflows/ci.yml` runs this ladder (step "Verify Rust port ladder") in addition to the existing test suites. A red ladder there means one of the stages above failed on a clean checkout, so fix the underlying stage rather than weakening the check.
