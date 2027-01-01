# Settings

Open Settings with the gear in the top bar, with **⌘,** while the popover is showing, or from the menu-bar icon’s context menu. Pick a page from the Settings index. Back or **Esc** returns to the index, then to the view you came from. **⌘,** closes Settings in one step. Manage individual providers, Codex accounts, and metric layout in [Customize](dashboard.md#customize). On a Mac you can also change most settings [from the command line](cli.md#settings-on-macos).

## General

| Setting | Options | What it does |
|---|---|---|
| Launch at Login | on/off | Registers the app as a login item. If macOS requires approval, use **Open Login Items** to complete setup in System Settings. |
| Global Shortcut | record a shortcut | Global shortcut that toggles the popover from anywhere. Click the field and press a combo; the ⓧ clears it and disables the shortcut. |

**Upgrading from the legacy (pre-0.7) edition:** the old edition managed start-on-login with its own launcher file, which an in-place update left behind. That leftover could start the app a second time at every login and showed up in System Settings → Login Items under the signing company's name ("SUNSTORY LLC") instead of QuotaBar. The app now removes it automatically on launch — only when the file verifiably points at QuotaBar itself — so login starts exactly one copy, controlled by the Launch at Login toggle above.

## Appearance

| Setting | Options | What it does |
|---|---|---|
| Theme | System / Light / Dark | App-wide appearance override for the popover. |
| Panel Style | Offset / Outlined / Ruled / Flat / Soft | Selects the style of the dashboard, Customize, Settings, History, and Token Speed. Defaults to Offset. The translucent appearance takes precedence while Increase Transparency is on. |
| Shadow Color | Lime / Mono / Cobalt / Violet / Mint / Amber | Changes the Offset shadow color. **Mono** uses black in light mode and white in dark mode. |
| Density | Default / Compact | Default breathes; Compact is a real information-dense mode — text steps down one size, rows and provider sections pull together, and Customize / Settings rows tighten with them. In both, consecutive one-line metrics (Today / Yesterday / …) pull together; Compact pulls harder. |
| Reduce Animations | Off / On | Off by default. On removes transitions, motion effects, and continuous decorative animation throughout the popover. The app also honors the macOS Reduce Motion accessibility setting. |
| Time Format | Auto / 12-hour / 24-hour | How exact times read (e.g. "Resets today at 6:38 PM" vs "18:38"). Auto follows the system. |
| Increase Transparency | Off / On | Off (default) keeps the popover a solid panel. On makes it translucent so your desktop shows through, while keeping the numbers and Options control legible with adaptive surfaces. It pauses automatically when you have the macOS **Reduce Transparency** or **Increase Contrast** accessibility setting turned on (a note explains why), so it never works against those preferences. |

## Menu Bar Metrics

Open this page from **Settings** or QuotaBar’s right-click menu. Enabled providers and accounts appear here with a menu bar visibility switch. Click a provider row to open it in **Customize**, where you star and organize its metrics.

| Setting | Options | What it does |
|---|---|---|
| Show Usage in Menu Bar | Off / On | Switches between the QuotaBar icon and the usage strip. Saved stars and provider choices stay in place. |
| Hide All Codex Accounts | Off / On | Hides usage from every Codex account while preserving each account’s visibility choice. |
| Icon Style | Text / Bars | How starred metrics render in the menu bar. See [Menu bar](menu-bar.md). |
| Snooze Low Usage | Off / On | Off by default. When on, temporarily hides menu bar icons and pinned metrics for subscriptions that are out of usage or below the threshold until their quota resets. |
| Threshold | 0% (Out of Usage) / At or Below 5% / At or Below 10% / At or Below 15% / At or Below 20% | The quota threshold at or below which an eligible subscription's menu bar icon is snoozed. Defaults to 0% (Out of Usage). |

To choose which providers use the snooze threshold, open **Customize → Provider → Menu Bar → Snooze Options**.

## Usage & Spend

| Setting | Options | What it does |
|---|---|---|
| Show Usage As | Used / Left | Whether bounded metrics read "48% used" or "52% left" — same toggle as clicking a headline. |
| Reset Times | Countdown / Exact time | "Resets in 3h 25m" vs "Resets today at 6:38 PM" — same toggle as clicking a reset label. |
| Always Show Pacing | Off / On | Off (default) shows pacing only when a metric is close to or over its limit. On surfaces it on every metric with a reset window: on-track rows gain their projection ("~33% left at reset") and an even-pace tick marking where steady use would put you right now. Metrics without a reset window have no pace to show. |
| Show Turned-Off Providers | On / Off | On by default. Keeps a turned-off provider's saved usage in [Total Spend](dashboard.md#total-spend) and History instead of dropping it the moment you disable it. Turned-off providers are hidden from the dashboard, are never refreshed, and stay out of the menu bar. For an individual turned-off provider, use **Customize → Provider → Show Saved Usage**. The **Saved History** section in Customize lets you include or exclude removed providers' history. These switches never delete saved usage; enable a provider to show live usage regardless of its saved-usage preference. |
| Show Total Spend | On / Off | Whether the cross-provider [Total Spend](dashboard.md#total-spend) card shows at the top of the dashboard. On by default; the card appears whenever at least one provider tracks spend (Claude, Codex, Cursor, Freebuff, Grok, OpenCode) — an enabled one, or a turned-off one with saved history while Show Turned-Off Providers and its own Show Saved Usage are on. |
| Show Provider Breakdown | On / Off | Lists every provider by name on the Total Spend card, or keeps them on compact lines. Off by default. The arrow on the card changes the same setting. |
| First / Middle / Last Period | preset or custom days | The three periods shown on provider spend rows and the Total Spend switcher. |

The default periods are
**Today**, **Last 7 Days**, and **Last 30 Days**. Each slot can use a preset, including **Yesterday**,
or a custom length from 1 to 3,653 days. Multi-day periods include today and use the saved history
available for each provider. Changes take effect immediately. The three periods are always
different: choosing one that is already shown swaps the two.

## Notifications

QuotaBar can alert you with a macOS notification when a metric runs low or its pace gets worse, so you don't have to keep the popover open to catch a quota creeping toward its limit. Alerts work while the app runs in the menu bar, even with the popover closed.

| Setting | Options | What it does |
|---|---|---|
| Almost Out | On / Off | Alerts when a metric crosses under 10% remaining, including balances without a reset window. |
| Cutting It Close | On / Off | Alerts when a metric is projected to finish the period with little left — close to its limit. |
| Will Run Out | On / Off | Alerts when a metric is projected to run out before it resets. |

Alerts fire on a new crossing or pace worsening, then stay deduplicated while that condition is unchanged, so you do not get repeats on every refresh. A quota already in a bad state when QuotaBar launches establishes the baseline without alerting. If it recovers and later worsens again, the alert re-arms; a new reset period also clears the reset-based history. **Almost Out** is based only on the remaining share, so it also works for bounded balances without a reset window. **Cutting It Close** and **Will Run Out** require reset-window pace context. Metrics whose data cannot be read never alert. Turn all three triggers off to silence everything. When several alerts fire at once, they stack into a single grouped banner.

All three alerts default off. The first time you turn one on, QuotaBar asks for notification permission; if you decline (or turn notifications off for QuotaBar in System Settings later), a warning mark appears on the Notifications header and an "Open System Settings" button shows under the toggles so you can re-enable them. If the permission request fails before a choice is recorded, use **Allow Notifications** to retry. A notification's title is the alert name, its subtitle names the provider and metric, and its body is the plain-language verdict. Tapping an alert opens the popover on the dashboard.

## Privacy & Sync

### Privacy

| Setting | Options | What it does |
|---|---|---|
| Hide From Screen Share | On / Off | Off (default). On replaces the menu bar strip with the QuotaBar icon and wordmark while your screen is being shared or recorded, and restores your starred metrics the moment the capture ends. See [Menu bar](menu-bar.md#hiding-usage-while-screen-sharing). |
| Hide Account Names | On / Off | On (default). Masks account names across the dashboard, history, Total Spend legend, shared screenshots, and popover menus. Customize row accessibility labels also respect this setting. Click an interactive mask to reveal or re-hide a name for this view. |
| Share Anonymous Analytics | On / Off | On (default) shares extra anonymous usage analytics — provider-refresh summaries and error categories. Off stops that extra sharing; a daily activity ping still runs in builds with an analytics token configured, and the standard build sends nothing. Crash reports are never sent. See [Privacy & Usage Data](privacy.md) for exactly what is and isn't sent. |

### iCloud Sync

QuotaBar checks that it can access its iCloud container before offering to turn sync on. If access is unavailable, check iCloud Drive and use **Check Availability Again** after the issue is resolved. You can still turn off existing sync.

**Sync Across Macs** is off by default. Turning it on shares normalized QuotaBar history through the
app's private iCloud container and combines machine-local tokens and spend across Macs signed into the
same iCloud account. Settings shows the five-minute write cadence and each Mac's relative **Updated**
time; it also reports unavailable iCloud, loading, write, and malformed-file states. See
[iCloud Sync](icloud-sync.md) for what is included and which surfaces use the combined values.

## Tools & Support

### Saved Layouts

Save up to eight named layouts on this computer from **Tools & Support → Saved Layouts**.
Use **Review** to see which providers are available, then **Apply Saved Layout** to switch.
Saved layouts include custom cards and account-specific placement on this device.
After a switch, **Review Previous Layout** recovers the settings and layout it replaced, even
after you quit and reopen QuotaBar. Saved copies stay available when you reset your current layout.

### Customization Profile

Use **Export Profile…** to save your appearance, dashboard display choices, spend periods, and
compatible provider layout in a JSON file. On another Mac or in the Windows Modern layout, open
**Settings → Tools & Support → Import Profile…**. Review the compatible and skipped entries, then choose
**Apply Profile**. Export the receiving device's profile first if you want to restore its portable choices later.

Profiles carry provider order, enabled state, menu bar or tray visibility, and supported metric visibility,
order, On Demand placement, and pins across the supported cross-platform providers (including Claude, Codex,
Cursor, Devin, Antigravity, Copilot, Factory, Grok, Hermes, Muse, OpenCode, OpenRouter, Z.ai, and Freebuff). QuotaBar uses a base provider
when one is present, or a single matching Claude or Codex account. It skips ambiguous matches and metrics
the receiving device cannot display. Windows supports spend periods up to 90 days.

Account identity, sign-ins, saved usage, [local model names](dashboard.md#model-names),
privacy preferences, and alerts stay on their original device.
You can open an older QuotaBar CLI layout through the same import preview. Local entries from that file
are skipped.

### Other Tools

The **Command Line** section manages the terminal helper. **Advanced** contains the logging and reset controls.
The [macOS CLI settings](cli.md#settings-on-macos) also let you choose which screen opens, select
report periods, and configure model lists.

| Setting | Options | What it does |
|---|---|---|
| Log Level | Error / Warning / Info / Debug | How much detail the app writes to its log file. Defaults to Info and persists across launches; raise to Debug while reproducing a problem. Applies immediately. |
| Copy Log Path | button | Copies the log file path (`~/Library/Logs/QuotaBar/QuotaBar.log`) to the clipboard. |
| Reveal in Finder | button | Opens a Finder window with the log file selected. |
| Reset All Settings… | button | Restores default settings and customization after confirmation. |

See [Logging](development/logging.md) for the full behavior: subsystem tags, the file size cap, and the guarantee that secrets are never written.

**Reset All Settings…** restores default settings and customization. It clears the global shortcut, turns off Launch at Login and iCloud Sync, restores the default Combine Accounts preference, and restores metric placement, order, and menu bar stars. Claude, Codex, Grok Build, and registered Codex accounts turn on. Other providers turn off. The reset cannot be undone.

The reset keeps your analytics choice, credentials, registered Codex home paths, and cached usage. Turning off iCloud Sync removes this Mac's synced history from shared iCloud data. Other Macs keep their own history.

## Updates

If you installed QuotaBar on macOS with the install command, it checks for updates at launch and every 15 minutes. It downloads a new version in the background, verifies it, and then asks in the dashboard:

| Choice | What it does |
|---|---|
| Update Now | Installs this version and restarts QuotaBar. |
| Always Update | Installs this version and later ones without asking. |
| Later | Hides the question until QuotaBar restarts or a newer version is ready. |

With **Always Update** on, QuotaBar waits until its panel is closed, then installs and restarts. Each version is tried automatically once. If it is offered again, QuotaBar asks instead. Change this, or check for updates yourself, in **Settings → General → Updates**.

macOS may ask again for Keychain access after an update, because QuotaBar has no Apple developer signature.

Copies built from source have no **Updates** section and never replace themselves. Rebuild from a newer version instead.

## Version

The app version shows in the popover footer.

Your settings normally carry across updates — layout, stars, preferences, and the menu-bar shortcut stay put. When an update changes how a setting is stored, the app upgrades it in place on launch, stepping through any in-between versions if you skipped a few. Layout, provider enablement, account records, and saved layouts keep verified rolling backups; if a stored entry is ever corrupted, QuotaBar quarantines the damaged value and recovers from its latest valid backup instead of silently wiping customizations. Dormant providers and accounts keep their saved order, visibility, and pins even if a provider is temporarily absent. (Earlier betas wiped all settings on every update; that no longer happens.)

Optional providers now require a manual toggle in Customize; updates never turn them on just because a local login exists. This release keeps recorded Customize choices and enabled provider cards that can be identified from saved account records, leaves currently enabled core defaults on, and turns off optional cards older versions enabled only through credential detection. Freebuff stays on when it was already enabled. When older settings leave an optional provider's choice ambiguous, it stays off unless a Customize choice was recorded. New installs start with Claude, Codex, and Grok Build on. See [Which Providers Are On](provider-enablement.md).

## Windows

These settings also apply to the Linux app. Open Settings from **Options** or press **Ctrl+,** in the
Modern dashboard, then choose a page. **Esc** or the back button returns to the list.

| Page | What it holds |
|---|---|
| **General** | Start on login, start hidden, keyboard shortcut, updates |
| **Appearance** | Theme (including Glass), panel style, shadow color, layout, density, interface scale, time format, language, animations |
| **System Tray** | Icon style, which reading the tray follows, Codex tray visibility, low-usage snooze |
| **Usage & Spend** | Used or left, reset times, pacing, refresh interval, currency, spend card, saved usage visibility |
| **Notifications** | Usage alerts, threshold, sound, pace and spike alerts |
| **Accounts** | Add, rename, reorder, turn off, or remove accounts; Codex automatic resets |
| **Privacy & History** | Account names, screen sharing, saved usage history, export and clear |
| **Tools & Support** | Saved layouts, customization profiles, local API, logs, issue reports, reset all settings |

Saved-history CSV exports treat formula-looking labels and account text as text (the raw CSV may include a leading apostrophe). Numeric amounts are unchanged.

The names and order follow macOS where both apps have the setting. In **Appearance**, **Panel Style**
offers Offset, Outlined, Ruled, Flat, and Soft. **Shadow Color** controls the Offset style. Glass takes
precedence when selected. New profiles start in Modern and saved layout choices carry forward. Usage
alerts use the selected metric and label for each configured provider account.

The Classic layout keeps its own Settings screen, with **General**, **Tray**, **Look**, **Providers**, and
**Advanced** tabs on Windows and a single list on Linux.

In Modern, open **Options → Customize** and choose a provider. Select the star next to a quota
meter to pin it to the tray. You can pin up to two meters per provider. With no pins, QuotaBar
chooses tray readings automatically. **Show in System Tray** hides an individual provider’s tray readings while keeping its dashboard card and pins. **Settings → System Tray → Hide All Codex Accounts** applies to every Codex account, including accounts you add later. Both per-provider **Reset** and **Reset All** restore curated defaults and can be undone immediately with **Ctrl+Z**. Expanded dashboard cards remain open across restarts. Settings saves use atomic writes with a three-slot rolling backup ring and automatic quarantine/recovery if the settings file is damaged.

Turn on **Snooze Low Usage** to hide a subscription’s tray reading when a selected meter has
little or no usage left. The reading returns when its quota resets or recovers. In a provider’s
**Customize** detail, **Snooze Options** lets you opt that subscription out or snooze it manually
until its next reset. Snoozing leaves the dashboard card and background refreshes active.

Windows has no iCloud Sync equivalent. Its screen-share control uses the Windows capture-exclusion API:
the QuotaBar window is blank in supported shares/recordings/screenshots, while the OS-owned tray icon
remains visible. Account identity display, Codex account enrollment, notification behavior, and
local-history controls are implemented through the Windows/Tauri settings backend where available. Use
the signed in-app updater for updates; do not replace installer files manually unless recovering a
broken installation.
