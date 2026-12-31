# OpenUsage 0.7 UI spec (Modern layout port)

QuotaBar’s [macOS reference captures](../../docs/windows-port/reference/macos/README.md) guide the **Modern** layout. Windows uses a 320-point tray popover that grows with its content up to the available work area limit.

## Screens (Modern shell)

| Screen | Swift reference | QuotaBar |
|--------|-----------------|------------|
| Dashboard | `DashboardView` | `ModernShell` → grouped provider cards (`WidgetGroupedList`) |
| Customize | `CustomizeView` | Grouped Claude and Codex rows with account selection, Always Visible and On Demand placement, tray visibility, and provider or full layout reset |
| Usage History | `UsageHistoryView` | Local retained totals, daily token chart, and account breakdown |
| Settings | In-popover sections on macOS | Grouped Windows controls across General, Tray, Look, Providers, and Advanced |

Modern is the Windows default when there is no saved layout. **Usage**, **History**, and **Speed** tabs sit at the top beside Customize and Settings. **Options** opens Quick Actions, About, and Quit. **Enter** opens Customize. **Esc** goes back one screen at a time, then hides the panel. **Ctrl+,** opens Settings. **Ctrl+Z** undoes recent customization edits.

## Metric identity

- Canonical id: **`${pluginId}:${lineLabel}`** (matches `plugin.json` `lines[].label`).
- Descriptor catalog built at runtime from manifest + probe output.
- `bounded` = progress lines with percent format; `unbounded` = text/spend lines.

## Layout state (`modernLayout` store key)

| Field | Purpose |
|-------|---------|
| `placedMetricIds` | Dashboard-visible metrics |
| `providerOrder` | Legacy stored order; current card order comes from `plugins.order` |
| `metricOrderByProvider` | Row order within card |
| `onDemandOverrides` | Saved Always Visible and On Demand choices per metric |
| `pinnedMetricIds` | Tray strip (Modern only); max **2 per provider** |
| `hiddenTrayProviderIds` | Individual providers hidden from the system tray |
| `suppressCodexTray` | Hides every Codex account from the system tray and preserves its saved pins |
| `initialized` | First-launch defaults applied |

Defaults ported from upstream `DefaultLayout.swift`. Migration: legacy `trayLines` → seed `pinnedMetricIds` on first Modern init.

As of 2026-11-01, both dashboard cards and Customize use `plugins.order`. Startup normalization must preserve the saved relative order of known providers, discard duplicate/unknown IDs, and append newly discovered providers. Alphabetically sorting the full list during normalization overwrites drag-and-drop choices on every launch; changing `modernLayout.providerOrder` does not fix that behavior.

## Widget rows

Port of `WidgetRowView.swift`:

- Label + pace dot / run-out warning
- Capsule meter (pace colors; shared with Classic `PaceIndicator` logic)
- Primary: **X% left** ⟷ **Resets in …** (`displayMode`, `resetTimerDisplayMode`)
- Unbounded spend rows clustered (Today / Yesterday / …)

## Tray (Modern)

- `buildMenuBarContent(pinnedMetricIds, …)` → `TrayPrimaryBar[]`
- `use-tray-icon`: when `uiLayout === "modern"`, render pins as bars strip; Classic keeps `trayLines` / `getTrayPrimaryBars`.
- Tests: `modern-layout.test.ts`, `menu-bar-content.test.ts` (pin cap, order, disabled provider).

## Appearance (Modern-only settings)

- **Density** (`regular` | `compact`) — row padding/fonts via `data-density` on shell
- **Reduce transparency** — use existing `themeMode` solid/glass paths
- **Panel Style** and **Shadow Color** — match the Mac choices, with Offset and Lime as defaults. Glass takes precedence.

## Releases

Build and test the installer from the owner-approved QuotaBar tag. [Windows release process](../../docs/development/releasing.md#windows) · [Upstream port history](FORK-UPSTREAM.md)
