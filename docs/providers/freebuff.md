# Freebuff

On macOS, public QuotaBar builds show measured Freebuff Desktop token usage and previously
saved receipts. Freebuff is enabled by default and can be hidden in Customize. Without a
local quota recipe, the card displays saved measurements. To enable live quotas and session
timers, add a [custom provider quota recipe](../cli.md#custom-provider-quotas-on-macos).
QuotaBar uses the existing Freebuff sign-in. Hosted history also needs the existing
`quotabar.freebuffHostedDetail` preference, which defaults to off.

## Saved History

Desktop token counts come from local assistant-message metrics and separate mission-manager
receipts. QuotaBar reads only the usage fields. It opens the project databases read-only using
the in-process Rust SQLite reader. Verified unchanged projections reuse the existing accounting
cache, and changed usage invalidates that cache.

Previously saved hosted receipts are used when they match the existing local Freebuff CLI
login. QuotaBar checks that match locally. A missing login or incomplete receipt leaves the
displayed usage a lower bound. Usage estimates apply public API prices to measured tokens;
Freebuff's actual allowance and charges use Freebucks.
The saved receipt file remains available to scheduled scans while the Mac is locked after the first login.
When the app and CLI refresh together, each scan contributes its measured receipts to the same account's history.

Opted-in hosted history shares the local history window of up to ten years and is subject
to the receipt cache limits. Only new or changed chats are read, a few at a time, and a chat that
can't be read doesn't hold back the others. Incomplete receipts are retried after five minutes at
first, then less often as the run ages, down to once a week.

Runs in a cloud box leave no files on your Mac. When hosted history is on, the routine quota check
also notices an active session or new spend, and QuotaBar reads the new receipts at most every
15 minutes. A run's tokens appear after Freebuff publishes its receipt. With history scans set to
on-demand, QuotaBar waits for you to refresh.

On macOS, QuotaBar matches an active session to its chat title from the local project databases. If a
database has no match, QuotaBar searches it again only after it changes.

## Windows

The Windows Freebuff provider has its own plugin and settings. Active Sessions counts
occupied sessions and shows their expirations in UTC. Unused Desktop purchases are excluded.

## Headless Check

Use `quotabar freebuff --diagnose --force` on macOS for normalized saved usage and coverage
warnings. The command omits login tokens and conversation text.

## Source references

- [Freebuff session and usage types](https://github.com/CodebuffAI/freebuff/blob/main/common/src/types/freebuff-session.ts)
- [Freebuff hosted history API](https://github.com/CodebuffAI/freebuff/blob/main/common/src/desktop-cloud/history.ts)
- [Cumulative hosted token receipts](https://github.com/CodebuffAI/freebuff/blob/main/common/src/desktop-cloud/turn-metrics.ts)
- [Freebuff authentication](https://github.com/CodebuffAI/freebuff/blob/main/cli/src/utils/auth.ts)
- [Freebuff Keychain token store](https://github.com/CodebuffAI/freebuff/blob/main/cli/src/utils/auth-token-store.ts)
- [Freebuff config directory](https://github.com/CodebuffAI/freebuff/blob/main/cli/src/utils/config-dir.ts)
- [Freebuff hours conversion](https://github.com/CodebuffAI/freebuff/blob/main/common/src/util/freebuff-hours.ts)
- [Freebuff model catalog and Fast-mode pricing notes](https://github.com/CodebuffAI/freebuff/blob/main/common/src/constants/freebuff-models.ts)
- [Freebuff legacy model identity contract](https://github.com/CodebuffAI/freebuff/blob/main/common/src/types/freebuff-model-catalog.ts)
- [DeepSeek model prices and peak-hour schedule](https://api-docs.deepseek.com/quick_start/pricing/)
