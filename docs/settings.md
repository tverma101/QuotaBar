# Settings

Settings lives inside the popover — there is no separate window. Open it from the footer's **Options** menu, with ⌘, while the popover is showing, or by right-clicking the menu bar icon and choosing Settings. The dashboard slides over to the Settings screen, which carries a back button in its top-left corner. Sections run from everyday options (General, Appearance, Menu Bar, Usage & Spend, Notifications) to accounts and data (Codex Accounts, Privacy, iCloud Sync) and then tools (Command Line, Advanced). Go back with that button, the ⌘, shortcut, or Esc (Esc always backs out to the dashboard first — pressing it again closes the popover).

## General

| Setting | Options | What it does |
|---|---|---|
| Launch at Login | on/off | Registers the app as a login item (the system's login-item registry is the source of truth). |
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

## Menu Bar

| Setting | Options | What it does |
|---|---|---|
| Icon Style | Text / Bars | How starred metrics render in the menu bar. See [Menu bar](menu-bar.md). |
| Snooze Low Usage | Off / On | Off by default. When on, temporarily hides menu bar icons and pinned metrics for subscriptions that are out of usage or below the threshold until their quota resets. |
| Threshold | 0% (Out of Usage) / Below 5% / Below 10% / Below 15% / Below 20% | The quota threshold at or below which an eligible subscription's menu bar icon is snoozed. Defaults to 0% (Out of Usage). |
| Subscriptions list | Per-subscription toggle | Lets you choose which subscriptions are eligible for automatic snoozing. You can also right-click a subscription to snooze it until its next reset or un-snooze it. |

## Usage & Spend

| Setting | Options | What it does |
|---|---|---|
| Show Usage As | Used / Left | Whether bounded metrics read "48% used" or "52% left" — same toggle as clicking a headline. |
| Reset Times | Countdown / Exact time | "Resets in 3h 25m" vs "Resets today at 6:38 PM" — same toggle as clicking a reset label. |
| Always Show Pacing | Off / On | Off (default) shows pacing only when a metric is close to or over its limit. On surfaces it on every metric with a reset window: on-track rows gain their projection ("~33% left at reset") and an even-pace tick marking where steady use would put you right now. Metrics without a reset window have no pace to show. |
| Show Total Spend | On / Off | Whether the cross-provider [Total Spend](dashboard.md#total-spend) card shows at the top of the dashboard. On by default; the card appears whenever at least one enabled provider tracks spend (Claude, Codex, Cursor, Grok, OpenCode). |
| First / Middle / Last Period | preset or custom days | The three periods shown on provider spend rows and the Total Spend switcher. |

The default periods are
**Today**, **Last 7 Days**, and **Last 30 Days**. Each slot can use a preset, including **Yesterday**,
or a custom length from 1 to 3,653 days. Multi-day periods include today and use the saved history
available for each provider. Changes take effect immediately.

## Notifications

QuotaBar can alert you with a macOS notification when a metric runs low or its pace gets worse, so you don't have to keep the popover open to catch a quota creeping toward its limit. Alerts work while the app runs in the menu bar, even with the popover closed.

| Setting | Options | What it does |
|---|---|---|
| Almost Out | On / Off | Alerts when a metric crosses under 10% remaining, including balances without a reset window. |
| Cutting It Close | On / Off | Alerts when a metric is projected to finish the period with little left — close to its limit. |
| Will Run Out | On / Off | Alerts when a metric is projected to run out before it resets. |

Alerts fire on a new crossing or pace worsening, then stay deduplicated while that condition is unchanged, so you do not get repeats on every refresh. A quota already in a bad state when QuotaBar launches establishes the baseline without alerting. If it recovers and later worsens again, the alert re-arms; a new reset period also clears the reset-based history. **Almost Out** is based only on the remaining share, so it also works for bounded balances without a reset window. **Cutting It Close** and **Will Run Out** require reset-window pace context. Metrics whose data cannot be read never alert. Turn all three triggers off to silence everything. When several alerts fire at once, they stack into a single grouped banner.

All three alerts default off. The first time you turn one on, QuotaBar asks for notification permission; if you decline (or turn notifications off for QuotaBar in System Settings later), a warning mark appears on the Notifications header and an "Open System Settings" button shows under the toggles so you can re-enable them. A notification's title is the alert name, its subtitle names the provider and metric, and its body is the plain-language verdict. Tapping an alert opens the popover on the dashboard.

## Codex Accounts

The default Codex login is detected automatically. **Add Codex Account…** creates an isolated `CODEX_HOME` and launches Codex's own `codex login` browser OAuth flow directly; QuotaBar registers the home only after Codex finishes and proves the account identity, then reloads the account catalog so the additional card appears in the same session. **Use Existing Codex Home…** registers a home that was authenticated outside QuotaBar. Removing a registration only stops QuotaBar from tracking that home; it does not delete Codex credentials or session history. The older `OPENUSAGE_CODEX_HOMES` environment configuration remains supported and is deduplicated with app-registered homes.

| Setting | Options | What it does |
|---|---|---|
| Combine Accounts on Dashboard | On / Off | On (default) shows one Codex card when two or more Codex accounts are connected. Its **Accounts** section has one bar per window (Session, Weekly) split into a colored segment per account, with a numbered row per account below showing its reading and, underneath, its reset time. Each enabled Rate Limit Resets row shows that account's credit balance in the Accounts section. Accounts that need attention get a **Sign In** or **Retry** button. Reordering moves the combined accounts together. Off gives each account its own card that moves on its own. Menu-bar stars, alerts and history stay per account either way. |
| Auto-Use Expiring Resets | Off | Redeem eligible Codex credits five minutes before expiry for verified connected accounts. The Mac must be awake and QuotaBar running; see [auto-use behavior](codex-auto-reset.md). |

## Privacy

| Setting | Options | What it does |
|---|---|---|
| Hide From Screen Share | On / Off | Off (default). On replaces the menu bar strip with the QuotaBar icon and wordmark while your screen is being shared or recorded, and restores your starred metrics the moment the capture ends. See [Menu bar](menu-bar.md#hiding-usage-while-screen-sharing). |
| Hide Account Names | On / Off | On (default). Masks account names across the dashboard, history, Total Spend legend, shared screenshots, and popover menus. Click an interactive mask to reveal or re-hide a name for this view. |
| Share Anonymous Analytics | On / Off | On (default) shares extra anonymous usage analytics — provider-refresh summaries and error categories. Off stops that extra sharing. Daily activity is always sent. See [Privacy & Usage Data](privacy.md) for exactly what is and isn't sent. |

## iCloud Sync

**Sync Across Macs** is off by default. Turning it on shares normalized QuotaBar history through the
app's private iCloud container and combines machine-local tokens and spend across Macs signed into the
same iCloud account. Settings shows the five-minute write cadence and each Mac's relative **Updated**
time; it also reports unavailable iCloud, loading, write, and malformed-file states. See
[iCloud Sync](icloud-sync.md) for what is included and which surfaces use the combined values.

## Provider Health

Provider Health gathers current warnings and refresh errors from enabled providers. If a refresh
failed, use **Retry** to check live status again. The provider's local history can refresh after
the live check finishes.

## Advanced

| Setting | Options | What it does |
|---|---|---|
| Log Level | Error / Warning / Info / Debug | How much detail the app writes to its log file. Defaults to Info and persists across launches; raise to Debug while reproducing a problem. Applies immediately. |
| Copy Log Path | button | Copies the log file path (`~/Library/Logs/QuotaBar/QuotaBar.log`) to the clipboard. |
| Reveal in Finder | button | Opens a Finder window with the log file selected. |
| Reset All Settings… | button | Restores every setting to its default, behind a confirmation alert. |

See [Logging](development/logging.md) for the full behavior: subsystem tags, the file size cap, and the guarantee that secrets are never written.

**Reset All Settings…** restores every setting on this screen to its default — appearance, menu bar and snooze preferences, usage and spend display, notifications, privacy, log level, the global shortcut (cleared), Launch at Login (turned off), iCloud sync (turned off) — and also resets all customization, exactly like Customize's Reset All: default layout, order, and menu-bar stars, with Claude, Codex, Cursor, Freebuff, and registered Codex accounts on. Other providers stay off until you enable them in Customize. The reset cannot be undone.

Not touched: provider logins and API keys, registered Codex home paths, cached usage data, and your extra-analytics choice. Registered Codex accounts remain available after the reset; removing one requires its explicit account action, and its Codex credentials and session history are never deleted by QuotaBar. Turning iCloud sync off as part of the reset works exactly like flipping its toggle off: this Mac's synced history is removed from the shared iCloud data, and your other Macs keep their own.

## Updates

Open **Options → About QuotaBar → Downloads and Updates** to find the current installers on GitHub. Quit QuotaBar before replacing the macOS app in Applications.

## Version

The app version shows in the popover footer.

Your settings normally carry across updates — layout, stars, preferences, and the menu-bar shortcut stay put. When an update changes how a setting is stored, the app upgrades it in place on launch, stepping through any in-between versions if you skipped a few. (Earlier betas wiped all settings on every update; that no longer happens.)

Optional providers now require a manual toggle in Customize; updates never turn them on just because a local login exists. This release keeps recorded Customize choices and enabled provider cards that can be identified from saved account records, leaves currently enabled core defaults on, and turns off optional cards older versions enabled only through credential detection. Freebuff stays on when it was already enabled; a new default turns it on only when saved provider history shows it was unseen and not explicitly disabled. When older settings leave an optional provider's choice ambiguous, it stays off unless a Customize choice was recorded. New installs start with Claude, Codex, Cursor, and Freebuff on. See [Which Providers Are On](provider-enablement.md).

## Windows

Open Settings from **Options** or press **Ctrl+,** in the Modern dashboard. Settings are grouped into
**General**, **Tray**, **Look**, **Providers**, and **Advanced**. The groups are not identical to macOS:
Windows includes language/currency, auto-refresh cadence, start-on-login/start-hidden, usage alerts and
sounds, provider-account management, usage-history retention/export, support-bundle/log actions, and
troubleshooting diagnostics. **Look** contains theme, Classic/Modern layout, density, UI scale, and time
format. In Modern, **Panel Style** offers Offset, Outlined, Ruled, Flat, and Soft. **Shadow Color** controls
the Offset style. Glass takes precedence when selected. **Tray** contains tray-icon style and pinned readout
behavior. New profiles start in Modern and saved layout choices carry forward. Usage alerts use the
selected metric and label for each configured provider account.

In Modern, open **Options → Customize** and choose a provider. Select the star next to a quota
meter to pin it to the tray. You can pin up to two meters per provider. With no pins, QuotaBar
chooses tray readings automatically. **Show in System Tray** hides an individual provider’s tray readings while keeping its dashboard card and pins. **Hide Codex from System Tray** applies to every Codex account, including accounts you add later. The Mac equivalent is **Settings → Codex Accounts → Hide Codex from Menu Bar**.

Windows has no iCloud Sync equivalent. Its screen-share control uses the Windows capture-exclusion API:
the QuotaBar window is blank in supported shares/recordings/screenshots, while the OS-owned tray icon
remains visible. Account identity display, Codex account enrollment, notification behavior, and
local-history controls are implemented through the Windows/Tauri settings backend where available. Use
the signed in-app updater for updates; do not replace installer files manually unless recovering a
broken installation.
