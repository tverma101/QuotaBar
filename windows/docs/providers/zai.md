# Z.ai

Tracks [Z.ai](https://z.ai) (Zhipu AI) usage quotas for GLM coding plans.

On Windows, the Z.ai card can also show ZCode's local usage without a quota API key. QuotaBar reads the CLI SQLite file at `%USERPROFILE%\.zcode\cli\db\db.sqlite` and checks `%APPDATA%\ZCode\session\Local Storage\leveldb` for the desktop app's cached build grant. It doesn't write to either location. The shared engine scanner keeps stable results in memory and in QuotaBar's own app-data cache (`engine-cache/zcode-usage`), reusing them only while the individual source files (including the database WAL and rollback journal), the pricing catalogue, and the local time zone stay unchanged. File replacements and rewrites invalidate it even when the size and modification time are preserved. The bounded cache is replaced atomically after stable source changes, and frequent changes are coalesced to at most one disk write every five minutes while memory stays current. Recently changed files, incomplete reads, and sources that change during scanning never enter the cache and are read again on the next refresh. Expired grants disappear; usage with no known model price still counts toward token totals. Local ZCode history belongs to the base Z.ai card only. Additional configured accounts must use their own saved API key; they do not fall back to the machine's key or local history.

> These API endpoints are not documented in Z.ai's public API reference. They are used internally by the subscription
> management UI and work with both OAuth tokens and API keys.

## Overview

- **Protocol:** REST (plain JSON)
- **Base URL:** `https://api.z.ai/`
- **Auth:** saved account API key, then `~/.config/quotabar/zai.json` (or legacy `zai.json` / `key.json` config files, including `%APPDATA%` on Windows), then `ZAI_API_KEY` or `GLM_API_KEY`
- **Session utilization:** percentage (0-100)
- **Weekly utilization:** percentage (0-100)
- **Web searches:** count-based (used / limit)
- **Reset periods:** session and weekly from the quota response; monthly for web searches

Configuration files accept an opaque plaintext key or a JSON object with a nonblank string `apiKey`, `api_key`, or `key`.
Standalone JSON values (such as a number, boolean, array, or quoted string) are not treated as keys; for a key that looks like
a JSON primitive, use the JSON object form, the saved account key, or an environment variable instead. On Windows, each
filename is checked in redirected Roaming configuration before its historical location, without changing filename priority.

## Setup

1. [Subscribe to a GLM Coding plan](https://z.ai/subscribe) and get your API key from
   the [Z.ai console](https://z.ai/manage-apikey/apikey-list)
2. Set `ZAI_API_KEY` (fallback: `GLM_API_KEY`)

OpenUsage is a GUI app. A one-off `export ...` in a terminal session will not be visible when you launch OpenUsage from
Spotlight/Launchpad. Persist it, then restart OpenUsage.

zsh (`~/.zshrc`):

```bash
export ZAI_API_KEY="YOUR_API_KEY"
```

fish (universal var):

```fish
set -Ux ZAI_API_KEY "YOUR_API_KEY"
```

3. Enable the Z.ai plugin in OpenUsage settings

## Windows Shared Engine Preview

Windows and the Rust CLI use the bundled Z.ai plugin by default. To opt into the shared Rust engine,
set `QUOTABAR_ENGINE_PROVIDERS=zai` before starting the app or CLI. Explicit lists replace the
default, so use `hermes,zai` to keep Hermes in the engine too. The bundled plugin remains the
default and rollback path.

Saved accounts use their own key. Additional accounts without a usable saved key show an error and
never use local configuration, environment keys or local ZCode history. An unconfigured base
account may read local configuration and environment keys. The base card can show local ZCode
history and entitlements; extra cards never scan or display them. The engine writes and rotates no
keys, and its subscription cache is keyed by the selected API key.

Engine refresh keeps the shared engine's quota diagnostics: invalid-key wording names the key
management page, no Coding Plan is an error that clears stale quota, and decimal numeric strings
are accepted while hexadecimal input is rejected. The
[Z.ai fixture guide](../../../fixtures/providers/zai/README.md) records these differences. Live
provider TLS and remote proxy behavior remain unqualified for the preview, and full history detail
still gates default cutover. To roll back, remove `zai` from `QUOTABAR_ENGINE_PROVIDERS` (or unset
the variable) and fully quit and restart the app or CLI. The bundled plugin resumes with the same
saved accounts; no migration is needed.

## Endpoints

### GET /api/biz/subscription/list

Returns the user's active subscription(s). Used to extract the plan name.

#### Headers

| Header        | Required | Value              |
|---------------|----------|--------------------|
| Authorization | yes      | `Bearer <api_key>` |
| Accept        | yes      | `application/json` |

#### Response

```json
{
  "code": 200,
  "data": [
    {
      "id": "169359",
      "customerId": "71321768207710758",
      "productName": "GLM Coding Max",
      "description": "-All Pro plan benefits\n-4× Pro plan usage...",
      "status": "VALID",
      "purchaseTime": "2026-01-12 16:55:13",
      "valid": "2026-02-12 16:55:13-2026-03-12 16:55:13",
      "autoRenew": 1,
      "initialPrice": 30.0,
      "actualPrice": 30.0,
      "currentPeriod": 2,
      "currentRenewTime": "2026-01-12",
      "nextRenewTime": "2026-02-12",
      "billingCycle": "monthly",
      "inCurrentPeriod": true,
      "paymentChannel": "STRIPE"
    }
  ],
  "success": true
}
```

Used fields:

- `productName` — plan display name (e.g. "GLM Coding Max")

### GET /api/monitor/usage/quota/limit

Returns session token usage and web search quotas.

#### Headers

| Header        | Required | Value              |
|---------------|----------|--------------------|
| Authorization | yes      | `Bearer <api_key>` |
| Accept        | yes      | `application/json` |

#### Response

```json
{
  "code": 200,
  "data": {
    "limits": [
      {
        "type": "TOKENS_LIMIT",
        "unit": 3,
        "number": 5,
        "usage": 800000000,
        "currentValue": 127694464,
        "remaining": 672305536,
        "percentage": 15,
        "nextResetTime": 1770648402389
      },
      {
        "type": "TIME_LIMIT",
        "unit": 5,
        "number": 1,
        "usage": 4000,
        "currentValue": 1828,
        "remaining": 2172,
        "percentage": 45,
        "usageDetails": [
          {
            "modelCode": "search-prime",
            "usage": 1433
          },
          {
            "modelCode": "web-reader",
            "usage": 462
          },
          {
            "modelCode": "zread",
            "usage": 0
          }
        ]
      }
    ]
  },
  "success": true
}
```

**TOKENS_LIMIT:**

- `usage` — total token limit (e.g. 800M)
- `currentValue` — tokens consumed
- `remaining` — tokens remaining
- `percentage` — usage as percentage (0-100)
- `nextResetTime` — epoch milliseconds of next reset
- `unit: 3, number: 5` — 5-hour rolling period (session)
- `unit: 6, number: 1` — 7-day rolling period (weekly)

**TIME_LIMIT:**

- `usage` — total web search/reader call limit (e.g. 4000)
- `currentValue` — calls consumed
- `remaining` — calls remaining
- `percentage` — usage as percentage (0-100)
- `usageDetails` — per-model breakdown (search-prime, web-reader, zread)
- `unit: 5, number: 1` — monthly period; an explicit future `nextResetTime` supplies the countdown

## Displayed Lines

| Line         | Description                                                                  |
|--------------|------------------------------------------------------------------------------|
| Session      | Percentage used in a sub-daily coding window |
| Weekly       | Percentage used in a multi-day coding window |
| Web Searches | Web search/reader calls (used / limit), omitted for a zero allowance |

## Errors

| Condition     | Message                                                    |
|---------------|------------------------------------------------------------|
| No API key    | "No ZAI_API_KEY found. Set up environment variable first." |
| 401/403       | "API key invalid. Check your Z.ai API key."                |
| HTTP error    | "Usage request failed (HTTP {status}). Try again later."   |
| Network error | "Usage request failed. Check your connection."             |
| Invalid JSON  | "Usage response invalid. Try again later."                 |
