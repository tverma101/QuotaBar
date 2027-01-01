# Grok Build (Formerly Cursor)

Tracks your Grok Build plan usage using the desktop app login. QuotaBar keeps the `cursor` provider ID so existing layouts, history, and integrations still work. The separate [Grok](grok.md) card reads CLI billing and local sessions.

## What it tracks

| Metric | Meaning |
|---|---|
| Total Usage | Plan usage for the billing cycle (percent or dollars; included request count vs. cap on request-based Enterprise accounts); hidden if the response has model percentages but no aggregate total |
| Cursor Models | Usage percent for Cursor's own models. The pool is Grok 4.7, Grok 4.6, Grok 4.5, and Composer 2.5. Hidden by default when the plan response omits this breakdown |
| Other Models | Usage percent for other models. Hidden by default when the plan response omits this breakdown |
| Grok Bot | Grok Bot weekly usage percent and reset countdown; enabled by default |
| Extra Usage | On-demand spend; user-scoped when available, otherwise the team aggregate; shown as a meter when Cursor returns a limit |
| Requests | Optional copy of the included request count vs. cap for custom layouts; hidden by default when Cursor does not report a request cap |
| Credits | Credit balance left from grants and prepaid account balance; hidden when neither balance is available |

When Cursor reports your plan name, QuotaBar shows it beside the provider name.

Grok Bot has its own usage allowance, separate from Cursor's normal billing-cycle meter. Its widget
is enabled by default in Cursor's On Demand section. It uses your existing Cursor login, so signing
into the Grok CLI is not required.

## Where credentials come from

Just be signed into the Cursor app. QuotaBar reads Cursor's local state database for session tokens and uses Keychain as a fallback. When the database already has a usable token, optional Keychain reads are skipped, except when a free-plan account's token subject is needed to select the correct credential. Rotated Keychain tokens are saved under the current-user account and read back before legacy service-only entries. Nothing extra to install or configure.

A saved account credential added in Settings on Windows uses its own access or session key and optional refresh token. It does not read or overwrite the machine's local Cursor login, and it does not receive local Cursor history as a fallback. An extra account without its own saved credential fails closed.

A newer **Refresh Now** supersedes credential reads still queued by an older refresh, so they cannot
raise a late Keychain dialog or undo the newer action's grant.

When macOS blocks the sign-in, choose **Request Keychain Access** on the Grok Build card or in
**Customize → Provider Health**, then choose **Always Allow**. If a second Keychain item also needs
access, use the button again after the first request finishes.

### Encrypted Desktop Login

Newer Grok Build desktop versions encrypt their login with the **Cursor Safe Storage** Keychain
item. On macOS, QuotaBar decrypts the current access token and only reads it. It never renews or
rewrites that login. If macOS needs permission, use **Request Keychain Access**, then choose
**Always Allow**. When the token expires, open Grok Build so it can renew its login. If the login
can't be read or is rejected, QuotaBar tries the Grok Bot and Cursor CLI logins.

### Grok Bot login

If you sign in only through the Grok Bot app, QuotaBar reads Grok Bot's saved login when Cursor's
own database has no working login. Grok Bot encrypts that login with its **Grok Bot Safe Storage**
Keychain item. If macOS needs permission, use **Request Keychain Access**,
then choose **Always Allow**. Scheduled refreshes never open the dialog.

QuotaBar only reads this login. It never renews or rewrites Grok Bot's tokens, so it cannot sign
Grok Bot out. When the saved token expires, or Grok Build rejects it, open Grok Bot so it can renew
its login, then refresh. A renewed token is picked up on the next refresh. While Grok Bot's login is
waiting for permission or renewal, an expired Cursor CLI login without a refresh credential does
not replace that message.

## Spend history

Today, Yesterday, Last 30 Days, and Usage Trend come from Cursor's usage export. QuotaBar requests its current 30-day CSV window, so Usage History can include only the rows Cursor returns in that export. Cached history is stamped with a one-way hash of the selected Cursor account subject or credential; the stamp keeps each account's saved history separate, so a switch never overwrites it. QuotaBar uses exported token counts and shared model pricing to estimate cost locally. Daily estimates keep sub-cent precision as they roll up into longer periods. Only displayed amounts are rounded. Cursor may label Grok Bot work as a product (`grok-bot-*` or legacy `sand-*`) without naming its serving model. QuotaBar keeps those rows in measured token totals, folds them into one **Grok Bot** row in the model breakdown, and does not guess which model ran: their cost stays unpriced, the period's dollar figure shows a lower-bound (≥) marker, and the breakdown labels the product as unpriced. If a future export names the actual model, that model's row is priced normally. Hover over the spend value to inspect pricing coverage by model. The separate Grok Bot quota meter is unaffected. Genuine model rows such as `grok-4.7` continue to count and price normally. Cursor's export may occasionally arrive late, so the newest figures can lag behind current activity. Consecutive routine refreshes within five minutes reuse the last completed export when the account, local day, and pricing are unchanged — including across the short-lived history-scan worker — while **Refresh Now** always downloads a fresh export. If any row is malformed or contains a token count above 1 quadrillion, QuotaBar withholds that refresh's spend export rather than publishing a partial subtotal. A failed download, invalid export schema, or broken CSV structure likewise leaves spend history unavailable for that refresh. Each failure is recorded in the diagnostic log without including the exported usage data.

The export only reaches back 30 days, so QuotaBar keeps the older days it has already recorded, separately for each account. If a refresh cannot find your login, or you switch accounts, its usage stays on the Grok Build card. Grok Build is always one card and one row in Total Spend and Usage History: limits come from the account you are signed in to, and usage covers every account you have used. To leave out the earlier accounts, run `quotabar customize history "grok build" exclude`. Usage saved under a login that doesn't name its account stays out until a refresh verifies that login again, because it could be counted twice.

If the export rejects your login, QuotaBar renews the login and tries once more. If the export still fails, your limits keep updating, saved history stays, and Provider Health shows a notice.

In Usage History, Reported Only uses dollar amounts supplied in the export's Cost column and leaves missing amounts blank. Local estimates remain separate.

### Usage Without a Sign-In

On macOS, QuotaBar also checks both generations of T3 Code's saved account exports and Cursor SDK
runs in `~/.cursor/projects`. This includes older days and activity on a second Grok Build account,
even when the current login works. Shared requests are counted once across provider instances. An SDK
run is skipped when the export already covers that session and time.

For each day the card uses the larger of the combined saved accounts and the local total. It never
adds those two overlapping totals. If you exclude a saved account, QuotaBar also leaves out the
machine-wide copy because it can contain that account. Local costs are estimates. Reported Only
keeps the amounts and token coverage supplied by the account export.

On Windows and Linux, local usage is a fallback when the export is unavailable. Without it,
QuotaBar falls back to estimates from agent transcripts. Plan limits still need a working sign-in.

## Token Speed

[Token Speed](../dashboard.md#token-speed) times Grok Build model calls from T3 Code's provider
logs. Cursor SDK runs without those logs are timed across the whole run. No sign-in is needed.

## Enterprise and team plans

An organization seat can report a Pro plan while actually running on the Enterprise or Team
allowance. QuotaBar prefers the organization membership Cursor reports for your account, so the plan
badge shows Enterprise or Team instead of Pro. When the dashboard usage response leaves out Extra
Usage for such a seat, QuotaBar fills that single row from Cursor's usage summary and keeps the live
model-pool meters. Personal plans are never looked up there, and a failed or rate-limited lookup
leaves the remaining rows unchanged.

## Troubleshooting

- **"Not logged in" / token errors** — open Cursor and make sure you're signed in, then refresh.
- **"Session expired"** — Cursor no longer accepts the saved sign-in, so it can't be renewed. This happens when the login QuotaBar reads is old or came from a CLI you've since removed. Sign in again in the desktop app or the Cursor CLI, then refresh. Saved history stays in place and fills in again once the same account refreshes.
- **"Grok Bot's sign-in has expired"** — open Grok Bot so it can renew its login, then refresh QuotaBar.
- **"Couldn't read Cursor's local credential data"** — check that Cursor's state database and the login Keychain are readable, then refresh. A source that exists but cannot be read is reported separately from a missing login.
- **Some metrics missing** — Cursor omits fields depending on plan type. Missing aggregate totals, model breakdowns, and caps stay hidden unless you explicitly enable their rows in Customize.
- **Optional lookup failed** — Grok Bot, plan, credit-grant, prepaid-balance, and request-fallback failures stay nonfatal when primary usage is available. QuotaBar records fixed, credential-free reasons in the diagnostic log.

## Under the hood

The CSV reader scans UTF-8 bytes and decodes each field once. Quoted commas, embedded newlines,
escaped quotes, and Unicode text keep their original values; malformed exports still preserve the
previous history.

GLM 5.3 and GLM 5.3 Flash exports use both `glm-5.3` and `glm-5p3` spellings with Low, High, or Max effort suffixes. The pricing list resolves these names using [Cursor's published rates](https://cursor.com/docs/models/glm-5-3-flash), including its cache-read prices, so those rows contribute to the priced subtotal.

Connect RPC on `api2.cursor.sh` (dashboard usage and `DashboardService/GetSandUsageStatus` for Grok Bot), combined REST fallback at `cursor.com/api/usage` and `cursor.com/api/usage-summary` for Enterprise/team accounts, Stripe balance at `cursor.com/api/auth/stripe`, and the usage-events CSV export at `cursor.com/api/dashboard/export-usage-events-csv`. The fallback combines the included request allowance with structured percentages and user-scoped on-demand spend; neither REST response is treated as the whole account snapshot by itself. The primary dashboard usage request refreshes the token and retries once after a 401/403; optional endpoint failures stay nonfatal when the other fallback response is usable and are recorded in the diagnostic log. Per-day spend imputation uses exported token counts and the shared [model pricing](../pricing.md): OpenRouter automatically supplies exact public route rates when they match, while curated aliases and Cursor-specific rates handle names such as `auto` and `composer-*` that OpenRouter does not list. These values estimate public model-rate cost and can differ from Cursor's actual subscription or invoice totals.
