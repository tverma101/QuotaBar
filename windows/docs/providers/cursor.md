# Grok Build (Formerly Cursor)

> Reverse-engineered, undocumented API. May change without notice.

## Overview

- **Protocol:** Connect RPC v1 (JSON over HTTP)
- **Base URL:** `https://api2.cursor.sh`
- **Service:** `aiserver.v1.DashboardService`
- **Auth provider:** Auth0 (via Cursor)
- **Client ID:** `KbZUR41cY7W6zRSdpSUJ7I7mLYBKOCmB`
- **Amounts:** cents (divide by 100 for dollars)
- **Timestamps:** unix milliseconds (as strings)

## Plugin metrics

When live usage identifies a team seat, QuotaBar can fill missing On-demand spend from the
signed-in account's usage summary without replacing live model-pool readings. A confirmed
Enterprise or Team membership can also correct a generic Pro plan badge.
If a confirmed Team plan reports only its used percentage, QuotaBar shows it without requiring a dollar limit.

| Metric | Source field | Scope | Format | Notes |
|---|---|---|---|---|
| Credits | `GetCreditGrantsBalance` + `/api/auth/stripe.customerBalance` | overview | dollars | Combined total: active grant total + Stripe prepaid balance (negative `customerBalance`). Used stays based on grant usage. |
| Total usage | `planUsage.totalPercentUsed` | overview | percent (individual) / dollars (team) | Falls back to computed `(limit - remaining) / limit * 100` when `totalPercentUsed` is not finite. Free/individual payloads observed on 2026-03-06 may omit `limit`; plugin uses `totalPercentUsed` directly in that case. Team accounts use dollars format and still require `limit`. |
| Cursor Models | `planUsage.autoPercentUsed` | detail | percent | Label was **Auto usage**. Omitted when field is missing or non-finite |
| Other Models | `planUsage.apiPercentUsed` | detail | percent | Label was **API usage**. Omitted when field is missing or non-finite |
| Grok Bot | `GetSandUsageStatus` | detail | percent | Optional weekly allowance. Skipped when pooled or included is 0. Fetch failure never drops primary usage |
| Requests | `/api/usage` (enterprise) | overview | count | Enterprise accounts only; unchanged from previous behavior |
| MTD usage | `GET /api/dashboard/export-usage-events-csv` | overview | text | Month-to-date tokens and cost from Cursor dashboard billing export (cached ~45 min). Complements transcript-based **Activity trend**. |
| On-demand | `spendLimitUsage` | detail | dollars | Only when individual or pooled limit > 0 |

**Enterprise flow** remains request-based via the REST `/api/usage` endpoint -- unchanged.

**Team detection**: an account is treated as "team" when `planName` is `"Team"`, or `spendLimitUsage.limitType` is `"team"`, or `spendLimitUsage.pooledLimit` is greater than `0`. Team accounts display Total usage in dollars; individual accounts display it as a percentage.

For each day, History prefers measured token counts from the Grok Build usage export over local transcript estimates. The Last 30 Days tile includes today and the preceding 29 calendar days. Older export dates remain available in History.
Transcript estimates follow the PC's local calendar. Linked copies of a transcript folder within a project count once.
The Activity Trend uses measured export tokens whenever an export is available. Only the default Grok Build card uses the machine's local transcript estimates as a fallback.
If a usable desktop sign-in is already available, QuotaBar skips credential-store lookups unless it needs to check for a different account on a free desktop plan.
If the desktop app changes accounts during a token refresh, QuotaBar leaves the newly selected sign-in intact.
When the desktop keeps an access token encrypted, a refresh can use a readable refresh token in memory without replacing the desktop's encrypted login.
Usage export caches follow the signed-in account. Signing out or switching accounts prevents the old account's month-to-date totals from being reused.
Daily and month-to-date exports use the same sign-in as the quota meters, including when the sign-in comes from the OS credential store.
Usage exports include the whole last local day, including subsecond events. They use the first valid local time when a clock change skips midnight.
Month-to-date input tokens include cache reads and cache writes.
When the daily export covers the current month, QuotaBar uses it to calculate month-to-date usage without requesting the same usage again.
History and exports label API-rate cost estimates separately from recorded billing. A billing export stays authoritative when an event scan finds the same token total for that day.
The app and CLI merge separately fetched days into the same saved export. Malformed events do not mark a day complete. QuotaBar can use a valid CSV export while the event history is repaired.

## Endpoints

### POST /aiserver.v1.DashboardService/GetCurrentPeriodUsage

Returns current billing cycle spend, limits, and percentage used.

#### Headers

| Header | Required | Value |
|---|---|---|
| Authorization | yes | `Bearer <access_token>` |
| Content-Type | yes | `application/json` |
| Connect-Protocol-Version | yes | `1` |

#### Request

```json
{}
```

#### Response

```jsonc
{
  "billingCycleStart": "1768399334000",   // unix ms (string)
  "billingCycleEnd": "1771077734000",
  "planUsage": {
    "totalSpend": 23222,                  // cents — includedSpend + bonusSpend
    "includedSpend": 23222,               // cents — counted against plan limit
    "bonusSpend": 0,                      // cents — free credits from model providers
    "remaining": 16778,                   // cents — limit minus includedSpend
    "limit": 40000,                       // cents — plan included amount
    "remainingBonus": false,              // true when bonus credits still available
    "bonusTooltip": "...",
    "autoPercentUsed": 0,                 // auto-mode usage %
    "apiPercentUsed": 46.444,             // API/manual usage %
    "totalPercentUsed": 15.48             // combined %
  },
  "spendLimitUsage": {                    // on-demand budget (after plan exhausted)
    "totalSpend": 0,                      // cents
    "pooledLimit": 50000,                 // cents — team pool (team plans only, optional)
    "pooledUsed": 0,
    "pooledRemaining": 50000,
    "individualLimit": 10000,             // cents — per-user cap
    "individualUsed": 0,
    "individualRemaining": 10000,
    "limitType": "user"                   // "user" | "team"
  },
  "displayThreshold": 200,               // basis points
  "enabled": true,
  "displayMessage": "You've used 46% of your usage limit",
  "autoModelSelectedDisplayMessage": "...",
  "namedModelSelectedDisplayMessage": "..."
}
```

### POST /aiserver.v1.DashboardService/GetPlanInfo

Returns plan name, price, and included amount.

#### Headers

Same as above.

#### Request

```json
{}
```

#### Response

```json
{
  "planInfo": {
    "planName": "Ultra",
    "includedAmountCents": 40000,
    "price": "$200/mo",
    "billingCycleEnd": "1771077734000"
  }
}
```

### POST /aiserver.v1.DashboardService/GetUsageLimitPolicyStatus

Returns whether user is in slow pool, feature gates, and allowed models. Response undocumented.

### POST /aiserver.v1.DashboardService/GetUsageLimitStatusAndActiveGrants

Returns limit policy status plus any active credit grants. Response undocumented.

**QuotaBar fallback:** When **`GetCurrentPeriodUsage`** returns **HTTP 400** with detail **`Usage summary is not enabled`** (Cursor gates that RPC for some accounts), the plugin calls this endpoint **next** and **heuristically maps** the JSON toward the same `planUsage` / billing shape as `GetCurrentPeriodUsage` (unwrap `data` / `usage` / `limitStatus`, coerce numeric strings). If mapping yields usable limits or percents, the usual **Total usage** / credits lines are shown. If not, the plugin falls back to **`GET cursor.com/api/usage`**, then to a minimal **`Account`** text line from **`GET /api/auth/stripe`** (`membershipType` / `subscriptionStatus`) when present.

### POST /aiserver.v1.DashboardService/GetSandUsageStatus

Optional Grok Bot weekly allowance. Same Connect headers as `GetCurrentPeriodUsage`. Failures are ignored so primary Cursor usage still shows. Pooled or zero-included buckets are skipped.

### GET /api/auth/stripe

Returns subscription and Stripe customer balance metadata from `cursor.com`.

#### Headers

| Header | Required | Value |
|---|---|---|
| Cookie | yes | `WorkosCursorSessionToken=<userId>%3A%3A<access_token>` |

#### Response (partial)

```json
{
  "membershipType": "ultra",
  "subscriptionStatus": "active",
  "customerBalance": -123456
}
```

`customerBalance` is in cents. Negative means customer credit/prepaid balance.

## Authentication

### Token Sources

OpenUsage reads Cursor auth in this order:

1. **Cursor Desktop SQLite** (preferred)
2. **Cursor CLI keychain** (fallback)
3. **Cursor CLI `auth.json`** (fallback, plaintext file written by `agent login`)

#### 1) Cursor Desktop SQLite (preferred)

Path (stable): `~/Library/Application Support/Cursor/User/globalStorage/state.vscdb`

Path (Nightly, Linux): `~/.config/Cursor Nightly/User/globalStorage/state.vscdb`

QuotaBar shows **Grok Build** and **Grok Build Nightly** in the sidebar. Each reads its own `state.vscdb`. Enable **Grok Build Nightly** in Settings if you use the nightly app. The existing `cursor` and `cursor-nightly` provider IDs and `CURSOR_STATE_DB` override still work.

```bash
sqlite3 ~/Library/Application\ Support/Cursor/User/globalStorage/state.vscdb \
  "SELECT value FROM ItemTable WHERE key = 'cursorAuth/accessToken'"
```

| Key | Description |
|---|---|
| `cursorAuth/accessToken` | JWT bearer token |
| `cursorAuth/refreshToken` | Token refresh credential |
| `cursorAuth/cachedEmail` | Account email |
| `cursorAuth/stripeMembershipType` | Plan tier (e.g. `pro`, `ultra`) |
| `cursorAuth/stripeSubscriptionStatus` | Subscription status |

**Encrypted tokens (Cursor 3.2x+).** Newer Cursor builds store `cursorAuth/accessToken` and
`cursorAuth/refreshToken` encrypted at rest as `cursor-safe-storage:v1:<base64>` (Electron
`safeStorage`; the codec lives in Cursor's `main.js` as `cursorAuthTokenStorageCodec`). That value is
ciphertext, not a JWT: sent to the API it is rejected (`401 ERROR_NOT_LOGGED_IN`), and sent to
`/oauth/token` it returns `shouldLogout: true`, which looks like an expired session even though the
app is signed in. QuotaBar detects the prefix and ignores such values (it never sends them and never
writes a refreshed token back into that store), then falls through to the sources below. With nothing
else available it reports "Cursor keeps its sign-in encrypted ... Run `agent login`".

#### 2) Cursor CLI keychain (fallback)

OpenUsage reads Cursor CLI tokens from keychain:

- `cursor-access-token`
- `cursor-refresh-token`

To initialize CLI auth:

```bash
agent login
```

#### 3) Cursor CLI `auth.json` (fallback)

On Windows, `agent login` does not use the keychain: it writes `accessToken` and `refreshToken` (plain
JWTs) to `%APPDATA%\Cursor\auth.json`. QuotaBar reads that file for the stable **Cursor** provider
when `state.vscdb` holds no readable tokens. The candidate locations are
`~/.config/Cursor/auth.json`, `~/Library/Application Support/Cursor/auth.json` and
`~/AppData/Roaming/Cursor/auth.json`; only the Windows one has been verified. A refreshed token is kept
in memory and never written over the CLI's file. **Cursor Nightly** does not read this file.

### Token Refresh

Access tokens are short-lived JWTs. The app refreshes before each request if expired, then persists the new access token back to the same source it was loaded from (SQLite or keychain).

```
POST https://api2.cursor.sh/oauth/token
Content-Type: application/json
```

```json
{
  "grant_type": "refresh_token",
  "client_id": "KbZUR41cY7W6zRSdpSUJ7I7mLYBKOCmB",
  "refresh_token": "<refresh_token>"
}
```

**Success:**

```json
{
  "access_token": "<new_jwt>",
  "id_token": "<id_token>",
  "shouldLogout": false
}
```

**Invalid/expired token:**

```json
{
  "access_token": "",
  "id_token": "",
  "shouldLogout": true
}
```

When `shouldLogout` is `true`, the refresh token is invalid and the user must re-authenticate via Cursor.

### Session Cookie (for `cursor.com` endpoints)

Some web endpoints (for example `/api/auth/stripe` and enterprise `/api/usage`) use a session cookie instead of bearer auth:

```
WorkosCursorSessionToken=<userId>%3A%3A<access_token>
```

`userId` is derived from JWT `sub`: the **last** `|`-separated segment (e.g. `google-oauth2|user_abc` → `user_abc`; multi-segment Auth0 subjects resolve to the final segment).

## Troubleshooting

### `Usage request failed (HTTP 400)` / **“Usage summary is not enabled”**

The Connect call to `GetCurrentPeriodUsage` can return **400** with a JSON detail such as **`Usage summary is not enabled`**. That means Cursor’s backend is **not exposing the usage-summary RPC** for that account or session (feature gate), not necessarily that your token is invalid.

**What the plugin does (order):**

1. **`GetUsageLimitStatusAndActiveGrants`** — map response heuristically to the same metrics shape when possible.  
2. **`GET cursor.com/api/usage`** (cookie + Bearer; two URL variants).  
3. **`GET /api/auth/stripe`** — if **`membershipType`** / **`subscriptionStatus`** are present, show an **Account** text line so you still see plan tier when meters are unavailable.

For other **400/403** errors (without that detail), the same chain applies; the final error string may differ.

**Older message text:** On **400** or **403** without usable data from any step, QuotaBar throws a longer message (and a **specific** explanation when the server said **usage summary is not enabled**).

**Desktop app still on an old build (e.g. v1.0.0)?** Plugins are copied at build time (`bun copy-bundled.cjs` → `src-tauri/resources/bundled_plugins`). Rebuild the Tauri app after pulling plugin fixes, or run **`quotabar-cli`** from a **local `cargo build`** so it loads the current `plugins/` tree.

**If it still fails:**

1. Run **`agent login`** (CLI) *and* open the **Cursor** desktop app signed into the **same** account so `state.vscdb` tokens match, or sign out/in to refresh.
2. Ensure `~/.config/Cursor/User/globalStorage/state.vscdb` or `~/.config/Cursor Nightly/User/globalStorage/state.vscdb` exists on Linux (or the macOS/Windows paths above).
3. Update Cursor to the latest version — their Connect API can change.

QuotaBar’s **CLI header “host CPU / MEM”** is your **PC’s** CPU and RAM via `sysinfo`; it is **not** Cursor cloud usage.
