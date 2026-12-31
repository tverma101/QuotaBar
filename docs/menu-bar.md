# Menu Bar

Star your most important metrics straight into the menu bar strip.

## Right-clicking the icon

Right-click (or control-click) QuotaBar and choose **Menu Bar Metrics**, or open it from **Settings**. QuotaBar uses one status item for all providers and accounts.

- Use **Show Usage in Menu Bar** to switch between the usage strip and the QuotaBar icon.
- **Show in Menu Bar** lists enabled providers and accounts. Toggle each switch to show or hide its metrics in the strip. Click a provider row to open it in **Customize**, where you choose and star its metrics.
- **Hide All Codex Accounts** hides the entire Codex family. Switching it off restores each account’s saved visibility choice.

Turned-off providers stay hidden here until enabled in **Customize**. Your saved menu bar choices and stars are preserved while a provider is off.

## Usage History

Hovering a spend value shows its model breakdown. Tapping the value opens the same breakdown
without the hover wait, and the value's touch area reaches a little past the text so the tap lands
easily. The top three models keep their own rows and the rest stay together as **Other**,
which lists each one's name, measured tokens, and cost or **Unpriced** once. A single small model,
or the one model that accounts for Other's whole price, keeps its own row, so the same tokens and
cost are not shown twice. Missing older model labels remain explicit usage categories rather than
being counted as additional named models. When Other has more contributors than fit, the list
scrolls inside the popover. The breakdown stays put while you tap around the panel; it closes once
the pointer leaves it, another breakdown takes its place, or the panel itself closes.

The **History** tab opens a read-only report built from the same local usage data the spend tiles show, so the two can never disagree:

- The top card works like the dashboard’s spend card. Click its two figures to swap which leads, **Tokens** or **API Cost**. The ⓘ names the providers it covers, and the copy button copies a screenshot of it. It opens on **All Time**: every retained day, up to 10 years, dated by its earliest month ("Since Mar 2026"). **30 Days** and **90 Days** narrow it. A stacked chart shows daily usage by provider, or weekly totals across long histories. Point at a column to read its totals under the chart; click it to show that day’s or week’s provider breakdown, and click again to go back. Claude, Codex, and Grok fold up to ten years of local logs; sources with shorter scan or retention windows contribute only the history they preserve. Dollars imputed from token counts (subscription logs carry no per-message cost, so they are priced at public API rates) carry an **Est.** mark, and a total with unpriced usage shows its known subtotal as a lower bound (**≥**).
- Several Claude or Codex accounts share one card. Click its name to see each account's total.
- One section per enabled provider ranks **per-model rows** by lifetime token usage. QuotaBar keeps
  model detail as far back as the retained daily totals. Older model detail becomes available when
  the provider can scan its original logs again.

## Token Speed

Open the **Speed** tab to see recorded
output speed by provider and model. [Token Speed](dashboard.md#token-speed) explains what each
source measures.

## Starring

Star a supported metric from its right-click menu or with its star in Customize. The dashboard switch and menu bar star are independent.

- On first launch the app ships with a default set of stars (Antigravity Session/Weekly, Claude Session/Weekly, Codex Session/Weekly, Cursor Models/Other Models, Freebuff Daily Hours, Copilot Credits, OpenRouter Credits, Z.ai Session/Weekly) so the strip shows numbers right away. Change them anytime; a provider's Reset restores its curated defaults, and Reset All restores the full set — both can be undone immediately with **⌘Z** on macOS or **Ctrl+Z** in Windows Modern. Only providers that are turned on render in the strip; new installs start with Claude, Codex, and Grok Build on, while other providers stay off until you enable them in Customize. Dormant or temporarily absent providers keep their saved stars and ordering until you explicitly change or reset them.
- Add up to **2 stars per provider or account**. Updates and account setup fill available slots only once. Your saved stars and unstars take precedence. If saved stars ever exceed the limit — for example after providers merge in an update — the first two in your Customize order are kept.
- When a star isn't allowed, the star button stays clickable — clicking it shakes and shows the reason in a temporary pill over the bottom of Customize (for example, "Up to 2 stars per provider").

## Styles

Settings → Menu Bar Metrics → Icon Style:

- **Text** — provider icon plus values. One starred metric renders as a single number; two from the same provider stack as two tight lines, read positionally (`87%` over `32%`) with no label words, so the strip stays as narrow as a percentage-only reading. Multiple Codex accounts share one Codex mark, followed by each account's pinned usage values in order. The mark is kept small so it identifies the provider without eating menu-bar width.
- **Bars** — a compact glyph containing the first four starred metrics that have a limit (metrics without limits only appear in Text style).
- In **Customize → Menu Bar**, **Show Starred Metrics** controls whether a provider’s stars appear in the menu bar; **Settings → Menu Bar Metrics → Icon Style** controls whether they render as Text or Bars. Codex accounts each have their own switch; **Hide All Codex Accounts** lives once in **Settings → Menu Bar Metrics**. The family switch takes precedence and preserves each account’s stars and visibility choice. The first visible Codex account supplies the shared icon. Opening the panel refreshes every enabled provider.

## Hiding usage while screen sharing

Settings → Privacy & Sync → Privacy → **Hide From Screen Share** (off by default). While your screen is being shared or recorded — a Zoom/Meet/Teams share, a screen recording, macOS Screen Sharing — the strip is replaced with the QuotaBar icon and wordmark, so token counts and spend never show up in front of an audience. The moment the capture ends, your starred metrics come right back. Captures you start yourself (a screen recording, for example) count too, so those get the wordmark as well.

Detection rides the system's own "an app is capturing the screen" signal — the same one that lights the capture indicator in the menu bar — checked the instant it changes and re-checked every few seconds while the setting is on.

## Snoozing low-usage or exhausted subscriptions

Settings → Menu Bar Metrics → **Snooze Low Usage** (off by default) lets you temporarily hide menu bar icons for subscriptions that are out of usage or at or below a chosen threshold (0%, 5%, 10%, 15%, or 20% remaining). When a subscription’s quota resets or recovers, its menu bar icon and values automatically reappear. Open **Menu Bar → Snooze Options** in a provider’s Customize detail to choose whether it snoozes, or to snooze it by hand until its next reset.

## What the strip shows

The strip only renders real data. A starred metric with nothing fetched yet is skipped; a provider whose stars all lack data disappears entirely (icon included). When nothing has data, the strip falls back to the app icon, but the single status item remains clickable and opens the aggregate dashboard. The same fallback keeps the icon when every subscription is snoozed at once, so the panel always stays openable. Stars follow your Customize order — Always Visible metrics first, then On Demand ones. A metric can be starred whether it's Always Visible or On Demand. Multiple Claude and Codex accounts remain separate provider cards inside the same panel. Codex account values remain separate in the strip but share one provider mark. When an account moves from a family ID to an account-specific ID, its existing family pins carry over once, even when the old family card is no longer active; later explicit unpins are preserved.

A bounded count meter carries a compact unit in the strip when the unit is the only thing that makes the number meaningful — an hours balance reads `30h`, not a bare `30` — while percent and dollar meters stay as they are. Units that would abbreviate ambiguously (sessions would collapse to `s`, which reads as seconds) keep their bare number instead.

Freebuff's Daily Hours pin shows only **active session timers**, using each session's actual expiry time. Every live session stays under the one Freebuff mark. Two timers stack. A third or fourth sits beside that pair, so the strip stays the same height as the other providers. Daily reset times, remaining allowances, balances, expired sessions, and unoccupied purchased hours do not appear beside those timers. The countdowns update each minute and disappear when no sessions remain active.

Claude and Antigravity meters disappear from the menu bar when their saved reset time is more than five minutes past, until a fresh value arrives. Open the dashboard to see the last known value and any refresh warning.
