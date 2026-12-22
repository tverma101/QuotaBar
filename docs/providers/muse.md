# Muse Code

QuotaBar reads local Muse Code completions and separately reported memory reminder and context
compaction tokens. The same receipt counts once, and usage with no recorded model appears under
**Unattributed**. QuotaBar starts with the standard Muse data directory
(`$XDG_DATA_HOME/muse/sessions` or `~/.local/share/muse/sessions`). If that directory has no recent
usage, it checks the Muse homes in T3 Code's local cache. Muse already includes reasoning in its
output count, so QuotaBar doesn't add it again.

On macOS, the card also estimates what those tokens are worth at
[Meta's public API prices](https://dev.meta.ai/docs/pricing-rate-limits):

| Model | Input | Cached input | Output |
| --- | --- | --- | --- |
| Muse Ember 1.1 | $0.07 | $0.002 | $0.35 |
| Muse Ember 1.0 | $0.10 | $0.004 | $0.50 |
| Muse Ember 1.0, prompts over 200K tokens | $0.30 | $0.012 | $1.50 |

Prices are per million tokens. Each request is priced on its own prompt size, and a long prompt bills
at the higher price for the whole request. Meta serves Muse Ember 1.1 free through December 15, 2026
(Pacific time). QuotaBar uses the normal price for those days too, so the estimate shows what the
usage is worth, not what Meta charged. Unattributed tokens have no model, so they stay unpriced and
the day's cost is shown as a partial amount.

Use `quotabar scan muse-folders set <sessions-folder> ...` to add other Muse Code session folders.
QuotaBar saves the list in your local settings and counts copied receipts once across sources.
Use `quotabar scan muse-folders` to list the saved folders, or `quotabar scan muse-folders set`
with no folders to clear the list. The usual Muse and T3 Code discovery keeps working.

In automatic history mode, changes to Muse session logs queue a Muse-only history refresh at
most once a minute while the panel is open or a Muse spend metric is pinned to the menu bar. Behind
a closed panel the refresh runs at most every 15 minutes, and opening the panel picks up waiting
changes within a minute. Tool output, review logs, and hidden index folders do not trigger or enter
history scans. On macOS, unchanged history reuses its completed daily totals across refresh workers,
validated against the discovered session file revisions, day window, time zone, pricing, and bridge
settings. When a large session log grows, it can resume from its last completed line across refresh
workers after checking the file's identity and sampling its earlier contents.
QuotaBar also catches up once when it starts or when you enable Muse. On-demand mode keeps history scans manual. These scans leave any saved quota meters in place.

Usage from the OpenCode app stays with OpenCode. If you run a separate Muse-to-OpenCode Go bridge,
set `QUOTABAR_OPENCODE_MUSE_SESSIONS` to its dedicated sessions directory so the same logs are not
counted in both cards.

Sign in to Meta through the Muse Code CLI, then turn on **Muse Code** in QuotaBar's Customize
screen. The card shows the subscription's **Session** (5-hour) and **Weekly** limits. It is
separate from OpenCode: Muse models billed through an OpenCode API key still count toward
OpenCode, not this card.

QuotaBar runs the installed Muse Code CLI (1.4.13 or newer) with `muse usage --json` and auto-update disabled. The command does not run a model turn. QuotaBar does not read the Keychain, copy your login, or fetch a separate API key. If Muse does not report an allowance or a window, QuotaBar does not invent a meter.

On macOS, Customize marks Muse Code as set up when you are signed in to the CLI or when it finds local
session history.

On macOS, Session, Weekly, Today, and 30 Days are enabled by default. On Windows, the Muse Code
card shows local token history for Today, Yesterday, and 30 Days, without a cost estimate. Enable
the Windows card with `quotabar-cli.exe customize enable muse`, and configure additional local sessions with
`quotabar-cli.exe scan muse-folders set <sessions-folder> ...`.
