# Codex

Tracks your ChatGPT/Codex subscription limits using the login from the Codex CLI.

## Local ChatGPT History Sources

Register non-subscription ChatGPT adapters or other Codex-compatible homes through the CLI:

```sh
quotabar provider history set chatgpt --name ChatGPT \
  --home ~/.local/share/my-chatgpt/codex-home \
  --home ~/.local/share/my-other-chatgpt/codex-home
quotabar provider history list
quotabar provider history set chatgpt --name "My ChatGPT"
quotabar provider history set chatgpt --cost estimates
quotabar provider history remove chatgpt
```

Each home contains `sessions` or `archived_sessions` with native Codex JSONL logs. Sources
start enabled after explicit registration and share the existing Codex card while **Combine
Accounts on Dashboard** is on. Their tokens and estimated dollars join Usage History; measured
responses join Codex's Token Speed, including model and history views. Dollar estimates use the
shared model pricing catalog, including cached-token rates, and represent API-equivalent value,
not billed spend. Estimates are on by default; `--cost none` keeps tokens only and `--cost estimates`
restores dollar estimates. Unknown models keep their tokens and show missing pricing instead of
invented costs. Sources add no subscription meters or sign-in actions, and QuotaBar never reads
their credentials or requests subscription usage.

Names, folders, and cost modes are saved in `~/.quotabar/codex-history/`. CLI changes apply to the running
app without rebuilding or restarting. Repeating `set` keeps the source's stable identity and
customization; omitted fields stay unchanged, and supplied `--home` values replace its folders.
Canonical duplicate homes are counted once, including homes already owned by a subscription card.
Each source ID has its own usage breakdown row. Use different source IDs for separate adapters;
multiple `--home` values on one source combine into one row. The Codex card still stays combined.
Breakdown rows only appear for sources with usage in the selected period.
Removing a source stops future reads but keeps saved history; use `quotabar customize history`
to include or exclude retained totals. T3 Code providers work through the same registration commands.

## What it tracks

| Metric | Meaning |
|---|---|
| Session | 5-hour rolling window usage |
| Weekly | 7-day window usage |
| Spark / Spark Weekly | GPT-5.3-Codex-Spark model limits — a 5-hour and a weekly window. Hidden when Codex does not return those optional limits; if returned, they appear below the "show more" caret by default |
| Rate Limit Resets | On-demand rate-limit reset credits, shown as a count (e.g. `2 available`) with a colored dot for the soonest expiry; hover the value for a timeline of each credit's expiry |
| Extra Usage | Flex credits, shown verbatim as dollars + credits (e.g. `$31.84 · 796 credits`); hidden when Codex omits the balance |
| Today / Yesterday / Last 30 Days | Local spend, as cost, tokens, or both (see below) |

When Codex reports your plan name, QuotaBar shows it beside the provider name.

### Quota movement on macOS

Session and Weekly can show when the meter has been moving faster or slower than usual for similar
local work. Each account and window learns separately. QuotaBar first needs six comparable intervals
and then three intervals that confirm the change. Each interval needs at least five percentage points
of meter movement. With lighter, interrupted, or mixed usage, the line can stay hidden indefinitely.

QuotaBar compares nearby meter readings with the local work between them. It keeps uncached input,
output, cache reads and writes, and reasoning separate. Reasoning already included in Codex output
only counts once. Model prices weight the comparison, and it separates work with different models,
effort settings, or service tiers. These are workload estimates, so a change describes what this Mac
observed. Activity on another device or on the web can also contribute to a faster meter.

T3-launched Codex turns can already appear in the Codex logs. QuotaBar matches T3’s native thread and
turn IDs and uses the provider’s token counts when both sources describe the same work. A separate T3
or CodexRouter record can contribute when it identifies the serving account and has enough usage and
workload detail. An ambiguous or unmeasured turn can make the comparison stay quiet. QuotaBar does
not assign that turn to the tool that launched it or to the account that opened the conversation.

The comparison runs during the normal refreshes without a new request to Codex. Quota samples and
findings stay on this Mac in a bounded rolling cache. Encounters with a reset, a plan change, a stale
reading, a gap across sleep, or evidence that arrived late can interrupt learning. Embedded rollout
percentages can be retained for history, but the comparison on the dashboard uses live meter reads.

## Where credentials come from

Sign in once with the Codex CLI (`codex`); QuotaBar reads the same auth files (`$CODEX_HOME` respected) with a keychain fallback. Tokens refresh automatically and return to the same source. If Codex rotates a refresh token while a usage refresh is being canceled, QuotaBar saves the new token before stopping the rest of that refresh. Keychain lookups are scoped to the exact Codex home selected for that card, so another profile's `Codex Auth` item cannot be selected accidentally. QuotaBar verifies the saved account identity before loading limits but does not store a copy of the credential or log credential material.

If an existing Codex auth file cannot be read or parsed, QuotaBar keeps the provider visible and reports a credential access/configuration problem instead of recording a false “not logged in” result.

## Registering another account

Open **Customize → Codex → Manage Accounts → Add Codex Account…**. QuotaBar creates a separate Codex home under its application-support directory and launches the official `codex login` browser OAuth flow directly with that home selected. Complete the browser approval; QuotaBar stores only the home path, never the credentials, and only registers it after Codex produces identifiable account metadata. QuotaBar then reloads its provider catalog and builds the separate usage card in the same session. Multiple registered Codex accounts appear as one pooled dashboard card (turn off **Combine Accounts on Dashboard** in the same section to give each its own card) inside the shared QuotaBar menu-bar panel alongside other enabled providers such as Cursor; QuotaBar keeps one status item so accounts never look like duplicate apps. Existing family-level menu-bar pins are copied to a newly discovered account once so the account card starts with the existing layout; removing that new pin later is respected.

Your login works for the card this way: QuotaBar reads the account's own Codex home and, while that home's credential is alive, uses it. If the router pool's stored session for your account is stale or revoked (the router only rotates it while it is running), QuotaBar falls back to the same account's CLI session at `~/.codex/auth.json` — the file `codex login` maintains — instead of showing a dead card. A different account's CLI session is never borrowed; the fallback is identity-checked like every other source.

The pooled card flags an exhausted Weekly limit even when that account's Session meter has room left. The **Resets** row groups connected accounts' reset credits. Select an account to see its own credits and expirations.
The pooled card's spend periods and usage trend include local history from all accounts shown on the card.

QuotaBar keeps verified Free accounts linked in the background for 30 days. Their quota meters and
menu-bar rows stay hidden. Their saved usage still counts in Usage History and Total Spend, including
after the link expires. If QuotaBar detects an upgrade before expiry, the account returns to the
dashboard with its saved layout. At expiry, the link stops checking the account. Use
`quotabar accounts list` to see its expiry or `quotabar accounts restore codex
<account-id>` to check an expired link again. QuotaBar leaves the Codex login and files in place.

With two or more Router account homes, each account scans the shared `~/.codex` tree for rollouts tagged with its own creator ID. Only the default login includes untagged files. This includes direct sessions that bypass Router, even when their account has no rollouts in its private folder.

Registered homes are included even when login-shell environment capture is temporarily unavailable, so a cold or failed shell capture does not hide an account registered here.

If you already authenticated a custom Codex home, use **Use Existing Codex Home…** and select the directory containing its `auth.json`. The existing `OPENUSAGE_CODEX_HOMES` environment variable remains supported for scripted setups. Registered homes and environment homes are merged and normalized, while PR 92's identity checks still collapse duplicate homes for the same account and reject unattributed credentials.

## The spend tiles

QuotaBar reads finished Codex rollouts in `.jsonl.zst` archives under `sessions/` and `archived_sessions/`. For shared Codex homes, it reads only the start of each archive to identify the account and remembers the match for unchanged archives. Each account keeps a separate scan cache so refreshing one account does not evict another account’s parsed records. Within a worker, QuotaBar can also reuse daily totals while the rollouts, pricing, and reporting window remain unchanged. No separate `zstd` installation is needed.

Native Codex session rollouts remain the primary local source. FCC-routed Codex requests are also folded
from the local FCC usage ledger (`~/.fcc/usage.db`, or `FCC_USAGE_DB`) when its request-start account
fingerprint exactly matches this card's Codex account id. This covers a registered Codex home with no
native session JSONL. Historical FCC rows without a fingerprint remain un-attributed rather than being
guessed onto an account.

Rows dated more than five minutes ahead keep the last-good history until the clock catches up or the
source changes. Rate-limit-only pings — `token_count` rows with a null usage payload — are skipped
silently. Damaged records are skipped and the card warns that the readable subtotal may be low. A
source that cannot be read completely keeps the last-good history.

Today / Yesterday / Last 30 Days are computed **locally**: QuotaBar reads the Codex CLI's session rollouts under `~/.codex/sessions/` and `archived_sessions/` (or `$CODEX_HOME`) itself. Finished `.jsonl.zst` rollouts count on macOS and Windows. QuotaBar counts a plain and compressed copy of the same rollout once. Symlinks are followed, so a Codex home linked into a synced location (say, a Dropbox folder) is read all the same. Codex usage from the [pi](https://github.com/earendil-works/pi) coding agent counts too: QuotaBar reads pi's session logs under `~/.pi/agent/sessions/` (or `$PI_CODING_AGENT_SESSION_DIR`) and folds any Codex usage there into the same tiles and trend. If a pi row is dated more than five minutes ahead, only that card's pi history is held back (keeping its last good values); pi rows for other cards keep updating. pi records its own per-message cost, so those dollars come straight from pi rather than being re-estimated. Days are grouped in your Mac's local time zone, so they line up with your own calendar. Each period is one tile showing cost and tokens together (`$4.08 · 1.2M tokens`); a day with no usage reads **No data** rather than a misleading `$0.00 · 0 tokens` — the same as every other spend-tracking provider. The live Session and Weekly meters are unaffected. The dollars are estimated from token counts at API rates using the shared [model pricing](../pricing.md); sessions that ran on the fast/priority service tier — as recorded in each session's own log — use the fast rates for exactly those turns. Older logs without tier metadata, and everything else, price at standard rates; the current `config.toml` setting is not consulted, so flipping the tier never reprices past days. Auto-review usage keeps its `codex-auto-review` name in the model breakdown, while its cost uses the dated model fallback available for that event. The token counts themselves are measured. Event totals are differenced against the previous event; last-only events add their measured input/output deltas, while a later positive reported total remains authoritative. A disagreement with component deltas keeps the token count but marks cost incomplete. Subagent and forked sessions copy their parent session's token history into their own log; QuotaBar recognizes those copies and counts each token once, no matter how many subagents a session spawns. No log data leaves your Mac.

CodexRouter turns are read from its local `usage-events.jsonl` ledger and gzip archives. Older turns without account tags count once with the shared Codex home’s history. The home is a grouping choice for those turns and does not identify the original login. The Codex card leaves turns served by OpenCode to the OpenCode card, so the two cards do not count the same request twice. When a row has estimated input or its reported total does not match measured input plus output, QuotaBar keeps the reported tokens but marks that row's spend and public-rate estimate incomplete. Malformed provider or service-tier metadata also prevents attribution or cost from being guessed. Production scans keep a compact parsed-event checkpoint. An unchanged ledger reads no event bytes; growth reads only the appended bytes. Rotation, truncation, changed attribution, source-revision drift, or an advanced accounting window rebuilds the affected totals. Reused checkpoints are tied to the ledger's current revision. The first scan after a checkpoint format change rebuilds it once. The Rust fold keeps its priced result only while the same ledger revisions, aliases, pricing inputs, calendar zone, and time bounds remain valid: unrelated catalogue changes keep it valid, while changes to a used rate, alias, or dated fallback rebuild it. Native session history fills missing day/model rows, even when the router observed a different model that day. If both sources report the same model on the same day, the router row takes precedence because the ledgers have no shared request ID; independent same-model usage can therefore be undercounted. A daily API-rate estimate is marked incomplete when sources contribute different models to the same day, because neither estimate can be safely split by model. Configured Router and FCC ledgers must be read and validated before combined history is replaced. Malformed native `token_count` data, missing required counters or timestamps, invalid measured counts, oversized JSONL records, mid-scan changes, or read failures keep the last-good history; the built-in optional Router ledger may be absent and contribute no rows. Configured FCC path aliases that resolve to the same database are scanned once. A default-card fold-only refresh waits for a resolved account identity before replacing history.

History also reads the gzip archives beside the active Router ledger, so rotating old turns out of the active file no longer removes them from QuotaBar. Archived turns follow the same account and OpenCode attribution rules as active turns. If rotation is in progress or an archive is unreadable, QuotaBar keeps the last complete history and retries.

Successful passthrough requests that did not start a generation do not make the day's token history partial. A generation that started but has no measured usage still marks the day partial.

Router requests with a valid non-success status are ignored even when their usage fields are malformed.
A successful row with no usage fields is only treated as a measurement gap when a generation stream
actually started (the router's response-start marker). Native image and search passthrough requests
carry no such marker and never could report tokens, so they are excluded rather than flagging the day
partial; a started stream that reported no usage still marks its day a lower bound.
Malformed Router events with unambiguous account stamps for another Codex card do not block this card;
matching, unscoped, or conflicting events still keep its last-good history.
A reported zero Router total cannot erase a positive token component: QuotaBar derives it only when both
measured input and output are present, and otherwise keeps the last-good history as incomplete.

Codex history scans follow the shared [CPU limits](../refreshing.md#cpu-limits-for-scans). The first compact router fold for a new or invalidated ledger cache skips the app's own pacing so a large cold scan does not repeatedly hit the 120-second provider deadline. Later unchanged refreshes reuse the summary without reading event bytes. Cancelled scans discard partial totals but never the persisted compact cache: a deadline cancellation or transient read failure keeps the aggregate and serves last-good data, so the next refresh tail-reads instead of cold-rebuilding.

Run `script/measure_token_accounting.sh` on an isolated Mac to check the event-cache path with three raw/paced pairs. The fixed medium fixture has 8,192 rows / 3,276,800 bytes, two accounts, and a 4,096-event append burst. It verifies exact tokens, cold indexing, persisted-cache hydration, unchanged refreshes, and append work. Override `QUOTABAR_TOKEN_ACCOUNTING_REPEATS` to change the pair count. All pairs run even after a failed assertion, and any failed pair makes the command fail.

The production compact-cache check is separate: `QUOTABAR_PRODUCTION_ACCOUNTING_BENCH=1 swift test -c release --disable-swift-testing --filter ProductionTokenAccountingEfficiencyTests`. It covers Codex and OpenCode's router share, verifies twenty unchanged refreshes read zero ledger bytes, and checks append totals and byte counts. These benchmarks use XCTest; the regular full suite still runs both testing libraries. These synthetic workloads do not read or upload local usage history and do not establish an app-wide instantaneous CPU ceiling.

For supported GPT-5.4, GPT-5.5, and GPT-5.6 models, requests above 272k input tokens use OpenAI's long-context rates for the whole request. Daybreak Blue usage is priced as GPT-5.6 Sol, matching OpenAI's published alias and Daybreak pricing. Cached input uses the published cache-read discount when the pricing source provides one; otherwise it is estimated at the full input rate. Fast/priority estimates use each model's published Codex multiplier (for example, GPT-5.5 uses 2.5×); model names ending in `-fast` are normalized to their unscaled base rate before that multiplier is applied once.

## Troubleshooting

- **FCC-routed spend is missing** — the registered Codex home may have no native session JSONL because
  the request ran through FCC. Only newly fingerprinted FCC proxy rows can be assigned to a card;
  historical account-unidentified rows are intentionally not guessed.

- **"Not logged in" or an expired Codex sign-in** — click **Sign In** on the affected card and finish in your browser using the same ChatGPT account that home belongs to. Browser OAuth finishing is only the first step: QuotaBar then verifies the saved sign-in in that exact home, including its scoped Keychain item when present, before refreshing the card. If verification only needs another local read or network retry, the card offers **Retry** instead of making you sign in again. Retry rechecks the saved credential only when that is the problem; otherwise it directly retries loading limits through that account's own credential homes. Select **Retry** to let macOS ask for access to the account's Codex Keychain item, and choose **Always Allow** if you don't want to be asked again. A different account or malformed sign-in still requires **Sign In**. QuotaBar does not copy or log the credential, and you do not need to delete or edit auth files as a first step. To add a different account or import an existing home, use **Customize → Codex → Manage Accounts**.
- **API-key-only setups** can't read subscription usage — sign in with your ChatGPT account instead.
- **Spend tiles show "No data"** — QuotaBar found no Codex session logs in the last 30 days. If your Codex home lives somewhere custom, set `CODEX_HOME` so both the Codex CLI and QuotaBar look in the same place.

## Under the hood

In addition to the official Codex usage request, the spend scan reads FCC's local ledger read-only and
metadata-only. It filters `provider_id = openai`, `source = fcc_proxy`, and the exact fingerprint
derived from the card's account id; prompts, responses, keys, and historical un-attributed rows are
never read or assigned.

`GET https://chatgpt.com/backend-api/wham/usage` with the Codex OAuth token; refresh via `auth.openai.com`. A 401/403 triggers one token refresh and retry. Session and Weekly are classified by each usage window's duration rather than by its primary/secondary slot. This matters when Codex temporarily removes one limit and moves the remaining weekly window into the primary slot. Payloads without a recognized duration retain the primary-as-Session and secondary-as-Weekly compatibility fallback; response headers fill percentages missing from the corresponding window.

Spark and Spark Weekly come from the same response's `additional_rate_limits` array — model-specific limits that reuse the duration-based Session/Weekly classification. QuotaBar surfaces the entry whose name identifies GPT-5.3-Codex-Spark as those two meters; accounts without the limit simply omit the entry, so the rows stay hidden unless you explicitly enable them in Customize. Other model limits in that array aren't shown.

QuotaBar preserves Codex's reported `used_percent` verbatim. If the API reports 1% used for an untouched window, the app shows 99% left; if it reports 0%, the app shows 100% left. Codex rows use the normal reset label rather than inferring a special "Not started" state. Burn-rate pacing still waits until enough of the window has elapsed to make a useful projection.

The "Rate Limit Resets" row shows the on-demand reset-credit count, e.g. `2 available`, with a colored dot for the soonest credit's expiry — blue beyond a week, yellow within a week, red within 48 hours. QuotaBar also makes a best-effort `GET https://chatgpt.com/backend-api/wham/rate-limit-reset-credits` call when the usage request succeeds, even if the usage body reports zero available credits — the dedicated endpoint supplies the authoritative count and lists each credit's expiry — and surfaces those in a popover when you hover the value: a timeline of each reset, soonest-first — a numbered color dot, the exact expiry time (`Jul 12 at 5:30 PM`), and the countdown to it (`12d 18h`) on the trailing edge. When no credits are available it reads `0 available` and the popover shows `You have no rate limit resets`. When the usage request fails, QuotaBar skips the dedicated call. If the dedicated call fails, the row falls back to the count embedded in the usage body (`rate_limit_reset_credits.available_count`); since that body carries no per-credit expiries, the popover states the count (`N available`) and notes that expiry times are unavailable rather than implying there are none.

### Using a reset from the popover

You can also spend a reset credit right from that popover — the same claim the Codex CLI's "Usage limit resets" picker performs. Hover a credit in the timeline and a **Use** button appears; clicking it expands that credit into an inline confirmation ("Immediately reset your usage limits. This can't be undone.") with **Reset** / **Cancel**. Confirming claims that exact credit and immediately resets your 5-hour and weekly windows; the app then refreshes Codex so the meters and the remaining count reflect it before the success line ("Reset claimed. Enjoy!") appears.

On Windows, an additional account's reset claim only uses that card's credentials. QuotaBar does
not retry a rejected claim under another login or submit a claim for an expired credit.

To add another Codex account on Windows, open **Codex Accounts** in General Settings and choose
**Sign In to Codex** or **Use Existing Codex Home**. Browser sign-in needs the official Codex
executable available on PATH. Codex writes its own login to a separate home; QuotaBar connects the
home only after it identifies the signed-in account. Removing the card does not delete the home
or its history.

If a registered Windows login expires, QuotaBar can still show measured tokens from that
account's own local logs. Sign in again to see current limits. QuotaBar checks the account
before and after reading the logs and drops the result if the login changes. With **Save History**
on, these local totals also remain available in History. An expired login creates no quota sample.

**Auto-Use Expiring Codex Resets** is off by default. When enabled in Settings, QuotaBar checks
verified Codex accounts and may use a matching credit in the final minute before expiry.
QuotaBar must be running and the computer awake. Attempts are tracked for each ChatGPT account
and credit so a retry can reuse its original request ID without spending a different credit.

Safeguards, because a claim is irreversible:

- Claiming from the popover is a deliberate two-click flow. Automatic claims require explicitly opting in.
- The first claim attempt matches one explicit credit against a fresh list. A retry reuses the account, credit, and request ID, even if a lost response means the credit no longer appears in the list.
- If the credit was meanwhile used elsewhere (CLI or web) the popover says it's no longer available and refreshes; if your usage doesn't need a reset, Codex refuses without spending the credit and the popover says so. After a claim resets usage, the remaining Use buttons disable ("nothing to reset") until the popover is reopened.
- Reset tries usable auth files first and reads Keychain only when no file credential is available or the API rejects the file credentials. It uses the same one-prompt Keychain permission as **Refresh Now** and follows the card's existing Keychain fallback setting; the scoped-home read added for sign-in and live quota does not expand which accounts may claim a reset.
- If no usable credential can be read, the popover reports a credential access problem; choose **Always Allow** in the Keychain prompt or check the Codex auth file, then try again.
