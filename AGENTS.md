# AGENTS.md

QuotaBar is a SwiftPM-based SwiftUI menu-bar app for macOS that shows AI provider usage widgets (Claude, Codex, Cursor, Grok, Devin, and more).

This file documents the engineering conventions for the project. Read it before contributing.
Read `docs/development/code-conventions.md` before changing code.

## Agent Instructions

AGENTS.md is the source of truth for agent instructions in this repository. CLAUDE.md files may only point to the nearest AGENTS.md file with `@AGENTS.md`; do not add guidance, duplicate instructions, or project rules to CLAUDE.md.

> **Repository note:** QuotaBar is a fork of [OpenUsage](https://github.com/robinebers/openusage), developed in the open. See [UPSTREAM.md](UPSTREAM.md) for what has diverged.
> Do not use the OpenUsage name or logo in code, UI, or assets — see `TRADEMARK.md`. Keep `LICENSE`,
> `CODE_OF_CONDUCT.md`, `SECURITY.md`, `CONTRIBUTING.md` and upstream attribution intact, and read
> `UPSTREAM.md` before touching shared code so local deltas stay traceable.

## Releases

`main` is the development line. macOS releases are built and installed by hand with
`./script/build_and_run.sh build`. Windows builds and feed publication use GitHub Actions.

### Guardrails (do not break)
- **Never increase the version number on your own initiative — ask for explicit approval first.**
  Versions continue upstream's `0.7.x` line so the two codebases stay comparable.
- **Updates come only from QuotaBar's own GitHub repository.** Never point either app at upstream's
  update feed.
  - Windows uses the Tauri updater. It reads `windows/latest.json` on the `update-feed` branch, which
    **Update Feed** writes for GitHub releases and **Windows CI** writes for manually dispatched,
    owner-approved beta updates from `main`.
  - The updater verifies installers against the public key in `windows/src-tauri/tauri.conf.json`. Do
    not change that key: installed apps would stop updating.
  - The macOS app has no auto-update path. No signed DMG is published yet. A future Sparkle updater
    needs a QuotaBar-owned EdDSA key and appcast. See `docs/development/releasing.md`.
- iCloud Sync is inert: its container must be registered in the owner's Apple Developer team first.
  Do not treat the Settings section as a working feature.
- **Public builds follow Google's Antigravity and Gemini terms.** They read local Antigravity
  conversation history. The macOS engine may consult one official command: the user's own installed
  `agy usage --json`, run as-is (no copied credentials, launched only when local Antigravity activity,
  a passed reset, or a 30-minute idle ceiling says limits could have moved, one account at a time). It runs in the user's
  normal home, and in folders the user registered with `quotabar provider account add antigravity`
  after signing in there themselves. Those may only be the user's own accounts: never detect, import or
  suggest homes automatically, run the sign-in, or combine or rotate accounts. Never add any other public-build path that reads Antigravity/Gemini/`agy` logins,
  refreshes Google tokens, probes Antigravity's language server, wraps other `agy` commands, reads
  Google browser cookies, or calls Cloud Code, Google OAuth, or gemini.google.com. Private Google
  access is unavailable in this repository; build and plugin host gates must stay fail-closed.
  See `docs/providers/antigravity.md`.

## Architecture

- SwiftPM executable target; SwiftUI content hosted in an AppKit-owned `NSStatusItem` + custom key-capable `NSPanel`.
- The CLI product is `quotabar-cli`, not `quotabar`: a bare `quotabar` collides with the `QuotaBar`
  library target's build output on case-insensitive filesystems and breaks the app link step.
- Swift 6 with strict concurrency.
- Providers implement the small `ProviderRuntime` protocol: an auth store reads credentials already on the user's machine, a usage client calls the provider's API, and a mapper normalizes the response into `MetricLine` values. The UI renders those normalized values.
- See `docs/` for behavior docs and the developer docs (architecture overview, adding a provider).

## Providers

Conventions for the per-provider modules under `Sources/QuotaBar/Providers/<Name>/`.

- **Structure:** one folder per provider with an auth store (reads credentials already on the user's machine), a usage client (calls the provider API), and a mapper (normalizes to `MetricLine`), conforming to `ProviderRuntime` — `refresh()` plus `hasLocalCredentials()`, a silent local-only setup probe that must never change provider enablement. Opening Customize may check these probes and mark matching setups; provider activation remains manual except the owner-selected defaults (Claude, Codex, and Cursor). Mirror the same local credential sources and usability filters that `refresh()` starts with, reusing the auth-store loaders instead of adding a second credential-reading path. See `docs/development/adding-a-provider.md` and `docs/provider-enablement.md`.
- **Model pricing:** all spend imputation (Claude, Codex, Cursor, Grok) uses the shared engine in `Sources/QuotaBar/Pricing/` (see `docs/pricing.md`). OpenRouter supplies automatically discovered exact-route estimate rates across providers after curated supplement entries; prices are estimates, not provider billing. Keep the supplement for provider aliases, Cursor-native models, verified overrides/cache rates, and models public catalogues cannot price. QuotaBar reads that supplement from **upstream's** public URL. The bundled LiteLLM/models.dev snapshots regenerate with `script/update_pricing_snapshots.sh`.
- **Default order:** Claude, Codex, Cursor first (the established providers, in that order), then every other provider alphabetically by display name (Antigravity, Devin, Grok, …). The order is the array order in `AppContainer`, which seeds `LayoutStore`'s default provider order (and `resetToDefault`). A new provider slots into the alphabetical tail.
- **Metric placement defaults:** when adding or changing a metric, confirm its four defaults with the owner before choosing — never pick silently:
  1. enabled on/off (`DefaultLayout.metricIDs`),
  2. Always Visible vs. On Demand — above the fold vs. behind the per-provider caret (`DefaultLayout.expandedMetricIDs`). Note: a provider always keeps at least one Always Visible row — the dashboard promotes all metrics when every one is marked On Demand, so a fully On Demand provider isn't possible; leave one metric Always Visible for the caret to appear,
  3. pinned to the menu bar (`DefaultLayout.pinnedMetricIDs`),
  4. order (within a provider, the `widgetDescriptors` declaration order).

## Building

`swift build` and `swift test` are the normal commands. The package links a small Rust static
library (`Rust/quotabar-core`, see `docs/development/rust-core.md`) into the `CQuotabarCore` clang target, so
**run `bash script/build_rust_core.sh` once after cloning** (it is also run automatically by
`script/build_and_run.sh`, `script/test_suites.sh` and CI). A plain `swift build` without the
archive fails at link time.

The single `QuotaBar` module is large
enough that `-emit-module` is the peak-memory step of the whole build. On a machine under memory
pressure the kernel kills `swift-frontend` mid-`emit-module` and SwiftPM reports only
`error: SwiftCompile ... failed with a nonzero exit code` — with no compiler diagnostic, because the
process never got far enough to emit one. Confirm the cause before debugging the code:

```sh
ls -t /Library/Logs/DiagnosticReports/JetsamEvent-*.ips | head -1   # "reason" : "per-process-limit"
```

When that is what happened, cut the build's own memory rather than changing source:

```sh
swift build -j 2 --disable-index-store
```

`--disable-index-store` skips the module index, which is IDE-only metadata but a large consumer during
`emit-module`. Adding `-j 1` and `-Xswiftc -gnone` also helps. None of these fix the underlying cause —
`Sources/QuotaBar` is one 262-file module, and splitting it is the real remedy. A 1 MB `.build` lock
left by an interrupted build, or a stale `XCBuildData/build.db`, shows up as a *hang at 0% CPU* rather
than a crash; `rm -rf .build/out/Intermediates.noindex/XCBuildData .build/.lock` clears it.

## Running / Testing Changes

- There is no hot reload. The app is a long-lived menu-bar process, so **every code change requires a full rebuild and restart of the running app** to take effect — kill the running instance, rebuild, and relaunch before testing.
- **Check the interface with the headless panel, never the real one.** Do not open, click, hover, or
  screenshot the user's menu-bar panel, move their pointer, or use `diagnose_panel.swift --peek` or
  `diagnose.sh show` for this. `quotabar headless-panel` runs the same interface invisibly on this
  Mac's saved usage, sandboxed so it can't change settings, use the network, or take focus. It needs
  no install or restart:

  ```sh
  swift build --disable-index-store
  .build/debug/quotabar-cli headless-panel --dark --out <scratch folder> \
    open history click Codex shot accounts open speed hover "Over Time@0.3,0.5" shot readout
  ```

  `list` prints every label a step can name. The images show real usage and can include account
  emails, so never attach them to a PR unmasked. If a step can't do what you need, extend
  `Sources/QuotaBar/App/Headless/` and `HeadlessPanelTests` instead of falling back to the real
  panel. See [Check the Interface Headlessly](docs/development/debugging.md#check-the-interface-headlessly).

## Pull Requests

Write for someone who has not read the code. The title and first paragraph must say what the user sees and what should happen instead, in everyday words. Leave function names, file names, config keys and log lines out of the title and summary; put them in Validation only when they help, and explain any product term the first time (for example "pace, the projected end-of-window usage").

Before publishing or merging into this public repository, run `python3 script/check_public_history.py origin/main <incoming-ref>` on the exact incoming range. Do not import raw assistant WIP checkpoints, private session links, or generated attribution. Preserve credit for substantive contributions; review flagged authorship instead of silently relabeling it.

Keep private coding-session links, signed private attachment URLs, credentials, and personal paths out of PR descriptions, reviews, and comments. Use anonymized screenshots attached directly to GitHub for visual changes.

Every PR description must follow `.github/PULL_REQUEST_TEMPLATE.md` so reviewers can skim it quickly: summary, validation, manual check, optional assumptions and limits, and the review checklist. Fill every section; write `none` or `Not needed` when one does not apply instead of deleting it. Screenshots are optional evidence in general, but visual changes require before/after screenshots attached directly to GitHub.

- One behaviour per PR. The `PR size` check labels each PR by changed lines outside tests, the way T3 Code does: `size:XS` under 10, `size:S` under 30, `size:M` under 100, `size:L` under 500, `size:XL` under 1,000 and `size:XXL` past that. Aim for `size:L` or smaller. Split a `size:XXL` PR, or say in the PR why it can't be split.
- Split big work into packs that each pass CI alone, branch each from main, and merge them in the order the tracker issue gives. If two packs edit the same file, merge one before building the next on top of it.
- A review fix that would push a PR past `size:L` goes in a new PR. Review is one full pass and one follow-up, then it stops. Audit packs for correctness, scope, performance and wasted work before merging.
- Label each PR `needs-manual-check` if it changes what a user sees, taps or reads in the menu-bar panel, dashboard, settings, history, share card, or the Windows tray/UI; label it `no-manual-check` otherwise. A `needs-manual-check` PR lists its steps under Manual check and stays a draft until the agent or a person has tried them. The label means the check still needs doing: remove it once tried and write what was seen under Manual check. Use the headless panel for macOS UI checks; never open or screenshot the real menu-bar panel.
- Keep the open-PR tracker issue current when the project uses one: each PR, its labels, what it waits on and its merge order. If main already does what an old draft does, say so so the owner can close it.
- Never include credentials, session tokens, account emails, real usage screenshots, personal paths or private session links. Say which platform (macOS, Windows, Linux) the checks targeted.

## Documentation

- Logic changes must update any docs in `docs/` that describe the affected behavior.
- Keep docs simple, less-technical, and easy to skim; exclude visual design details.

## Code Conventions

Read `docs/development/code-conventions.md` before changing code; it holds the full house style, language rules and verification ladder.

- Smallest change that fixes the cause. Keep the diff the size of the ask, one behaviour per PR, and never mix a refactor or reformat with behaviour.
- Put new logic in a focused module or helper and call it from the existing wiring instead of growing a monolith. Match the surrounding file: 4 spaces in Swift, no new force unwraps or `try!` in app paths, `AppLog` with the right subsystem tag; Rust propagates errors and keeps the shared engine and Windows crate boundaries explicit; TypeScript matches strict `tsc` and the Biome ratchet.
- Prove a bug with a focused regression test that fails before the fix and passes after; extend existing coverage at the right layer. Tests are offline, use temporary state and never read real credentials or usage history. Use `waitUntil`/`TestLimit` for Swift waits and `Command::env` for Rust environment tests.
- When a review comment repeats, add a check (a `.swift-format` or Biome rule, an audit check or a test) instead of another prose rule. Rules that pass today are a ratchet: do not remove one to land a change, and fix violations in code you touch. Rules with many existing violations stay off until a dedicated cleanup makes the tree clean.
- Verify with `bash script/test_suites.sh --scripts`, the matching lint (`bash script/lint_swift.sh`, `bash script/lint_rust.sh`, `(cd windows && bun run lint)`) and the focused tests; write the exact commands and result lines in the PR Validation section, ending with `Not checked:` or `none`.
- Keep files under ~500 LOC; split or refactor as needed.
- Put new files in the folder for their area: views under the matching `Sources/QuotaBar/Views/<Area>/`
  folder (Dashboard, Accounts, Details, Customize, Settings, History, ShareCard, Popover, Components),
  preference types in `Stores/Settings/`, and layout state in `Stores/Layout/`. See
  `docs/development/architecture.md`.
- Each Settings section is its own view in `Views/Settings/`, built from `SettingsComponents`
  (`SettingsSection`, `SettingsRow`, `SettingsToggleRow`, `SettingsCaption`, …) rather than hand-rolled
  padding and fonts. Give every control a real title so VoiceOver reads it.
- User docs live in `docs/` (providers in `docs/providers/`); developer docs live in `docs/development/`.
- No new dependencies without justification.
- When adding a provider, follow the conventions in "## Providers".

Repository skills installed for this repo live in `.agents/skills/`:

- `code-review` — review a diff or PR against these conventions and the repo's test and verification rules.
- `simplify-code` — simplify changed code without changing behaviour.
- `verify-change` — run the verification ladder and report the evidence.

## Error Handling

Always fail loudly into error logging (log file, PostHog) and show friendly errors to the user. Do not add silent fallbacks that hide real problems. Only validate at system boundaries (user input, external APIs); trust internal code and framework guarantees.

## UI

- Use title case for any hardcoded copy used as a title.
- Match the existing design language; QuotaBar has a specific look and feel, inherited from OpenUsage.
- Only add tooltips (`hoverTooltip`) when explicitly asked to. Don't add them proactively to new controls.
