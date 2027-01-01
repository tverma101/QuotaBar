# Claude Code

On Windows, Claude refreshes through the shared Rust engine (`Rust/quotabar-engine/src/providers/claude/`)
by default; the legacy plugin and duplicate scanner are deleted. Rotated tokens for a saved QuotaBar
account are written atomically back to that account row in `provider_accounts.json`; shared machine
logins are not overwritten by an extra account.

> Reverse-engineered, undocumented API. May change without notice.

## Overview

- **Protocol:** REST (plain JSON)
- **Base URL:** `https://api.anthropic.com`
- **Auth provider:** `platform.claude.com` (OAuth 2.0)
- **Client ID:** `9d1c250a-e61b-44d9-88ed-5944d1962f5e`
- **Beta header required:** `anthropic-beta: oauth-2025-04-20`
- **Utilization:** integer percentage (0-100)
- **Credits:** cents (divide by 100 for dollars)
- **Timestamps:** ISO 8601 (response), unix milliseconds (credentials file)

## Endpoints

### GET /api/oauth/usage

Returns rate limit windows and optional extra credits.

#### Headers

| Header | Required | Value |
|---|---|---|
| Authorization | yes | `Bearer <access_token>` |
| Accept | yes | `application/json` |
| Content-Type | yes | `application/json` |
| anthropic-beta | yes | `oauth-2025-04-20` |

#### Response

```jsonc
{
  "five_hour": {
    "utilization": 25,              // % used in 5h rolling window
    "resets_at": "2026-01-28T15:00:00Z"
  },
  "seven_day": {
    "utilization": 40,              // % used in 7-day window
    "resets_at": "2026-02-01T00:00:00Z"
  },
  "seven_day_opus": {               // separate weekly Opus limit (optional, plan-dependent)
    "utilization": 0,
    "resets_at": "2026-02-01T00:00:00Z"
  },
  "seven_day_omelette": {           // separate weekly Claude Design limit (optional, plan-dependent)
    "utilization": 0,
    "resets_at": "2026-02-01T00:00:00Z"
  },
  "extra_usage": {                  // on-demand overage credits (optional)
    "is_enabled": true,
    "used_credits": 500,            // cents spent
    "monthly_limit": 10000,         // cents cap (0 = unlimited)
    "currency": "USD"
  }
}
```

### GET /api/oauth/profile

Account/organization identity plus the **current** plan (`organization_type`, `rate_limit_tier`). Claude Code stamps `subscriptionType` / `rateLimitTier` at login and never updates them; this endpoint is what reflects an upgrade (Max 5x → Max 20x) without re-login.

Fetched **once per access token** after a successful `/api/oauth/usage` call. Failures keep the stored plan and do not change Session/Weekly bars. Inference-only tokens skip it.

## Authentication

### Token Location

On macOS, OpenUsage reads Claude Code credentials from Keychain first. The default service name is:

```text
Claude Code-credentials
```

When `CLAUDE_CONFIG_DIR` is set, Claude Code may use a config-specific service name instead. OpenUsage checks this hashed name before the default service:

```text
Claude Code-credentials-<sha256(CLAUDE_CONFIG_DIR).slice(0, 8)>
```

Keychain values use the same JSON structure as the legacy credentials file:

```jsonc
{
  "claudeAiOauth": {
    "accessToken": "<jwt>",          // OAuth access token (Bearer)
    "refreshToken": "<token>",
    "expiresAt": 1738300000000,      // unix ms
    "scopes": ["..."],
    "subscriptionType": "pro",
    "rateLimitTier": "..."
  }
}
```

**Fallback:** `~/.claude/.credentials.json`. This file can be left behind by older Claude Code versions, so it is treated as a fallback when Keychain does not contain usable credentials.

### Token Refresh

Access tokens are short-lived JWTs. Refreshed proactively 5 minutes before expiration, or reactively on 401/403.

```
POST https://platform.claude.com/v1/oauth/token
Content-Type: application/json
```

```json
{
  "grant_type": "refresh_token",
  "refresh_token": "<refresh_token>",
  "client_id": "9d1c250a-e61b-44d9-88ed-5944d1962f5e",
  "scope": "user:profile user:inference user:sessions:claude_code user:mcp_servers user:file_upload"
}
```

```jsonc
{
  "access_token": "<new_jwt>",
  "refresh_token": "<new_refresh_token>",  // may be same as previous
  "expires_in": 3600                       // seconds
}
```

## Spend (log scan)

When Anthropic rate-limits the usage request, QuotaBar waits out the requested delay between refreshes and keeps showing the last known limits. It never asks more than once a minute.

The shared Rust engine scanner reads Claude Code JSONL session logs. Pi coding-agent daily usage attributed to Claude is merged into Claude spend tiles. `advisor_message` iterations inside a usage event are counted as separate model entries.

Daily rows are bucketed by local calendar day, and lookbacks open at local midnight (DST-aware), so a timestamp cutoff and its day keys always agree. The engine queries from local today minus 29 days, so the "Last 30 Days" tile sums exactly those 30 local calendar days. The engine scanner honors any queried `YYYYMMDD` local date at its local midnight with no added day; a missing or impossible date falls back to the local midnight 30 days back.
