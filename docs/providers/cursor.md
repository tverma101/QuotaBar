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

Sign in to the desktop app. QuotaBar reads Cursor's local state database for session tokens and uses Keychain as a fallback. A free-plan login in the database may belong to a different account from the Keychain login. Scheduled refreshes read Keychain silently. Rotated Keychain tokens are saved under the current-user account and read back before legacy service-only entries.
The database tokens and plan are read together so a desktop account switch cannot combine details from two logins during refresh.

QuotaBar uses a valid access token for normal refreshes. If the token has no account subject, QuotaBar can silently use an already-readable refresh item to keep the same history identity as access tokens rotate. Rotation can request permission when the token expires or the service rejects it.
If macOS blocks the lookup needed to tell two accounts apart, QuotaBar shows the permission error and keeps the previously recorded history for the verified account.

A newer **Refresh Now** supersedes credential reads still queued by an older refresh, so they cannot
raise a late Keychain dialog or undo the newer action's grant.
When macOS blocks access to the Keychain sign-in, click **Request Keychain Access** on the Grok Build
card or in **Customize → Provider Health**. Choose **Always Allow** in the macOS dialog. If a second
Keychain item needs access, click the button again after the first request finishes.

<img src="../assets/screenshots/macos-grok-build-keychain.png" width="320" alt="Provider Health showing Request Keychain Access beside Grok Build">

### Grok Bot login

If you sign in only through the Grok Bot app, QuotaBar reads Grok Bot's saved login when Cursor's
own database has no working login. Grok Bot encrypts that login with its **Grok Bot Safe Storage**
Keychain item, so the first read needs permission: click **Request Keychain Access** and choose
**Always Allow**. Scheduled refreshes never open the dialog.

QuotaBar only reads this login. It never renews or rewrites Grok Bot's tokens, so it cannot sign
Grok Bot out. When the saved token expires, or Grok Build rejects it, open Grok Bot so it can renew
its login, then refresh. A renewed token is picked up on the next refresh. While Grok Bot's login is
waiting for permission or renewal, an expired Cursor CLI login in Keychain does not replace that
message.

## Spend history

Today, Yesterday, Last 30 Days, and Usage Trend come from Cursor's usage export. QuotaBar requests its current 30-day CSV window, so Usage History can include only the rows Cursor returns in that export. Cached history is stamped with a one-way hash of the selected Cursor account subject or credential; when launch cannot verify the account, QuotaBar withholds that history. A refresh that verifies the same account can recover its cached history. QuotaBar uses exported token counts and shared model pricing to estimate cost locally. Daily estimates keep sub-cent precision as they roll up into longer periods. Only displayed amounts are rounded. Cursor may label Grok Bot work as a product (`grok-bot-*` or legacy `sand-*`) without naming its serving model. QuotaBar keeps those rows in measured token totals, folds them into one **Grok Bot** row in the model breakdown, and does not guess which model ran: their cost stays unpriced, the period's dollar figure shows a lower-bound (≥) marker, and no unknown-model warning fires because the product name is known — only the price is missing. If a future export names the actual model, that model's row is priced normally. A model row no source can price at all still raises the unknown-model warning. The separate Grok Bot quota meter is unaffected. Genuine model rows such as `grok-4.7` continue to count and price normally. Cursor's export may occasionally arrive late, so the newest figures can lag behind current activity. If any row is malformed or contains a token count above 1 quadrillion, QuotaBar withholds that refresh's spend export rather than publishing a partial subtotal. A failed download, invalid export schema, or broken CSV structure likewise leaves spend history unavailable for that refresh. Each failure is recorded in the diagnostic log without including the exported usage data.

In Usage History, Reported Only uses dollar amounts supplied in the export's Cost column and leaves missing amounts blank. Local estimates remain separate.

If a refresh temporarily cannot find the Grok Build login, QuotaBar hides that account's usage and keeps its saved history. Once a refresh verifies the same account, its earlier days appear again, including days outside the current CSV export.
Switching to a different Grok Build login keeps the previous account's history separate. It reappears when a later refresh verifies that account again.
If the history export rejects the access token, QuotaBar refreshes it and retries the export once. If the export still fails, Provider Health shows the failure while successful live quota results remain available. Queued scans retry failed history exports.
A successful empty export still includes its column headers. A blank response is treated as a failed export.

## Enterprise and team plans

An organization seat can report a Pro plan while actually running on the Enterprise or Team
allowance. QuotaBar prefers the organization membership Cursor reports for your account, so the plan
badge shows Enterprise or Team instead of Pro. When the dashboard usage response leaves out Extra
Usage for such a seat, QuotaBar fills that single row from Cursor's usage summary and keeps the live
model-pool meters. Personal plans are never looked up there, and a failed or rate-limited lookup
leaves the remaining rows unchanged.

## Troubleshooting

- **"Not logged in" / token errors** — open Cursor and make sure you're signed in, then refresh.
- **"Grok Bot's sign-in has expired"** — open Grok Bot so it can renew its login, then refresh QuotaBar.
- **"Couldn't read Cursor's local credential data"** — check that Cursor's state database and the login Keychain are readable, then refresh. A source that exists but cannot be read is reported separately from a missing login.
- **Some metrics missing** — Cursor omits fields depending on plan type. Missing aggregate totals, model breakdowns, and caps stay hidden unless you explicitly enable their rows in Customize.
- **Optional lookup failed** — Grok Bot, plan, credit-grant, prepaid-balance, and request-fallback failures stay nonfatal when primary usage is available. QuotaBar records fixed, credential-free reasons in the diagnostic log.

## Under the hood

The CSV reader processes one raw row at a time and accepts a UTF-8 byte-order mark before a quoted header. Quoted commas, embedded newlines,
escaped quotes, and Unicode text keep their original values; malformed exports still preserve the
previous history.

GLM 5.3 and GLM 5.3 Flash exports use both `glm-5.3` and `glm-5p3` spellings with Low, High, or Max effort suffixes. The pricing list resolves these names using [Cursor's published rates](https://cursor.com/docs/models/glm-5-3-flash), including its cache-read prices, so priced usage does not show an unknown-model warning.

Connect RPC on `api2.cursor.sh` (dashboard usage and `DashboardService/GetSandUsageStatus` for Grok Bot), combined REST fallback at `cursor.com/api/usage` and `cursor.com/api/usage-summary` for Enterprise/team accounts, Stripe balance at `cursor.com/api/auth/stripe`, and the usage-events CSV export at `cursor.com/api/dashboard/export-usage-events-csv`. The fallback combines the included request allowance with structured percentages and user-scoped on-demand spend; neither REST response is treated as the whole account snapshot by itself. The primary dashboard usage request refreshes the token and retries once after a 401/403; optional endpoint failures stay nonfatal when the other fallback response is usable and are recorded in the diagnostic log. Per-day spend imputation uses exported token counts and the shared [model pricing](../pricing.md): OpenRouter automatically supplies exact public route rates when they match, while curated aliases and Cursor-specific rates handle names such as `auto` and `composer-*` that OpenRouter does not list. These values estimate public model-rate cost and can differ from Cursor's actual subscription or invoice totals.
