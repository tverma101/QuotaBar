# Forking upstream OpenUsage

This page records how the Tauri port adapted features from upstream OpenUsage. QuotaBar now maintains the Swift macOS app and the Tauri Windows app in the same repository. [Repository provenance](../../UPSTREAM.md) · [Current Windows release versions](VERSIONING.md)

**UI diff target:** compare Modern layout work against **`upstream/swift`**, not `upstream/main`. Port spec: [OPENUSAGE-0.7-UI-SPEC.md](./OPENUSAGE-0.7-UI-SPEC.md).

**Historical port versions:** **1.2.0** → v0.7.0 Modern UI. **1.3.0** → v0.7.1 + i18n ([PORT-0.7.1.md](./PORT-0.7.1.md)). **1.3.1** → bundled v0.7.2 + v0.7.3 ([PORT-0.7.2-0.7.3.md](./PORT-0.7.2-0.7.3.md)). **1.3.2** → bundled v0.7.4 + v0.7.5 ([PORT-0.7.4-0.7.5.md](./PORT-0.7.4-0.7.5.md)). **1.3.3** → v0.7.6 ([PORT-0.7.6.md](./PORT-0.7.6.md)). **1.4.0** → fork-only features. **1.4.1** → v0.7.8 + v0.7.9 ([PORT-0.7.8-0.7.9.md](./PORT-0.7.8-0.7.9.md); public v0.7.7 skipped upstream). **1.4.2** → Modern motion quiet (no upstream port). **1.4.3** → v0.7.10 ([PORT-0.7.10.md](./PORT-0.7.10.md)). **1.4.4** → tray style switching / Classic vs Modern logo pick (no upstream port). **1.5.0** → Gemini Apps (fork MINOR) + v0.7.11 + v0.7.12 ([PORT-0.7.11-0.7.12.md](./PORT-0.7.11-0.7.12.md)).

## What to port

| Kind | Action |
|------|--------|
| `plugins/<id>/plugin.js` + tests | Copy or merge; run plugin tests |
| `plugins/<id>/plugin.json` | Usually copy |
| Rust in `crates/quotabar-core` / `src-tauri` | Cherry-pick if still Tauri-shaped on `upstream/main` |
| Swift under `Sources/OpenUsage/` | **Rewrite** to React + Tauri |
| Retirement / “get new app” banners | **Skip** — QuotaBar *is* the continued desktop app on Linux/Windows |
| macOS-only panel/keychain | Port only if Linux/Windows benefit |

## Historical PR Tracking

The original Tauri port tracked these PRs on `feat/port-openusage-0.7-prep`.

| PR | Title | Class | QuotaBar status |
|----|-------|-------|-------------------|
| [#567](https://github.com/robinebers/openusage/pull/567) | Codex credits display | plugin-easy | **done** (codex plugin) |
| [#568](https://github.com/robinebers/openusage/pull/568) | Codex refresh token reuse | plugin-easy | **done** (codex plugin) |
| [#577](https://github.com/robinebers/openusage/pull/577) | Codex rate limit resets | plugin-easy | **done** (codex plugin) |
| [#570](https://github.com/robinebers/openusage/pull/570) | Rust security cargo update | rust-shared | **done** (`src-tauri/Cargo.lock`) |
| [#555](https://github.com/robinebers/openusage/pull/555) | Menubar weekly metric | fork-already | **skip** — already in QuotaBar settings/tray |
| [#616](https://github.com/robinebers/openusage/pull/616) | Retirement notice banner | skip | **skip** — points users to openusage.ai |
| [#612](https://github.com/robinebers/openusage/pull/612) | Codex/Devin usage bugs | plugin-easy | **done** — Devin weekly fallback flip; Codex badge ordering already correct in JS |
| [#613](https://github.com/robinebers/openusage/pull/613) | Settings refresh/style layout | swift-rewrite | **done** — Modern shell + dual `uiLayout` |
| [#614](https://github.com/robinebers/openusage/pull/614) | Screen pager flicker fix | swift-rewrite | **done** — Modern tab nav |
| [#615](https://github.com/robinebers/openusage/pull/615) | Debug logging → native app | swift-rewrite | **done** — Settings log level + log path/reveal; default Info; `[refresh]` tags |
| beta.2 | Pre-pin common stats on first launch | swift-rewrite | **done** — `DefaultLayout` + tray migration in Modern |

## Sync Workflow

1. Find the imported revision in [Windows port provenance](../PROVENANCE.md) or the most recent port note.
2. Compare the upstream changes against that baseline and classify each change by platform and feature.
3. Adapt applicable changes on a branch based on QuotaBar's `main` and run the affected tests.
4. Record shipped changes in the [QuotaBar changelog](../../CHANGELOG.md). Public installer versions follow the [approved QuotaBar release tag](VERSIONING.md).

## Plugin sync checklist

When copying a plugin from upstream:

- [ ] `plugin.js`, `plugin.json`, `plugin.test.js`
- [ ] `bun run test plugins/<id>/plugin.test.js`
- [ ] Check log redaction against [`host_api.rs`](../crates/quotabar-core/src/plugin_engine/host_api.rs) and the [project guide](../../AGENTS.md)
- [ ] `bun run bundle:plugins` if shipping

## Compare plugins quickly

```bash
./scripts/diff-upstream-plugins.sh
```

Lists plugins whose `plugin.js` differs between `HEAD` and `upstream/swift` (override: `UPSTREAM_REF=upstream/main`).

## Dual UI (Classic + Modern)

Both layouts are available in **Settings → Appearance → UI layout** in Modern. Windows defaults to **Modern** and honors saved layout choices. Other platforms using this frontend default to **Classic**. See [the Modern layout spec](./OPENUSAGE-0.7-UI-SPEC.md).
