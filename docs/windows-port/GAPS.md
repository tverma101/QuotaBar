# Windows parity gap matrix

**Historical planning snapshot — do not read these statuses as the current parity state.** The Windows app and updater have advanced since this matrix was written; use the behavior docs and release docs for current behavior.

The current Modern app includes dedicated History and Token Speed reports, Codex account
enrollment, layout undo and metric placement, account privacy controls, and the signed Windows
updater. The [dashboard](../dashboard.md#windows), [settings](../settings.md#windows), and
[CLI](../cli.md#custom-provider-usage) guides describe current usage sharing, tray snooze, pacing,
saved spend, and timing receipts. Both desktops support Quick Actions, editable local model names,
and filters by date, source, and recorded model. Remaining differences include history scan
scheduling, which sources supply model details, custom quota and card registration,
and platform integrations such as iCloud and the variable-width macOS menu bar.

**Baseline:** [main at `9141aa3`](https://github.com/tverma101/QuotaBar/tree/9141aa3/windows), including the Windows app merged in PR #50. Comparison target: [macOS feature inventory](FEATURES.md) and [macOS provider inventory](PROVIDERS.md). Paths in the tables are relative to [`windows/`](../../windows). This is code inspection, not evidence of live provider, visual or end-to-end parity.

**Done** = counterpart wired with no material functional gap identified for that row (still needs applicable release QA). **Partial** = counterpart exists but subfeatures or contracts differ. **Missing** = no corresponding wired feature found. **Divergent** = deliberate or material replacement with a different product behavior/UX, not a claim that the Windows implementation is broken. Count one status per row, not per control or per provider capability.

## Shell, screens and interactions

| Feature from FEATURES.md | Status | Evidence and remaining gap |
|---|---|---|
| Launch and tray shell | partial | `src-tauri/src/{lib,tray,panel_windows}.rs`: background tray, toggle, startup visibility, Settings/About/Restart/Quit. Confirm one-instance activation and identity-gated boot (not the same as React loading skeletons). |
| Anchored popover | divergent | `src-tauri/src/{panel_windows,popover_platform,lib}.rs`, `src/hooks/app/use-panel.ts`: tray-near placement, child/owned-window-aware blur, hidden-on-close, and a wired `resize_panel` command that clamps height and reanchors at fixed width 400. Windows starts at 400×640 with minimum width 360, not 320; match reference geometry and back/scroll reset, and verify bounds across DPI and visible/hidden transitions. |
| Footer/Options and About | partial | `src/components/{panel-footer,about-dialog}.tsx`, `src/components/app/modern-shell.tsx`, `src-tauri/src/tray.rs`: refresh chrome and About/downloads exist; Modern tabs take the place of the original Options navigation. Add original menu ordering/actions, eligible screenshot submenu and notices; match About hierarchy/credits. |
| Updates | superseded | Historical note: when this matrix was written, Windows updates were manual. Current Windows releases use the signed Tauri updater and `update-feed` branch described in [Preparing a Release](../development/releasing.md#automatic-updates); macOS still has no public auto-update path. |
| Onboarding and dashboard providers | divergent | `src/App.tsx`, `src/components/onboarding-wizard.tsx`, `src/lib/settings.ts`: same four defaults; the wired wizard saves the layout/completion choice, not detected providers. macOS has a dismissible hint and silent setup indicators. Preserve explicit provider choices and match the reference hint and discovery UX. |
| Provider cards, disclosure and contextual actions | partial | `src/components/modern/widget-grouped-list.tsx`, `src/components/provider-card.tsx`, `src/pages/provider-detail.tsx`: cards, marks, loading/errors, refresh and links exist across layouts. Modern needs the macOS caret/Always Visible vs On Demand, provider and metric right-click actions and account privacy. |
| Metric rows, formatting and pace | partial | `src/components/modern/widget-row.tsx`, `src/lib/{widget-data,pace-status,pace-tooltip,reset-tooltip}.ts`: used/left modes, reset times, pace and hover helpers. Match click/secondary formatting, availability/stale/rounding cases and always-show-pacing behavior against the macOS fixture. |
| Trend/model and provider detail overlays | partial | `src/components/{usage-sparkline,usage-interactive-chart,rate-limit-resets-popover}.tsx`, `src/pages/provider-detail.tsx`: trend charts/details and manual reset-credit confirmation/disposition. Match anchored/pinnable model details, partial/unpriced breakdown, reset timeline states and add Freebuff active-session detail/timer lanes. |
| Total Spend | partial | `src/components/modern/total-spend-card.tsx`, `src/lib/total-spend.ts`: API cost and tokens together with a swappable focus, periods, share bar, ranked list and Claude/Codex account folding. Verify disabled-provider day reconstruction. Share tracked separately. |
| Usage History screen | partial | `src/pages/{overview,provider-detail}.tsx`, `src/components/{usage-history-chart,usage-insights-banner}.tsx`, `src/hooks/use-weekly-rollup.ts`: historical charts, rollups and data exist. `ModernShell` routes Dashboard/Customize/Settings only; add dedicated History with Lifetime/API-estimate, Today/7/30, 30-day trend and account sections. |
| Token Speed screen | partial | `src/components/modern/{token-speed-view,speed-card,speed-curve}.tsx`, `src/lib/generation-speed{,-curve}.ts`, `src-tauri/src/generation_speed.rs`: shared local timing with Pi, timing status for enabled providers, and Today/7/30 Days. Custom periods, timing receipts, and background preloading are macOS features. |
| Branded PNG share | missing | Existing clipboard/support/export paths in `src/pages/settings.tsx`, `src/lib/history-export.ts` are not provider or Total Spend PNG output. Add both offscreen renderers and copy acknowledgement. |
| Customize: providers | partial | `src/components/modern/customize-view.tsx`, `src/pages/settings.tsx`, `src/stores/modern-layout-store.ts`: provider and metric drag/reorder (including keyboard sensor) and enablement. Match list/detail drill-in, silent Setup found, disabled rows/reorder flow and scoped/full reset behavior. |
| Customize: metrics, pins and undo | partial | `src/components/modern/customize-view.tsx`, `src/lib/{settings,modern-layout,metric-registry}.ts`: placement, ordering and tray pins. Add two buckets, cross-bucket and dashboard drag, empty drop targets, per-provider cap and visibility controls, and session undo. Key forms tracked below. |
| Keyboard and navigation | partial | `src/components/global-shortcut-section.tsx`, `src/hooks/app/use-panel.ts`, `src-tauri/src/lib.rs`: recordable app shortcut and panel key handling. Match local Enter/Esc stack, Ctrl+Z/R/comma/Q scope and text/menu ownership; secret sequence tracked with Appearance. |
| Visual tokens and animation | divergent | `src/index.css`, `src/{motion,motion-fx}.css`, `src/components/{liquid-glass-filter,app/modern-shell}.tsx`: Windows CSS/density tokens, glass and motion, but distinct 18 px/320 min-height Modern chrome and navigation. Reconcile layout, type, symbols, colors, spring/slide, DPI, accessibility and reduced-motion modes from captures. |
| Tray strip/rendering | divergent | `src/hooks/app/use-tray-icon.ts`, `src/lib/{menu-bar-content,modern-tray-bars,tray-tooltip}.ts`, `src-tauri/src/tray.rs`: square icon with provider imagery/bars and length-limited text tooltip, plus settings/readout. Not an always-visible macOS variable-width text/bars strip. Preserve tray as fallback, decide on app-owned strip, and close text/countdown/snooze/privacy gaps. |

## Settings

Windows uses a scrollable Settings page and spreads related controls across Settings, Modern Customize and tray readout. Match the reference groupings and navigation in the parity UX without removing the Windows-only controls.

| Feature from FEATURES.md | Status | Evidence and remaining gap |
|---|---|---|
| General | done | `src/pages/settings.tsx`, `src/components/global-shortcut-section.tsx`, `src/hooks/app/use-settings-bootstrap.ts`, `src-tauri/src/lib.rs`: Show Total Spend (Modern), autostart and recorded/clearable shortcut. No macOS LaunchAgent migration on Windows. |
| Codex Accounts and provider key forms | partial | `src/App.tsx`, `src/pages/settings.tsx`, `src-tauri/src/lib.rs`, `crates/quotabar-core/src/provider_accounts.rs`: Windows provider instances, credential forms and removal/storage are a base. Add official isolated `codex login`, verified home enrollment/removal-without-delete and OpenCode distinct-account Go key add/pin/Show All semantics; align OpenRouter/Z.ai add/reveal/clear with config precedence. |
| Sync | missing | No sync panel/store wired in `src/pages/settings.tsx` and `src-tauri/src/lib.rs`. Match the reference's unavailable/default-off UX and document normalization; active sync needs separate product approval. |
| Appearance | partial | `src/pages/settings.tsx`, `src/lib/settings.ts`, `src/hooks/app/{use-settings-theme,use-reduce-animations}.ts`: theme, density, reduced motion, tray settings and separate glass mode. Match independent transparency preference, accessibility overrides, clock-format selection and secret Party/Drunk effects. |
| Usage display | partial | `src/lib/settings.ts`, `src/pages/settings.tsx`, `src/components/rate-limit-resets-popover.tsx`: Used/Left and relative/absolute, plus manual reset claim. Add Always Show Pacing and opt-in wake-aware Codex auto-use; keep explicit consent and bind both paths to the correct account. |
| Snooze | missing | `src/hooks/app/use-tray-icon.ts`, `src/pages/settings.tsx`: tray line and provider controls, no per-subscription threshold/until-reset filters or manual snooze/unsnooze. |
| Notifications | partial | `src/hooks/app/{use-usage-alert,use-notification-focus}.ts`, `src/lib/notification.ts`: configurable primary quota threshold, pace alerts and desktop activation/permission/sound. Match three independently opt-in triggers across metrics, silent first baseline, grouped batches, recovery/reset dedup and denied-settings affordance. |
| Privacy | missing | `src/lib/analytics.ts`, `src/stores/app-preferences-store.ts`, `src/hooks/app/use-tray-icon.ts`: no corresponding account suffix blur/reveal or automatic capture wordmark found, nor macOS extra-analytics switch/rollups. Keep stock telemetry inert; treat capture protection as a separate release gate, not a promise that Windows sees all capture. |
| CLI and Advanced | partial | `src/pages/settings.tsx`, `src-tauri/src/{lib,log_path}.rs`, `src-tauri/tauri.conf.json`: log level/path/reveal, reset flow, current-user NSIS with CLI. Match exact settings/layout reset boundaries, credential/cache preservation and CLI availability/management UI; retain Windows-only start-hidden and support tools. No automatic updater required. |

## Runtime, persistence and integrations

| Feature from FEATURES.md | Status | Evidence and remaining gap |
|---|---|---|
| Refresh scheduling and batching | partial | `src/hooks/app/{use-probe-auto-update,use-probe-refresh-actions,use-probe}.ts`, `src-tauri/src/lib.rs` (`start_probe_batch`, `ProbeCoord`): refresh in background, configurable 15-minute default, bounded workers and queued follow-up. Match separate meter/fold cadence, stale windows, power/wake/midnight, disabled/pinned filtering, generations and failure domains. |
| Accounting scan worker | missing | `src-tauri/src/lib.rs` uses in-process blocking probe workers; `crates/quotabar-core/src/cli_usage_scanners.rs` contains scanner work; the existing CLI sidecar is not the macOS isolated fold-worker protocol. Add only the isolation/checkpoint/cancellation behavior not already present. |
| Local stores and cross-process caches | partial | `src/lib/settings.ts`, `src/stores/modern-layout-store.ts`, `src-tauri/src/local_http_api/cache.rs`, `crates/quotabar-core/src/{paths,usage_history,provider_accounts}.rs`: persisted choices/history/accounts/cache. Match identity stamps, no stale-generation commits across CLI/app/worker, per-screen navigation/expansion and safe reset/migration behavior. |
| Environment, proxy and credential policy | partial | `crates/quotabar-core/src/{proxy_config,paths,provider_accounts_crypto}.rs`, `crates/quotabar-core/src/plugin_engine/host_api.rs`: platform paths, HTTP/proxy and credential API. Align source-specific identity, parent/child configuration and silent vs explicit authorization/error policy; do not copy Apple Keychain lookups to Windows. |
| Pricing catalog | superseded | Shared Rust engine pricing (`Rust/quotabar-engine/src/pricing/`) is the single source on macOS and Windows; legacy Windows pricing modules are deleted. See [pricing docs](../../pricing.md). |
| Local HTTP API | divergent | `src-tauri/src/local_http_api/{server,cache}.rs`, `crates/quotabar-core/src/limits_export.rs`: existing loopback routes and extra history/insights. Single-ID legacy usage returns object or 204; macOS returns arrays with family matching. Align both routes' IDs, envelope/raw resources, staleness and refresh errors with a compatibility strategy for existing Windows consumers. |
| CLI and headless diagnostics | divergent | `crates/quotabar-cli/src/{main,daemon,history}.rs`, `crates/quotabar-core/src/limits_export.rs`, `src-tauri/src/support_bundle.rs`: CLI/TUI and daemon, live limits and support bundle; not the macOS cache-backed/default limits and `--diagnose`/`--force`/exit-status/family contract. Add compatibility and gated dashboard/geometry hooks without dropping existing Windows workflows or adding normal-menu entries. |

## Providers and attached sources

| Feature from PROVIDERS.md | Status | Evidence and remaining gap |
|---|---|---|
| Claude | shared engine | `Rust/quotabar-engine/src/providers/claude/` refreshes through the Windows engine bridge; legacy plugin and scanner are deleted. See [Claude notes](../providers/claude.md). |
| Codex | shared engine | `Rust/quotabar-engine/src/providers/codex/` refreshes rollouts, Router, FCC, Pi fold and accounts through the Windows engine bridge; legacy plugin and scanner are deleted. See [Codex notes](../providers/codex.md). |
| Cursor | shared engine | `Rust/quotabar-engine/src/providers/cursor/` refreshes plans, usage and local history; `cursor-nightly` remains a separate retained plugin. Thin `cursor_usage_export`/`cursor_usage_logs` adapters stay for CLI CSV export. See [Cursor notes](../providers/cursor.md). |
| Antigravity | shared engine (local history only) | `Rust/quotabar-engine/src/providers/antigravity/` reads local history and the official `agy usage --json` only where allowed. Public builds stay fail-closed with hidden quota meters. `antigravity-cli` is retained only as retired/filtered bundle source. |
| Copilot | shared engine | `Rust/quotabar-engine/src/providers/copilot/` refreshes editor/gh/keychain recovery and billing probes. See [Copilot notes](../providers/copilot.md). |
| Devin | shared engine | `Rust/quotabar-engine/src/providers/devin/` refreshes credentials, quota and local history. See [Devin notes](../providers/devin.md). |
| Freebuff | plugin | `plugins/freebuff/plugin.js` remains a long-tail plugin; shared provider fixtures cover the 11 engine-served providers. |
| Grok | shared engine | `Rust/quotabar-engine/src/providers/grok/` refreshes OAuth rotation, billing/plan and local history; legacy plugin and scanner are deleted. See [Grok notes](../providers/grok.md). |
| Hermes | shared engine | `Rust/quotabar-engine/src/providers/hermes/` reads local `state.db` and history; legacy plugin/scanner and gateway are deleted. Hermes is the adversarial fixture pilot. See [Hermes notes](../providers/hermes.md). |
| OpenCode Go/Zen | shared engine | `Rust/quotabar-engine/src/providers/opencode/` refreshes Go keys, OpenCode data and gateway folds; Windows ID maps `opencode-go` to engine `opencode`. Legacy plugin/scanner are deleted. |
| OpenRouter | shared engine | `Rust/quotabar-engine/src/providers/openrouter/` refreshes config/env credentials, credits and key limits. Legacy plugin is deleted. See [OpenRouter notes](../providers/openrouter.md). |
| Z.ai / ZCode | shared engine | `Rust/quotabar-engine/src/providers/zai/` refreshes key, plan, quota and local ZCode history. Legacy plugin is deleted. See [Z.ai notes](../providers/zai.md). |
| Pi and Muse inputs | shared engine / plugins | Pi usage folds into engine Claude/Codex; legacy `pi_usage_scanner.rs` is deleted. Muse retains its long-tail plugin and shared `muse_history` engine reader. |

## Preserve Windows-only work

The tree retains 19 plugin manifests (long-tail plugins plus `antigravity-cli`, `cursor-nightly` and the test `mock`), Classic/Modern layouts, localized controls, a tray readout, CSV/history exports, TUI/daemon, Start Hidden, support bundle and per-user NSIS delivery. These have no blanket requirement to match macOS. Keep existing preferences and integrations working; add a parity UX without silently removing these capabilities. See [Windows README](../../windows/README.md), [provenance](../../windows/PROVENANCE.md), `src/components/{app/app-shell,app/modern-shell,tray-readout-dialog}.tsx`, `crates/quotabar-cli/src/{tui,daemon.rs}` and [release instructions](../development/releasing.md).
