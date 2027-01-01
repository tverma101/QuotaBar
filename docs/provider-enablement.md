# Which Providers Are On

How QuotaBar chooses its starting provider cards and how you turn on the rest.

## First install

A fresh install starts with Claude, Codex, Grok Build, and any registered Codex account cards on. If the bare Claude card ID is unavailable because of saved account history, its preferred account-scoped card carries the Claude default. Every other provider starts off and stays off until you enable it in **Customize**. When you open Customize, QuotaBar checks supported local credential sources and marks matching provider rows. These checks stay on this Mac and never turn a provider on. See [Dashboard § First launch](dashboard.md#first-launch).

## When an update adds a new provider

An update can add new provider cards to QuotaBar, but they remain off until you enable them in **Customize**. The next time you open Customize, local setup discovery includes the newly supported providers. Installing or signing in to the provider's own app never changes your QuotaBar provider selection.

## When you add a provider card

A [provider card](provider-cards.md) you add yourself starts on, because adding it is the choice. If you turn it off, it stays off.

## Your choices always stick

Everything you set in Customize — providers on or off, metric layout, menu-bar stars — carries across updates untouched. Newly shipped optional providers are added to Customize but never turned on automatically.

On Windows, Customize checks each time it opens and labels a provider that is off but present on the PC **Setup found**. It looks only for the provider's usual files and settings, never reads the login, and never turns the provider on.

Cursor setup discovery includes the Stable CLI login file, even without an IDE database. Nightly needs its own database and never borrows the Stable login. Hermes follows the same selected database as refresh and gateway accounting: an explicit `HERMES_HOME` suppresses default locations, including when that selected database is missing.

OpenRouter and Z.ai setup hints use the same native and compatibility config locations and API-key environment aliases as refresh. Finding a config file does not verify its contents; an empty or damaged file may still need repair before refresh succeeds.

The **Rescan** action in Customize checks again after you install or sign in to a provider. A row marked **Setup found** means QuotaBar found a local setup source; the provider still needs to be enabled by you and may need a refresh or additional configuration.

The **Reset All Customization** button at the top of the Customize provider list restores the default set — Claude (using its preferred account-scoped card if needed), Codex, Grok Build, and registered Codex accounts — and turns other providers off. It asks for confirmation first. See [Dashboard](dashboard.md) for the metric side of that reset.

## How it works (for the curious)

The app persists provider choices and legacy discovery metadata:

- **Enabled providers** — the providers currently on. Dashboard cards, refreshes, the menu bar and notifications follow it. Total Spend and History also keep a turned-off provider's saved usage while **Show Turned-Off Providers** is on (the default) and the provider’s **Show Saved Usage** is on in Customize; those settings only change whether saved history appears in totals and history, never dashboard cards or what is refreshed or saved.
- **Known providers** — every provider this install has seen. Newly registered providers stay off until you enable them. Old pending credential-probe records from earlier builds are discarded.
- **Local setup discovery** — opening Customize runs the providers' local-only `hasLocalCredentials()` checks. Results are held in memory for the current app session, used only for row hints, and never change enabled providers.

Routine startup reads OpenCode's Go-key inventory only while OpenCode is enabled. Enabling it rebuilds the account-specific meters from its configured keys; opening **OpenCode Go Keys** in Customize or making an explicit CLI request also reads that inventory for the requested action.

The one-shot CLI applies the same settings migration and fresh-install defaults before it selects providers. A named request can refresh that provider for the current command, while OpenCode's related Claude, Codex, and Hermes scans still follow their saved enablement.

When every Claude card is off, startup skips Claude Desktop organization discovery and its Safe Storage
read. Turning a Claude card on rebuilds the account list before the replacement dashboard appears. If
that action enabled the generic Claude fallback and discovery replaces it with account-scoped cards,
QuotaBar carries the enablement to the preferred account card unless that card was explicitly turned off.

The settings migration preserves recorded Customize choices and enabled provider cards that can be identified from saved account records. It keeps currently enabled core defaults and turns off optional cards that older versions enabled only through credential detection. Freebuff stays on when it was already enabled. If an older settings format left an optional card's choice ambiguous, that card stays off unless a Customize choice was recorded.
