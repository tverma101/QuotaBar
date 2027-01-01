# Dashboard

The popover that opens from the menu bar icon. Providers are sections; each section shows the metrics you've enabled.

## Tabs

The top bar switches between **Usage**, **History**, and **Speed**. Press **⌘1** for Usage, **⌘2** for History, or **⌘3** for Speed. Usage is the provider dashboard described here; History and Speed have their own read-only screens. **Customize** opens provider setup and layout. The gear opens app-wide Settings. Back returns to the view you came from.

## First launch

A fresh install starts with Claude, Codex, Grok Build, and any registered Codex account cards on. Other providers stay off until you enable them in **Customize**. Opening Customize checks for supported local setups and marks matching rows, but discovery never chooses or enables provider cards. A one-time card at the top of the dashboard points to **Customize** and stays until you close it with its ✕ button.

Providers added by future updates also start off. Updates preserve your saved provider choices, and a provider never turns on just because its CLI or app is installed. See [Which Providers Are On](provider-enablement.md) for the full lifecycle.

Multiple account cards of one provider use the format `"Family — Account"`. Account names are **masked by default**. Click the mask in a card header, history, or the Total Spend legend to reveal the name temporarily. Shared screenshots and popover menus use the saved **Hide Account Names** preference in [Settings](settings.md#privacy--sync) → Privacy & Sync.

Each provider card leads with its **Always Visible** metrics. Any metrics you've moved below the **On Demand** line are tucked away behind the in-card caret — click it to reveal them below the caret, click again to collapse. Open cards stay open across popover closes and app restarts. A provider with neither On Demand metrics nor quick links shows no caret.

Each card shows one period's tokens beside the usage trend, then its limits side by side. A limit with a longer name gets a wider line. On the Mac, the **Today**, **7D** and **30D** buttons under the number pick that card's period. Cards start on Today, each remembers its own choice, and the Total Spend card's periods never change them. Right-click the number and choose **Use … on All Cards** to put every card on the same period. `0` means nothing was used, `—` means today's history has not been read in full yet, and a dimmed button means the provider can't report that period. Click a card's token number to switch that card between tokens and API cost. Other cards keep their own choice, and QuotaBar remembers each one. Hover the trend for daily amounts plus your other periods, and hover a limit for its reset time. Click a limit's bar or the note below it to switch every compact limit on that card between pacing and reset times; click again to switch back. The token line stays visible even when its rows are On Demand, and when a provider has no daily spend values yet, Usage Trend still renders on its own instead of disappearing. Other On Demand rows sit behind **More**, and expanded cards stay open across restarts on both macOS and Windows Modern. On the Mac, clicking a limit's percentage switches between used and left, and clicking the rest of it changes how reset times read.

When you expand a card, the tucked-away metrics open below the caret as a single-column list, so each detail row keeps the full card width.

A provider card can also show **quick-link buttons** pinned at the bottom of its expanded section — Status, Console, Dashboard, and the like — that open the provider's own pages in your default browser. They're part of the expander, so collapsing the caret hides them along with the tucked-away metrics. Buttons lay out up to three across, wrapping to a second row when there are more.

## Usage History

Open **History** (or press **⌘2**) for lifetime usage retained across this Mac and synced Macs. Turned-off providers are listed too while **Show Turned-Off Providers** is on and their **Show Saved Usage** switch in Customize is on, using their saved history. Its top card mirrors the dashboard’s spend card: total tokens and API cost together, with both amounts for every provider. Click the two figures to swap which one is in focus. The swap also applies to the provider cards in History and to the dashboard’s spend card, and QuotaBar remembers it. Copy a screenshot from its corner. It opens on all retained history (“Since Jun 2026”), with **30 Days** and **90 Days** beside it, and a stacked chart of daily usage by provider (weekly totals for long histories). Point at a column to read its totals under the chart; click it to show that day’s or week’s provider breakdown, and click again to go back. Several Claude or Codex accounts share one card; click the card's heading to see each account's total. Small bars under the heading show that provider's own usage over the same range, and a picked day or week stays bright. `≥` marks a cost that is a minimum because some usage couldn't be priced. Each provider's model list starts with its highest-token models, including free and unpriced ones. With several models, a split bar shows each one's share of the tokens and the dots match it to its line; models past the fourth share one grey piece. Estimated costs carry an **Est.** label when you point at a column.

History and spend breakdowns show the model name without its route, such as `space-bunny-free`.
When two rows share a name, a smaller route label distinguishes them. Pricing and totals still use
the recorded model IDs.

On macOS and Windows Modern, the provider, account, and model totals follow the selected dates.
Click a day or week to keep it selected while switching between tokens and cost. Pointing at another
column only changes the readout. Click a model to trace it through the chart for that provider,
then clear the model filter to see the other models again. The filter counts only usage that
identifies the model. A provider's unassigned charges stay with the provider.

## Total Spend

When any provider tracks daily spend (Claude, Codex, Cursor, Grok, Freebuff, or OpenCode), a card sits above the provider sections. That includes a turned-off provider while **Show Turned-Off Providers** and its own **Show Saved Usage** are on. The card shows **API Cost** and **Tokens** together, with one in focus. Click the two amounts to swap them. The card remembers your choice across restarts and starts on Tokens. The switcher starts with **Today**, **7 Days**, and **30 Days**. Set any of the three periods in **Settings → Usage & Spend**. You can also press the selected period to change it. Picking a period another slot already shows makes the two trade places, so none repeats. The large amount, the breakdown bar, and the order of the list follow the metric in focus. The other total sits underneath it, beside a chart of the selected period. Today and Yesterday are drawn hour by hour, and hours still to come stay faint. Longer periods are drawn day by day, and one longer than 30 days groups neighboring days into each bar. Point at a bar to read its time, tokens, and API cost. The hourly bars can add up to less than the total, because a few sources (Hermes and the Free Claude Code proxy) only record the day. The total always counts them. Under the bar, each provider shows its amount; click that line to list every provider by name with both amounts.

Providers sit on compact lines under the share bar. Click the arrow to list each one by name with both amounts; the card stays the way you leave it.

Claude and Codex each get one line in that list when several accounts contribute. Expand that line to see the account breakdown.

The total also counts providers you've turned **off**. Disabling a provider stops its refreshes and hides its menu bar metrics, but it doesn't erase the usage it already recorded — leaving it out understated real spend, most visibly when a heavily used provider was switched off. A turned-off provider's own spend rows are frozen at whenever it last refreshed, so the card can't trust them as "today"; it rebuilds each period from that provider's saved day-by-day history instead, which keeps every day in its real place. The same cost coverage rules apply whether a provider is on or off: a structural accounting gap hides its dollar total for that period, but its measured tokens still count. Turn off **Show Turned-Off Providers** in [Usage & Spend](settings.md#usage--spend) to leave them all out, or **Show Saved Usage** in a single provider’s Customize details to leave that one out without deleting its history.

When a source drops out of discovery, its saved usage still appears in History and counts toward Total Spend. Its live quota returns when QuotaBar rediscovers the account. Use the [macOS CLI](cli.md#retained-history-and-menu-bar-visibility-on-macos) to exclude saved history from totals and include it again later.

Both amounts are compact so large totals stay readable; hover one for the exact figure. Each provider keeps a fixed color drawn from its brand (Claude's terracotta, OpenAI's green, and so on), and even a tiny share keeps a visible sliver of the breakdown bar. A provider with only one of the two amounts shows a dash for the other — it's never counted as zero. (An enabled provider counts even if you've hidden its own spend rows in Customize; other dollar rows, like OpenRouter's API spend, never mix in.) The header's share icon (or right-clicking the card) copies a branded PNG of the card to your clipboard, just like sharing a provider card. The header also carries a small ⓘ naming the providers that feed the total. A period with no usage at all shows a quiet empty state instead of hiding the card. Don't want the card at all? Turn it off with **Show Total Spend** in [Usage & Spend](settings.md#usage--spend).

## Token Speed

Open the **Speed** tab (or press **⌘3**) for measured output speed. Every enabled provider appears in dashboard order within the measured cards or the status list below. You can also open **Token Speed** from an enabled provider card's context menu. Use the refresh button beside the period picker to rescan local timing. Press and hold a period segment to choose what it shows: Today, Yesterday, 7 or 30 days, or a custom number of days up to 90. Longer ranges read more local history. Each measured card shows **one model at a time**, starting with the most used. Click another model to switch the figures and the line to it. The figures show the model's **typical speed** and **average response time**. Click them to swap which one is in focus. A model compares with itself on the previous day when enough timed responses are available. Move the pointer along the line to read the replies that finished around that point. Dotted stretches had too few replies to read. A model with only a few replies shows their average speed. Long model lists start collapsed. Results without a recorded model appear under
**Unattributed**. [Custom providers](cli.md#custom-provider-usage) can bundle several
subscriptions into one row and receive timing records from a coding agent or proxy.

Choose a period by clicking a segment or pressing, sliding, and releasing. Hold a segment in
place or choose **Edit Period** from its context menu to customize it: pick a preset or enter a
custom number of days (Token Speed keeps up to 90). Pressing the segment that is already
selected opens the same choices. The same gesture works on the dashboard’s
spend periods, where the setting also applies to spend metrics in the menu bar but not to the
period buttons on provider cards. Use the [macOS CLI settings](cli.md#settings-on-macos) to change the saved periods,
focused measurement, and number of model rows shown before expanding a card.

### Model Names

In **Token Speed**, choose the pencil beside the selected model to see its recorded ID.
You can also edit a name after selecting a model in **Usage History**. Enter a name and choose
**Save**, or choose **Use Default** to return to the automatic label. A name applies to that
provider and model on this computer. It leaves pricing, token totals, and timing samples unchanged.
Requested and served models have separate names. When two routes end in the same name, QuotaBar
keeps the route visible to distinguish them.

### What the Speed Covers

Some tools record when writing began, and some only record how long the whole reply took. For Claude,
Grok Build, Freebuff, Devin, and Capy, QuotaBar estimates the wait before writing (start-up and prompt reading) from each
model's own replies and leaves it out, so their speeds compare with tools that time only the writing.

- **tok/s est.** is that estimated writing speed. It is the typical speed across the text written, so
  many short replies don't outweigh long ones.
- **tok/s incl. wait** counts the waiting too, so it reads lower than the real writing speed. A model
  shows it until it has 80 timed replies of varied length. Muse Code and Pi always do.
- Plain **tok/s** was measured by the tool.

Response time uses each tool’s recorded interval. For Factory, that interval starts at the
first token. For tools that time the whole reply, response time includes waiting.

Speeds divide output tokens by the time covered above. A dash means
there is no usable measurement for that period. **Partial** means some local timing history
could not be read.

| Source | Recorded interval | Model label |
| --- | --- | --- |
| Claude | API request marker through the last response block, including time to first token and any tools that finish while it is still writing | The response’s model |
| Codex | Reasoning and message timestamps paired with the same response’s token record | The usage record or the matching turn’s requested model, labeled separately |
| Grok Build | Start of each model call through the end of its reply, including reading its prompt. Runs without call logs use the whole run | The run’s or call’s model |
| Antigravity | Planner-response creation through end of generation | The response model linked to that planner step |
| Freebuff | Start through finish of each auto-run manager call, including reading its prompt | The call’s model, named from the Freebuff model list |
| Devin | Request start through the finished CLI reply, including waiting for the first token | The reply’s recorded generation model |
| Factory | First token through the finished Droid CLI reply, from matching request and first-token metrics | The reply’s recorded model |
| Muse Code | Recorded model-call duration | The model named in the native completion |
| OpenCode | First token through end of the stream, counting reasoning tokens | The call’s model ID |
| Pi | Request start through the finished reply | The reply’s model |
| ZCode | First token through completion | The usage row’s model ID |
| Capy | Request start through the finished reply, including reading its prompt | The reply’s model |

Pi appears when QuotaBar finds local timing from its standalone CLI. Every provider accepts
[local timing receipts](cli.md#custom-provider-usage). Grok Build, Copilot, Grok, Hermes,
OpenRouter, and JSON provider cards use receipts for Token Speed. When both native timing and
receipts exist, they appear separately because the same reply may be in both.

**Timing Unavailable** means QuotaBar found local data in a format that does not expose supported timing.
**Receipts Required** means Token Speed needs completion receipts for that provider.
**No Timed Responses** means a source is supported or registered and did not supply a timed
reply. **None This Period** means timing exists in a different part of the retained window.
**Couldn’t Read Timing** reports a failed local read.

Token Speed builds cards as you scroll through providers with timed responses in the selected period.
Open **Other Providers** to see why a provider has no card.

Freebuff Desktop records timing for auto-run manager calls. Chat turns supply token counts without timing. Because each manager call’s time includes reading its
prompt, its speed is estimated as described above. OpenCode calls from
versions that do not record a first-token time are left out. Token Speed includes OpenCode's
additional history profiles alongside its primary profile.

Codex skips responses containing output items that lack matching spans, including tool calls whose
argument-generation time is missing. Timing boundaries vary by source, so compare rates within one
source. Some services write for a while and then send the text all at once, which would look impossibly fast.
For Codex, OpenCode, ZCode, and custom providers, a reply far faster than that model's own longer
replies is left out, because its real writing time was never recorded. Transcripts are read in full, up to 1,024 recently changed files per CLI and the last
512 MB of each. A card says some history couldn’t be read only when files are over those limits or
unreadable. The latest seven calendar days include today. Changing a Speed period can widen the history it reads, so it may
rescan instead of reusing the current snapshot.

Token Speed reads local files and makes no provider requests. Reopening the same report
within 20 seconds reuses it unless the day has changed. **Refresh Token Speed** or **⌘R**
starts one new scan. Custom periods count only timed replies inside the selected dates.

After you first use Speed, keeping the panel open for about half a second can start a background
read if the report is missing or over ten minutes old. A quick glance skips that work. Opening
Speed reads immediately when needed. Closing the panel cancels a pending read and clears the
charts. A local read already in progress may finish, but its canceled result stays off screen.
QuotaBar reuses unchanged files and releases idle timing details after ten minutes with the panel closed.

## Rows

**Metrics with a limit** (session, weekly, credits with a cap) show a progress bar with:

- A fill whose color is a verdict on the whole window, based on your current burn rate: blue while you're on course to finish with at least 10% to spare, yellow when you're projected to land inside the last 10% with a little cushion to spare, red when you're projected to run out before the reset — or to finish right at the limit with nothing to spare. So a half-full bar burning too fast is already red, and a nearly-drained bar coasting to the reset stays blue. Bars without a reset window (like a credit balance), and fresh windows too young to project, color by the level itself instead: yellow once 80% is used, red once 10% or less is left. The colors come from the system palette, so they adapt to light/dark and accessibility settings, and they never flip with the Used/Left toggle.
- A headline like `52% left` or `48% used`. **Click it** to flip between Used and Left everywhere — hovering shows the opposite reading.
- A reset label like `Resets in 3h 25m` or `Resets today at 6:38 PM`. **Click it** to flip between countdown and exact time everywhere — hovering shows the other format.
- A blue bar carries nothing extra by default. With **Always Show Pacing** on (Settings), it also shows an even-pace tick on the bar and a quiet `~35% left at reset` note next to the metric name.
- A yellow bar adds a `~3% spare` note right-aligned next to the metric name, plus the even-pace tick on the bar (where usage would sit if you burned evenly across the window). That cushion is always at least 1%; if you're projected to finish with nothing to spare it turns red instead (so a yellow bar never reads `~0% spare`).
- A red bar swaps the note for a red flame next to the metric name with the projected run-out time — `Limit in 3h 5m` or `Limit today at 11:49 PM`, following the same countdown/exact format as the reset label — and still shows the even-pace tick on the bar. **Click the time** to flip the format everywhere, just like clicking the reset label. When you're projected to finish right at the limit — no run-out before the reset, just no cushion left — the flame shows alone with no time.
- Once the balance is spent — actually empty, or so close it rounds to `0` (like `0% left` or `$0.00`) — the bar stays red and the flame reads `Limit reached`, no matter how gentle the burn rate looked. A visibly empty bar never shows a calmer color.
- **Hover the bar**, the spare note, or the flame for the pace projection at reset — the one number not already on the row: a blue bar shows the cushion you're on course to finish with (`~35% left at reset`), a yellow bar the usage it complements the spare note with (`~92% used at reset`), a red bar how far past the limit you're projected to land (`~12% over limit at reset`, or `~100% used at reset` when you're projected to finish right at it). Once spent it reads `Limit reached`.

**Metrics without a limit** (daily spend, balances) show as a single line like `$4.08 spent` or `1.2M tokens`. The three spend rows combine cost and tokens (`$4.08 · 1.2M tokens`). On a provider card they become its period buttons. Turn individual periods on or off in Customize. In the menu bar, a day with no usage reads "No data" rather than a misleading `$0.00 · 0 tokens` — the same as when the source can't be loaded at all. Big numbers are abbreviated to keep rows tidy (`$2.06K`, `1.5B`) — hover the value to see the exact figures.

Feature-dependent rows stay hidden when the provider has no matching data; explicitly enabling one in Customize keeps its empty state visible. During upgrades, QuotaBar can recover old manual choices when a row was outside that version's saved defaults. Older layouts cannot distinguish a manual choice from a default row, so those ambiguous rows may need to be enabled again.

On macOS, Codex Session and Weekly can show a short comparison below the quota bar when similar
local work has recently consumed the limit faster or slower than usual. In a combined Codex card,
each account’s note appears beside its own reading. [How the Codex comparison works](providers/codex.md#quota-movement-on-macos)

For Claude, Codex, Cursor, Grok, Freebuff, and OpenCode spend rows, the value gently highlights when you point at it, signaling it's interactive; hovering it for a moment opens a small model breakdown for that period: a ranked list of models, each showing its name and spend on one line, its share percentage and tokens on the next, and a thin share bar. Cursor groups its per-thinking-effort export slugs (like `claude-opus-4-8-thinking-max`) under the base model. The top three priced models keep their own rows; everything else folds into **Other** — except an unpriced model whose token count is material (a tenth of the leading model's, at least 10M), which keeps its own row so a huge unpriced workload isn't hidden. One small model keeps its own name. A model that accounts for Other's whole price stays on its own row too, including when unpriced usage was folded beside it. Open **Other** to see each remaining model once, ordered by dollars and then tokens. A long list scrolls, and the breakdown never grows past the screen: when the row sits low on a tall panel, the list shrinks to fit the room left. The bars use each model’s share of known dollars when the period has any positive cost. Unpriced usage keeps its tokens and is marked **Unpriced** in the breakdown. Periods without positive dollars use measured token shares. If model breakdowns are unavailable for a period, hover over the spend value for any known unpriced model names. Known priced usage remains visible as a partial subtotal when those unknown models explain the incomplete day. Partial dollar subtotals use a `≥` marker. Coverage information stays in the existing details; cards and model rows do not repeat a Partial badge. Token shares are hidden when the count saturates. If the source also reports an unrelated accounting gap, or older synced detail cannot confirm the cause, the uncertain dollar total is hidden. See [Pricing](pricing.md).

**Usage Trend** (Claude, Codex, Cursor, Grok, and OpenCode) is a small bar chart of the last 30 days of token usage — one bar per day, drawn from the same source as that provider's spend rows (local logs for Claude, Codex, Grok, and OpenCode; Cursor's usage export for Cursor). Use # for tokens or $ for daily cost when a price is available. A dash means the day has no reliable dollar amount. **Hover it** for the peak day, the date range, and the source. It's on by default; turn it off or reorder it from Customize like any other metric. It can't be starred for the menu bar — the strip shows single values, not a chart.

With [iCloud Sync](icloud-sync.md) on, the machine-local providers' spend rows, trends, warnings, and
model breakdowns are rebuilt from all synced Macs. Cursor stays unchanged because its export is already
account-wide. Quotas, plans, balances, and provider errors always describe this Mac's refresh.

Rows with a reset date tick every 30 seconds, so countdowns and pace stay live between refreshes.

## Right-click menus

Every row: **Hide · Star for menu bar / Unstar · Refresh \<provider\> · Customize…** (Customize opens straight to that provider's metrics.)
Provider headers: **Hide \<provider\> · Refresh \<provider\> · Customize…** (Hide turns the whole provider off; turn it back on in Customize. Customize opens straight to that provider's metrics.) plus **Share Screenshot** (see below).

Claude shows one set of spend totals and one trend for the history sources on its dashboard card. Open **History** and click the card's heading to see each source's own total.

Provider warnings and refresh errors appear in **Customize → Provider Health**. Select **Retry** there to refresh only that provider. The live quota result appears first, followed by local usage history.

## Share

Copy a clean, branded PNG of one provider's usage to your clipboard, ready to paste into a chat, a tweet, or a doc. There are three ways to reach it:

- Point at a provider card and click the copy button in its header.
- Right-click a provider header and choose **Share Screenshot**.
- Open the footer's **Options** menu and choose **Share Screenshot** ▸ *\<provider\>*. The submenu lists every provider currently showing on the dashboard.

The image is a PNG with the provider name, the visible metric rows, and a small QuotaBar mark. It follows your light or dark appearance and the **Hide Account Names** preference in [Settings](settings.md#privacy--sync) → Privacy & Sync.

## Footer

The bar pinned to the bottom of the popover. On the left: the app version, and a live "Next update in …" countdown you can click (or press **⌘R**) to refresh right away. On the right: an **Options** menu button. It holds **Share Screenshot** (submenu of providers), **About QuotaBar**, and **Quit QuotaBar**.

## Customize

Select **Customize** in the top bar or press **Return** from Usage. Open **Menu Bar Metrics** at the top to show or hide usage for any provider or account. Open a provider to edit its dashboard layout and setup.

**Enabled Providers** lists the providers on your dashboard and **Available Providers** lists the rest. Turn a provider off to hide its dashboard card, stop its refreshes, and hide its menu bar metrics while keeping its setup; its saved usage stays in Total Spend and History unless **Show Turned-Off Providers** is off (Settings → Usage & Spend) or you turn off **Show Saved Usage** in its Customize details. The **Saved History** section lists removed providers’ saved history even when excluded, so you can include it again without refreshing. Drag enabled providers by their grip to reorder them, or use **Move Up** and **Move Down** in the row’s context menu. Open a provider to edit its details.

Claude sources and Codex accounts share a row that reports how many are enabled. Open the row and select an account or source to change its settings. Use the row’s context menu to enable or disable the whole group. Dragging a grouped row moves the whole family. A fresh install starts with Claude, Codex, Grok Build, and any registered Codex account cards on.

In the provider detail, **Always Visible** metrics appear on the dashboard card and **On Demand** metrics appear behind its caret. If the only metrics available to the card are On Demand, the dashboard shows them directly. A card with just a usage trend and up to three spend periods shows the whole summary together. Use a metric’s switch to show it on the dashboard and its star to pin it to the menu bar. Drag a metric into the other section or use its context menu to move it. OpenRouter and Z.ai also have an **API Key** section for managing the provider’s key.

**Menu Bar** controls the provider’s starred metrics and has [Snooze Options](menu-bar.md#snoozing-low-usage-or-exhausted-subscriptions). **Hide All Codex Accounts** takes precedence over each Codex account’s visibility switch while preserving its settings and stars.

**Customize → Codex → Manage Accounts** adds and removes Codex accounts, and has these options:

- **Combine Accounts on Dashboard** (on by default) shows one Codex card when two or more accounts are connected. Its **Accounts** section has one bar per window (Session, Weekly) split into a colored segment per account, with a numbered row per account below showing its reading and reset time. The card's spend periods and usage trend include all accounts shown on it. Accounts that need attention get a **Sign In** or **Retry** button. Turn it off to give each account its own card. Menu-bar stars and alerts stay per account either way.
- **Auto-Use Expiring Resets** (off by default) redeems eligible Codex credits shortly before they expire. See [auto-use behavior](codex-auto-reset.md).

Free Codex accounts stay linked in the background for 30 days and do not contribute to the pooled card.
Their saved usage still counts in Usage History and Total Spend after the link expires.
Use `quotabar accounts list` to check their link status.

Drag metrics directly on the dashboard within a provider or across the caret boundary while the card is open. Dragging a provider header opens the compact provider-order list. On a Force Touch trackpad you'll feel a light tap each time the dragged item snaps into a new slot.

The default reset layout keeps each provider's core quota meters and Usage Trend always visible, then tucks balances, reset details, and spend-history rows on demand. Optional detail rows like Claude Sonnet and Cursor Requests/Credits stay off by default, but start on demand if you enable them.

Made a change you didn't mean to? Press **⌘Z** to undo — it works anywhere in the popover (the dashboard and Customize alike) and steps back through your recent customization changes one at a time: hiding or showing a metric, reordering metrics or whole providers, starring or unstarring, and moving a metric across the divider all undo. Each step restores the exact previous arrangement. Undo is per-session (it starts fresh after a relaunch), and resetting clears it. On a Mac, [`quotabar customize`](cli.md#names-moves-and-layout-files-on-macos) can make the same changes, and save or restore a whole layout.

When QuotaBar ships a new default metric, existing layouts get it once. If you turn it off, it stays off. Optional metrics with an **On Demand** default start there the first time you enable them. Metric toggles and moves between Always Visible and On Demand stay in place after you quit and reopen the app. **Reset Metrics** asks for confirmation before restoring the selected provider or account’s default metrics, order, menu bar stars, and Always Visible or On Demand placement. **Reset All Customization** asks for confirmation before restoring every provider’s defaults, the default provider order, menu bar stars, and the default enabled set (Claude, Codex, Grok Build, Freebuff, and registered Codex accounts).

## Keyboard

Open **Quick Actions** from Options or press **⌘K** on macOS or **Ctrl+K** on Windows Modern.
Search for a report, settings page, saved layouts, or a provider. Try `TPS` for Token Speed.
Use ↑ and ↓ to choose a result, Return to open it, or Esc to dismiss the search.
Opening a provider takes you to its customization controls and leaves its enabled state alone.
With account names hidden, search uses numbered accounts and ignores private names.

| Key | Action |
|---|---|
| Return | Open Customize from Usage. |
| Esc | Go back one level. From Usage, close the panel. |
| ⌘Z | Undo the last customization change (app-wide; repeat to step back) |
| ⌘K | Open Quick Actions. |
| ⌘R | Refresh quota on Usage or History. Rescan local timing on Speed. |
| ⌘, | Open / close Settings (in the popover) |

A global shortcut (recorded in Settings) toggles the popover from anywhere.

## Closing

Closing the popover returns you to the top of the dashboard on the next open. Provider cards remember whether their expand caret was open.

## Reorder Providers

Drag a provider header to open a compact list, then drag names into the order you want. The list includes disabled providers, so you can set their position before turning them on. Combined Codex accounts appear as one **Codex** row and move together, matching their single dashboard card. Choose **Done** to return to the dashboard.

## Windows

Windows and Linux open the Modern dashboard when there’s no saved layout preference. It leads with the spend card when enabled, followed by the provider cards. Classic starts with the provider cards. Open **Options** in Modern for **Customize**, **Usage History**, **Token Speed**, **Settings**, **About QuotaBar**, and **Quit QuotaBar**. Click the update countdown to refresh. **Esc** backs out one screen at a time, then closes the dashboard.

Press **Ctrl+1** for Usage, **Ctrl+2** for Usage History, **Ctrl+3** for Token Speed, or **Ctrl+R** to refresh usage. Click a quota reset time to switch between exact times and countdowns. **Always Show Pacing** in **Settings → Usage & Spend** adds the pace marker and projection to healthy meters.

Use [Windows Desktop Settings](cli.md#windows-desktop-settings) to choose how many model rows a collapsed Token Speed card shows.

In **Customize**, switch a provider on or off, or open its details to choose which metrics appear. Claude and Codex group their accounts into one row with an account or source picker inside. Drag rows between **Always Visible** and **On Demand**, or use the empty section’s drop target. The dashboard arrow reveals On Demand metrics. If all available metrics are On Demand, they stay visible. Press **Ctrl+Z** to undo recent customization edits. **Reset to Default** affects the selected provider, and **Reset All Customization** confirms before restoring the whole layout. An older dashboard selection is carried forward once; if its first save fails, QuotaBar keeps that selection visible and retries without overriding later edits or resets.

The spend card shows **API Cost** and **Tokens** together. Click the two amounts to swap which one is in focus; QuotaBar remembers it, and Usage History follows. Each provider’s line shows both amounts, with a dash for one it doesn’t have. Several Claude or Codex accounts share one line; click it to see each account. Account lines leave out the provider name and shorten an email to the part before the `@`, unless two accounts would then look the same. While account names are hidden, click any masked name to show all of that provider’s names, and click again to hide them.

With **Save History** on, Total Spend also offers **7 Days** and includes saved usage from turned-off providers in the dates when it was recorded. **Show Turned-Off Providers** in **Usage & Spend** controls whether that saved usage appears in Total Spend and Usage History.

In Modern, turn on **Customize Total Spend Periods** in **Settings → Usage & Spend** to start with Today, 7 Days, and 30 Days. Each of the three slots can show Today, Yesterday, 7 Days, 30 Days, or a custom range of up to 90 days. Custom ranges use saved usage and include today.

**Usage History** shows recorded and estimated costs and token counts from the daily data retained on this PC. Its first card shows both totals the same way. Use the range control to switch between the last 30 days, the last 90 days, and all recorded history (the default, captioned from the first month with usage). Point at a chart column to read its totals under the chart. Click it to show that day's or week's provider breakdown, and click again to go back. The ≈ marker identifies estimated or unverified amounts, including older Cursor exports that did not keep their source. A fresh Cursor billing CSV supplies recorded charges; Cursor event totals are estimates at API rates, not billing. Known cost subtotals are shown when cost data is incomplete. Saturated token totals keep their lower-bound marker even when cost is in focus. The screen also shows today, the last 7 and 30 days, and totals by provider. Several Claude or Codex accounts share one card. Click its name to see each account’s total. A recorded day keeps its total when its log files are later deleted or rotated. Rows with impossible calendar dates are excluded from history totals. Turn on **Save History** in **Settings → Privacy & History** to collect data. The copy icon on eligible provider cards, Total Spend, and the Usage History chart copies a QuotaBar image. The image follows **Hide Account Names** in Settings.

With **Save History** on, Windows retains daily model counts when the source supplies them.
An older day can have a total without a model breakdown. Rescanning available logs can fill in
those details. A shorter local scan keeps the larger saved token count. Total Spend uses the
saved measurements for Claude, Codex, Freebuff, and Grok when the live card has lost part of a period.
Even with History off, these providers use the full measured count for Total Spend when a
card rounds its display or only some tokens have model details.
**≥** marks a known subtotal when only some of the usage has a price.

**Token Speed** shows typical output tokens per second (TPS) and average response time from timings your tools saved on this PC. It makes no network requests. Returning to a recently read provider selection keeps its results; a delayed scan of another selection does not replace them. Each card shows one model at a time, starting with the most used. Click another model to switch the figures and the line to it. Click the two figures to swap **Speed** and **Response Time**. Choose **Today**, **Yesterday**, **7 Days**, or **30 Days**, or open **Custom Period** to enter up to 90 days. QuotaBar remembers the period and focus. Point at the line to read any moment. It covers enabled Claude, Codex, Grok Build, Antigravity, Freebuff, Devin, Factory, Muse Code, OpenCode, and Z.ai (ZCode) providers, plus Pi session logs and [registered custom providers](cli.md#custom-provider-usage), timed as described under [Token Speed](#token-speed). Open **Other Providers** to see timing status for the remaining enabled providers. Refresh this screen to rescan local timing. It’s part of the Modern layout.

Custom provider cards can switch between **All Subscriptions** and an individual subscription using the same scan results. With **Hide Account Names** on, the picker uses numbered subscription labels.
