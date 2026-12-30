# Freebuff

On macOS, public QuotaBar builds show measured Freebuff Desktop token usage and previously
saved receipts. Freebuff starts off on a new install; turn it on in Customize. Without a
local quota recipe, the card displays saved measurements. To enable live quotas and session
timers, add a [custom provider quota recipe](../cli.md#custom-provider-quotas-on-macos).
QuotaBar uses the existing Freebuff sign-in. Hosted history also needs the existing
`quotabar.freebuffHostedDetail` preference, which defaults to off.

## Saved History

Token Speed on macOS and Windows uses the saved Freebuff catalog (`freebuff-model-identities.json`)
to look up older model IDs for Freebuff and custom bundles registered as `freebuff`, `freebuff-…`,
or `freebuff_…`. Windows Usage History uses the same saved catalog for Freebuff model names while
preserving recorded model IDs. Until a catalog has been saved, both apps use a built-in list of
Freebuff model names. An ambiguous match leaves the recorded ID intact. On either desktop,
you can [inspect and name a model](../dashboard.md#model-names) even when no catalog entry is available.

Desktop token counts come from local assistant-message metrics and separate mission-manager
receipts. QuotaBar reads only the usage fields. It opens the project databases read-only using
the in-process Rust SQLite reader. After a database write, a small fingerprint computed inside
SQLite verifies whether the usage rows changed: unchanged rows reuse the derived turns without
rereading the whole history, and changed usage is reread and rebuilds the totals. A local or
hosted row whose stored usage JSON reaches the Swift fold and cannot be parsed is skipped and
logged; SQLite filters malformed manager receipts before that step. The rest of the history still
counts, and a present count that is not a valid number still fails the scan.

Previously saved hosted receipts are used when they match the existing local Freebuff CLI
login. QuotaBar checks that match locally. A missing login or incomplete receipt leaves the
displayed usage a lower bound. Usage estimates apply public API prices to measured tokens;
Freebuff's actual allowance and charges use Freebucks.

Opted-in hosted history shares the local history window of up to ten years. Saved receipts live
in an app-owned SQLite store next to the older JSON cache file: the first launch after upgrading
moves the JSON receipts into the store in one step and keeps the JSON file as a fallback if the
store ever cannot be opened. Each finished chat is saved as soon as it is read, so a failure
partway through a refresh never loses the runs already measured, and there is no fixed limit on
how many runs can be kept. A run a newer refresh excludes or lets expire stays removed even if an
older refresh finishes late. Saved receipts are read in bounded pages with a consistency check;
if another refresh keeps saving through every retry, QuotaBar keeps the previous complete totals
instead of mixing rows from different moments. Only new or changed chats are read, a few at a
time, and a chat that can't be read doesn't hold back the others. Incomplete receipts are retried
after five minutes at
first, then less often as the run ages, down to once a week.

One honest limit remains: a refresh still loads every saved receipt into memory to build the
totals, so a very long history costs memory while it folds even though storage itself is
unbounded within the ten-year window.

Runs in a cloud box leave no files on your Mac. When hosted history is on, the routine quota check
also notices an active session or new spend, and QuotaBar reads the new receipts at most every
15 minutes. A run's tokens appear after Freebuff publishes its receipt. With history scans set to
on-demand, QuotaBar waits for you to refresh.

While a run is still in flight, a local TPS feeder can already have measured more of its output
tokens than the hosted receipt reports. If that feeder writes its steps through
`quotabar provider receive`, QuotaBar uses the larger count for that same run. The feeder must
use `<hosted run id>[:<step id>]` as the `responseId`, where the hosted run id is the id the
history API reports for the run; any other form never matches. Runs the hosted history does not
know are never imported from that ledger. Steps are matched by run id: a step recorded under
several subscriptions is counted once, and a run id seen under more than one provider is left
alone, so another account's activity cannot raise this card's totals.

On macOS, QuotaBar matches an active session to its chat title from the local project databases. If a
database has no match, QuotaBar searches it again only after it changes.

## Windows

QuotaBar for Windows and Linux shows measured tokens for Today, Yesterday, and Last 30 Days. It
does not show Freebuff limits, hours, or sessions.

You do not need to sign in. QuotaBar reads Freebuff Desktop's history on this PC from
`~/.config/freebuff-desktop` and, on Windows, `%APPDATA%\freebuff-desktop`. Nothing is sent anywhere.

Desktop history updates whenever its files change. A turn without its own model uses the model
chosen for its chat.

If you are also signed in to the Freebuff CLI, turning Freebuff on or running a full refresh adds
runs that happened in a cloud box.
An expired CLI login is skipped, and the tokens from this PC stay visible.
If a recent Desktop manager receipt or assistant-message metrics record is unreadable, valid
measured tokens stay visible with an incomplete-history warning. If no measured usage remains,
QuotaBar reports an unreadable history rather than zero tokens.

| Card says | What to do |
|---|---|
| No Freebuff usage on this PC yet | Use Freebuff Desktop, then refresh. |
| Freebuff's history on this PC could not be read | Refresh again. If it stays, attach the QuotaBar log to an issue. |
| Usage history is incomplete | Some runs have no final token count yet, so the totals may be low. |

Tokens used only in the Freebuff CLI are not saved on the PC in a form QuotaBar can count.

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
