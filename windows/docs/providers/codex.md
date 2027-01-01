# Codex

On Windows, Codex refreshes through the shared Rust engine (`Rust/quotabar-engine/src/providers/codex/`)
by default; the legacy plugin and duplicate scanner are deleted. Codex pricing, service-tier
multipliers, and usage history come from the same engine path on macOS and Windows. Rotated tokens
for a saved QuotaBar account are persisted atomically to that account row; additional accounts keep
their own registered home and identity.

> Reverse-engineered, undocumented API. May change without notice.

## Overview

- **Protocol:** REST (plain JSON)
- **Base URL:** `https://chatgpt.com`
- **Auth provider:** `auth.openai.com` (OAuth 2.0)
- **Client ID:** `app_EMoamEEZ73f0CkXaXp7hrann`
- **Percentages:** integers (0-100)
- **Timestamps:** unix seconds
- **Window durations:** seconds (18000 = 5h, 604800 = 7d)

## Endpoints

### GET /backend-api/wham/usage

Returns rate limit windows and optional credits.

#### Headers

| Header | Required | Value |
|---|---|---|
| Authorization | yes | `Bearer <access_token>` |
| Accept | yes | `application/json` |
| ChatGPT-Account-Id | no | `<account_id>` |

#### Response

```jsonc
{
  "plan_type": "plus",                     // plus | pro | prolite (Pro 5x) | self_serve_business_prolite (Business Premium)
  "rate_limit": {
    "primary_window": {
      "used_percent": 6,                   // % used in 5h rolling window
      "reset_at": 1738300000,              // unix seconds
      "limit_window_seconds": 18000        // 5 hours
    },
    "secondary_window": {
      "used_percent": 24,                  // % used in 7-day window
      "reset_at": 1738900000,
      "limit_window_seconds": 604800       // 7 days
    }
  },
  "code_review_rate_limit": {              // separate weekly code review limit (optional)
    "primary_window": {
      "used_percent": 0,
      "reset_at": 1738900000,
      "limit_window_seconds": 604800
    }
  },
  "credits": {                             // purchased credits (optional)
    "has_credits": true,
    "unlimited": false,
    "balance": 5.39                        // remaining balance
  }
}
```

Both rate_limit windows are enforced simultaneously — hitting either limit throttles the user.

## Authentication

### Credential Storage Locations

Codex CLI supports multiple credential storage modes:

- **file** (default): `CODEX_HOME/auth.json` (or `~/.codex/auth.json` by default)
- **keyring**: OS keychain/credential manager entry (service name `Codex Auth`)
- **auto**: keyring first, fallback to file
- **ephemeral**: memory-only (no persistence)

For `keyring`/`auto`, Codex may not keep `auth.json` on disk. If keyring save succeeds, Codex removes the fallback `auth.json`.

On Windows, recent Codex versions with `keyring`/`auto` keep the login in an encrypted file, `CODEX_HOME/secrets/codex_auth.age`. QuotaBar cannot read it. The card says so and suggests `cli_auth_credentials_store = "file"` followed by `codex login`.

For the main card, QuotaBar looks for a local Codex sign-in in this order.

1. `CODEX_HOME/auth.json` (when `CODEX_HOME` is set)
2. `~/.config/codex/auth.json`
3. `~/.codex/auth.json`
4. The `Codex Auth` entry from the operating system credential store

On Windows, QuotaBar uses the Credential Manager entry for the selected `CODEX_HOME` or the default `~/.codex` folder. It looks up that one home when a file is missing or a file sign-in has expired. Refreshes use the same entry. Additional accounts use their own saved credentials. Server errors and invalid responses are shown directly.

Expected auth payload shape (file or keychain JSON value):

```jsonc
{
  "OPENAI_API_KEY": null,                  // legacy API key field
  "tokens": {
    "access_token": "<jwt>",               // OAuth access token (Bearer)
    "refresh_token": "<token>",
    "id_token": "<jwt>",                   // OpenID Connect ID token
    "account_id": "<uuid>"                 // sent as ChatGPT-Account-Id header
  },
  "last_refresh": "2026-01-28T08:05:37Z"  // ISO 8601
}
```

> Note: Codex also stores MCP OAuth tokens in `~/.codex/.credentials.json` (or keyring), but that is separate from ChatGPT CLI auth used by the Codex provider.

### Token Refresh

Access tokens are short-lived JWTs. Refreshed when `last_refresh` is older than 8 days, or on 401/403.

```
POST https://auth.openai.com/oauth/token
Content-Type: application/x-www-form-urlencoded
```

```
grant_type=refresh_token
&client_id=app_EMoamEEZ73f0CkXaXp7hrann
&refresh_token=<refresh_token>
```

Response returns new `access_token`, and optionally new `refresh_token` and `id_token`.

## Spend (log scan)

The shared Rust engine scanner reads `~/.codex/sessions` (and `archived_sessions`). Symlinked Codex homes are resolved (`canonicalize`); duplicate session files under the same home (including archived copies of the same relative path) are deduped. Pi coding-agent daily usage is merged into Codex spend tiles when present. `codex-auto-review` stays that slug and is priced as GPT-5.6 Luna from 2026-07-09; `gpt-reserve` stays that slug and is priced at Luna rates.

Codex output tokens include reasoning tokens. QuotaBar counts them once in both tokens and estimated spend.
