# Antigravity

Shows your Antigravity (Google's AI IDE) token usage and estimated spend from the conversation history
Antigravity already keeps on your Mac.

## Public builds and Google's terms

Google's [Antigravity terms](https://antigravity.google/terms/) (section 6) and
[FAQ](https://antigravity.google/docs/faq/) do not allow third-party apps to use Antigravity's
Google sign-in or call its internal quota service. Since Antigravity CLI 1.5.22 there is an official,
read-only way to see limits: `agy usage --json`. Public QuotaBar builds — every download and every
normal build — use only that command and local conversation history:

| Metric | Meaning |
|---|---|
| Session / Weekly | The Gemini pool's 5-hour and weekly limits, from `agy usage --json` |
| Claude / Claude Weekly | The Claude & GPT pool's 5-hour and weekly limits |
| Usage Trend | Daily token usage from local Antigravity conversations |
| Today / Yesterday / Last 30 Days | Local token usage and estimated API-equivalent spend |

How the limits are read:

- QuotaBar runs **your own installed `agy`** exactly as you would in Terminal. `agy` reads its own
  sign-in; QuotaBar never reads, copies, or refreshes it, and never contacts Google itself.
- `agy` is looked for on your `PATH` and in the usual install folders. If it isn't installed, the card
  shows local history only and the limit rows stay hidden.
- Each `agy` launch is heavy, so QuotaBar only runs it when your limits could have changed:
  - you used Antigravity on this Mac (any app, IDE, CLI or T3 Code conversation changed), at most
    every 2 minutes;
  - a limit window's reset time passed;
  - 30 minutes went by, to catch use on another machine;
  - you pressed Refresh (at most once a minute).

  Checking for local activity only looks at file sizes and dates; it opens nothing. Automatic
  updates are turned off for these runs.
- If `agy` isn't signed in, or is older than 1.5.22, the card says so. Other failures keep the last
  known limits and say they may be out of date.

Public builds never read Antigravity's Keychain login, never refresh Google tokens, never look for
Antigravity's local language server, and never wrap any other `agy` command. Setup detection only
checks whether a conversation database or an `agy` executable exists; it never launches `agy`.

The private-build sources described below (language server, Cloud Code) exist only in builds the owner
compiles for personal use with `QUOTABAR_GOOGLE_PRIVATE_ACCESS=1 ./script/build_and_run.sh`. That
flag is refused for release builds, so it can never ship.

The Rust engine reads local conversation history in both builds. The public archive is built
with the optional Google access feature disabled. Token Speed uses the same local history
sources and neither requests Google quota nor needs a Google login.

## Limit meters

Antigravity has two shared quota pools, and each pool has two windows — a rolling 5-hour window and a weekly window:

| Metric | Meaning |
|---|---|
| Session | The shared Gemini pool (Pro and Flash draw from the same quota), rolling 5-hour window |
| Weekly | The same Gemini pool's weekly window |
| Argon Weekly | A separate weekly allowance for Gemini 4 Argon, when your account reports it |
| Claude | The shared non-Gemini pool (Claude, GPT-OSS, …), rolling 5-hour window |
| Claude Weekly | The same non-Gemini pool's weekly window |
| Usage Trend | Daily token usage from local Antigravity conversations |
| Today / Yesterday / Last 30 Days | Local token usage and estimated API-equivalent spend |

When Antigravity reports your subscription tier (such as `Pro`, `Ultra`, or `Ultra Lite`), QuotaBar shows it beside the provider name.

Gemini Pro and Gemini Flash are one pool: using either model drains the same quota, so QuotaBar shows one meter per window instead of separate Pro and Flash meters. That pair is named Session and Weekly to match the other providers' rows. Every non-Gemini model shares the second pool, shown under the Claude name (like Codex's Spark pair). The quota API reports fractions, while token usage and estimated spend come separately from local conversation databases.

Argon Weekly is enabled by default, appears only when usable usage is available, and starts On Demand after Weekly without a menu-bar pin. Turning it off in Customize stays off across restarts. Legacy per-model responses never put Argon into the shared Gemini pool because they do not identify its quota window.

Claude and Claude Weekly are optional pools: either row stays hidden by default when the quota response
does not include that pool/window; explicitly enabling one in Customize keeps its empty state visible.
The Gemini Session and Weekly meters remain visible when their data is missing.
After a complete quota response, a pool omitted from that response no longer keeps its previous value.
If a response contains an unknown bucket, a group without a `buckets` array, a duplicate bucket, or a
bucket without a usable fraction, omitted meters keep their previous values and age until a complete
response arrives. Unknown buckets never join a visible pool; when every known meter was refreshed, its
freshness still advances. Duplicate IDs use the more depleted value and keep the response marked
incomplete. Temporary request failures retain the last-good meters and show the provider error.

When using Cloud Code, QuotaBar consults the second host if the first omits shared quota meters. The first usable value for each meter wins. A response with all four usable shared meters avoids the extra request; Argon is optional. A failed or malformed supplemental response preserves measured limits and keeps omitted limits marked as older data.

While a pool's rolling 5-hour window has no usage yet, that meter reads **Not started** on the trailing label instead of a reset countdown; hover explains that the session begins after your first message. The weekly meters always show a normal reset countdown.

## Where credentials come from (private builds only)

QuotaBar never asks for a token — it reads what Antigravity already has:

- **Antigravity running** — QuotaBar talks to the app's local language server (the richest source, and where the plan name comes from). Provider detection also recognizes a discovered Antigravity or `agy` listener; it does not need a separate Cloud Code Keychain token while that local source is available.
- **App closed** — it falls back to the OAuth token Antigravity / `agy` store in your macOS Keychain and queries Google's Cloud Code API. An expired token is refreshed automatically (QuotaBar never writes back to Antigravity's own keychain item). Its short-lived cache is reused only while the same Keychain login is present and readable.

If macOS needs approval for that existing Gemini Keychain item, use the provider's **Refresh** action and choose **Always Allow**. Automatic refreshes stay silent and won't open a Keychain dialog.
Opening Antigravity also lets QuotaBar use its local server without a new Keychain grant. Cached
meters whose reported reset passed more than five minutes ago say **Awaiting Refresh** until current
quota can be fetched; an old reset does not prove that the allowance is still depleted.

If neither is available you'll see *Start Antigravity or run `agy` and try again.* An expired access token with no refresh token is reported as expired sign-in. A Cloud Code 403 is shown as an access denial and does not trigger an OAuth refresh.

When a refresh fails with a deterministic credential failure (an unreadable or denied Keychain item — not a transient network error), the provider backs off for half an hour instead of probing every meter tick; the manual **Refresh Now** action always probes immediately, and one successful refresh clears the backoff. If the meters stay stale across launches, grant access (**Refresh Now** → **Always Allow**) or disable the provider in Customize.

## Spend and usage history

Note the daily numbers can be nonzero on days you never opened Antigravity: the fold counts every
generation the IDE recorded locally — including autonomous/background agent turns. QuotaBar cannot
distinguish an agent turn from one you typed, and it will not silently drop either, so the history
is simply what Antigravity's stores hold. If you don't want these rows counted, disable the provider;
the meters keep their last-good values while it is off.

QuotaBar reads generation token counts, including the fixed system prompt, from every local
conversation store:

- `~/.gemini/antigravity*/conversations/*.db` — the app, IDE, CLI, and compatible clients.
- `~/.config/antigravity/conversations/*.db` — the XDG location some clients use.
- `~/.t3/userdata/providers/antigravity/<instance>/antigravity-acp/conversations/*.db` — T3 Code
  runs Antigravity with a private home per instance, so this usage never appears under `~/.gemini`.

Discovery only lists these folders; it never reads credentials from them. It estimates API-equivalent cost using the shared
[model pricing](../pricing.md). These are estimates, not subscription charges, and conversation
content never leaves your Mac.

Older stores include generation dates directly. Newer stores keep dates in conversation steps.
QuotaBar matches their UUIDs and bot IDs even when row numbers differ. Repeated matches are usable
when they agree on the local calendar day; conflicting days stay incomplete. Records without either
ID can still use the legacy row-number match. Undated records never become today's usage on launch.
If a store supplies neither embedded dates nor usable step dates, its dated totals stay unavailable.
Native stores use measured generation rows only. Explicit T3 ACP stores can additionally count dated
primary steps whose token lanes exist only in step metadata, after removing mirrors represented by a
measured generation row; conflicting or unresolved mirrors stay out rather than being double-counted.
Durable checkpoints also record whether the source was classified as T3 ACP, so a native alias cannot
reuse ACP rows and an ACP store cannot reuse generation-only rows.

Today, Yesterday, Last 30 Days, and Usage Trend combine recent local usage. Usage History retains up
to ten years. Quota meters come from Google's API, so they can show activity even when this Mac has
no matching local records. A quota request failure still allows local history to update and shows
the error alongside it. Meter-only refreshes keep history's separate freshness stamp and warning;
opening the panel or Usage History recomputes carried or stale history.

The Rust history scanner keeps a bounded in-memory cache of parsed accounting events and durable
per-database checkpoints in `usage-accounting/antigravity.sqlite3` inside QuotaBar's Application
Support folder, outside the disposable engine cache. The checkpoints contain measured model names,
token counters, and timestamps, not conversation content. When every discovered store, the local
time zone, the pricing list, and the reporting window are unchanged, QuotaBar reuses a persisted
whole-fold result across scan workers without reopening the per-store checkpoint database. When any
source changes, QuotaBar reuses retained, unchanged
sources without reopening them, and every scan prices the measured tokens with the current price
list. Only complete readings are written to memory or durable checkpoints; an incomplete reading
never replaces a good checkpoint. The older engine-cache format could omit oversized tokens, so
QuotaBar deliberately leaves that old file untouched and performs a one-time rescan into the new
format to correct the undercount. After that rescan, saved rows survive memory and disk cache
eviction.

The transcript logs don't include token accounting, so they aren't used. QuotaBar opens Antigravity
databases in SQLite read-only mode and never retries with read-write access; SQLite may still use WAL
sidecars while reading. Large generation records use SQLite's read-only incremental BLOB API to
project accounting fields while skipping conversation payloads. Reads are capped at 512 KiB and the
projected envelope at 64 KiB; ordinary batch limits stay the same. Valid projected rows are counted
normally. Records that exceed these bounds or cannot be projected are skipped, mark that source
incomplete, and produce a warning rather than a silent undercount. The same applies to generation
rows stored as text or numbers instead of blobs and to steps rows with non-blob metadata: those
records are skipped without discarding the rest of the store, which still counts as a lower bound
while the source is marked incomplete. Token counters with the wrong protobuf wire type, duplicated
counter fields, or a total beyond 1e15 per generation are rejected rather than counted with
invented zeros.

While the same physical database file is temporarily unreadable or has incomplete oversized records,
QuotaBar may use that file's last-good checkpointed measurements and marks the combined result as
potentially incomplete. Readable sibling stores continue updating. A store that changes while a
scan is running keeps the fold reused for that pass; the next scan picks up the new revision. This fallback is tied to the
same observed file identity: it is not carried to a replacement or rotated file, and a complete
discovery that finds the source removed deletes its checkpoint. Recovery after confirmed deletion
or rotation is not guaranteed, and sources lost before their first complete checkpoint cannot be
recovered. If no current or checkpointed result is available, the provider keeps its previous visible
history as last known where possible. Missing or unpriced models aren't assigned an invented price.
Rows without a trustworthy timestamp are excluded from dated totals rather than guessed.

## Troubleshooting

- **"No Antigravity usage found yet"** — public builds count tokens only from local conversation
  history, and none was found. Use Antigravity (the app, IDE, `agy`, or T3 Code) on this Mac, then
  refresh.
- **Where are the Session and Weekly meters?** — public builds read them from `agy usage --json`.
  Install the Antigravity CLI (1.5.22 or newer), sign in with `agy`, then refresh.
- **"Sign in to the Antigravity CLI (agy) to see limits."** — run `agy` once and sign in.
- **"Update the Antigravity CLI (agy) to 1.5.22 or newer to see limits."** — your `agy` predates the
  `usage` command.
- **"Antigravity limits could not be read. Last known values are shown."** — `agy` failed or timed out.
  QuotaBar tries again after 5 minutes.
- **"Start Antigravity or run `agy`…"** — sign in to the Antigravity app (or run `agy`) so a usable token exists, then refresh.
- **"Couldn't read Antigravity credentials…"** — unlock Keychain or sign in to Antigravity again. QuotaBar will not use its cached access token until the current login can be verified.
- **"Antigravity needs permission to read its Keychain item"** — use the Antigravity card's **Refresh** action and approve the macOS Keychain prompt. Local history can still refresh without this permission.
- **"Google denied access to Antigravity usage"** — Cloud Code returned 403. Check that the signed-in account and project have access; QuotaBar does not treat this as an expired token.
- **"Antigravity did not provide a supported usage endpoint"** — the current account or Antigravity build does not expose a quota endpoint QuotaBar recognizes. Update Antigravity and refresh; if the message remains, that account may not expose usage through these endpoints.
- **"Google rejected QuotaBar's Antigravity OAuth client configuration"** — Google returned `invalid_client` while exchanging the refresh token. This is an app-side client configuration issue, not an expired Antigravity sign-in; update QuotaBar and try again.
- **The weekly meters show "No data"** — your Antigravity build doesn't expose the quota-summary endpoint yet (only newer builds do). The 5-hour meters still work from the older endpoints; updating Antigravity brings the weekly meters back.
- **A meter shows "No data"** — that pool/window wasn't in the latest complete response (some tiers only report certain windows). Incomplete responses keep the prior value and mark it stale until a complete response arrives.
- **Spend or usage history shows "No data"** — none of the discovered Antigravity stores has usable generation or ACP step records in the current 30-day window. The quota meters can still show usage because they come from Google's API. Open Usage History to see older retained records, or run an Antigravity session on this Mac and refresh.
- **Some usage is missing** — a store may be temporarily unreadable or contain records that cannot be projected within the bounded reader. QuotaBar can include last-good measurements only for the same database file while readable stores continue updating; it does not recover confirmed deletions or rotations. Check Settings → Tools & Support → Copy Log Path for a read warning, restore access or repair the store, and refresh.
- **Where did the Gemini Pro and Flash meters go?** — merged: both models draw from the one shared Gemini pool, which is now the single Session meter.
- **Quotas look full after heavy use** — the 5-hour windows reset on a rolling basis and the weekly windows once a week; the reset time is shown on each meter.

## Under the hood

Private builds only, best source first: the local language server discovered by scanning for the `language_server` / `agy` process and reading its CSRF token and listening ports; then Google Cloud Code using the Keychain token, refreshed via Google OAuth when needed. QuotaBar binds its short-lived refreshed-token cache to a one-way fingerprint of the current Keychain refresh credential. Logout, account changes, legacy caches, and expired or malformed entries cannot reuse a previous account's access token. On each source QuotaBar asks the quota-summary endpoint first (`RetrieveUserQuotaSummary` on the language server, `v1internal:retrieveUserQuotaSummary` on Cloud Code) — the only endpoint that reports the merged pools and the weekly windows. Builds without it fall back to the legacy per-model endpoints (`GetUserStatus` / `GetCommandModelConfigs` locally, `fetchAvailableModels` / `retrieveUserQuota` remotely), whose per-model quotas are merged into the two pools by keeping each pool's worst remaining fraction; those endpoints only know the 5-hour windows. The plan name prefers Antigravity's own `userTier` over the inherited Windsurf plan field. Spend history comes from the generation-accounting protobuf records in each local conversation database.

Thanks to [FelixIsaac](https://github.com/FelixIsaac) for identifying the conversation-database source and contributing the original SQLite/protobuf implementation in [issue #1120](https://github.com/robinebers/openusage/issues/1120) and [pull request #1058](https://github.com/robinebers/openusage/pull/1058).

> Reverse-engineered from the app and language-server binary; endpoints and storage may change without notice.

## Local Account Overrides

An owner build can show per-account limits by quota window under **Accounts** on the Antigravity
card. Account limits remain available while QuotaBar refreshes conversation history.
See [Local Provider Overrides](../development/local-providers.md) for the build setup.
