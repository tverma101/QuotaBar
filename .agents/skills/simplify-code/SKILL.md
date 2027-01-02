---
name: simplify-code
description: Simplify changed QuotaBar code for clarity while preserving behaviour exactly. Use when asked to simplify, clean up, or reduce duplication or nesting in code that already works, or when a change grew larger than the ask.
---

# Simplify code without changing behaviour

Scope the pass to the changed files or functions unless the user asks for
more. A simplification that changes behaviour is a refactor bug.

## Before touching anything

- Read the code and its callers. Know what the function is responsible for and
  why each branch exists before removing it (Chesterton's fence).
- Run the focused tests first so you have a baseline:
  `swift test -j 2 --disable-index-store --filter '<TestClass>'`,
  `python3 -m unittest Tests.<File>`,
  `(cd windows && bunx vitest run <path>)`, or
  `cargo test --locked --manifest-path Rust/Cargo.toml -p quotabar-engine <filter>`.
- If the code is already clear, say so and stop. Do not simplify for the sake
  of a diff.

## What to look for

- Duplicated blocks that have one meaning: one helper with a clear name, used
  in both places.
- Deep nesting: an early return, a guard, or one extracted function.
- Unclear names: name the value or the condition; avoid abbreviations.
- Dead branches, unused parameters, commented-out code, and workarounds kept
  only by a comment (fix the cause or add a check instead).
- Speculative options or flags with one caller, and new force unwraps or
  `try!` in app paths.

## What to keep

- Behaviour, error handling, return values on bad input, log lines, file
  formats and call order. Keep fail-loud logging and friendly user errors; do
  not turn a silent fallback into an exception or the other way round.
- Swift concurrency isolation and `AppLog` tags; Rust error propagation across
  the shared engine and Windows crates; the TypeScript types and test seams.
- Project conventions from `docs/development/code-conventions.md` and the
  surrounding file: do not reformat unrelated lines or import another
  language's style.
- Small helpers that give a concept a name; fewer lines is not the goal.
- Comments that explain a real constraint, a calibrated number or live
  evidence.

## Finish

- Run the same focused tests again and the matching lint:
  `bash script/lint_swift.sh`, `bash script/lint_rust.sh`, or
  `(cd windows && bun run lint)`.
- Run `bash script/test_suites.sh --scripts` when the change touches scripts,
  workflows, Python or docs.
- Explain what changed and confirm behaviour was preserved; list anything you
  could not test.
