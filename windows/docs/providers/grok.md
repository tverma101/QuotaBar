# Grok

The Grok card tracks credit usage from the local Grok CLI login. The Grok Build card uses the separate desktop login.

> Reverse-engineered, undocumented API. May change without notice.

## Overview

- **Protocol:** REST (plain JSON)
- **Base URL:** `https://cli-chat-proxy.grok.com/v1`
- **Auth:** cached Grok CLI token from `~/.grok/auth.json`
- **Refresh:** Grok CLI refresh token from the same file
- **Usage unit:** raw billing units from Grok
- **Plan source:** `GET /settings` (`subscription_tier_display`)
- **Reset period:** billing period from the CLI billing response

## Setup

1. Install and sign in to the Grok CLI:

```bash
grok login
```

2. Enable the Grok plugin in OpenUsage settings.

QuotaBar normally uses the local Grok CLI auth file. For an explicitly saved account, token rotation updates that account only; it does not modify the CLI login. If CLI refresh fails, run `grok login` again.

The Weekly meter uses the reported billing window and is not shown for legacy monthly-only plans. Local spend counts completed coordinator turns from the first requested day in the PC's time zone, deduplicates replayed events, and excludes subagent ledgers from the scan budget so child usage is not charged twice or counted in place of older coordinator logs. If no price is known for a model, its tokens still count without inventing a cost.
If the sessions folder, a completed turn, or its session summary cannot be read, the card shows a history warning and keeps any live quota it could verify. Malformed counters in a completed turn keep the last complete history until a later scan can read them.
Turns dated more than five minutes ahead hold the local history update until the recorded time is within range.

## Endpoint

### GET /billing

Returns the current Grok Build billing period, credit usage, and pay-as-you-go cap.

#### Headers

| Header | Required | Value |
|--------|----------|-------|
| Authorization | yes | `Bearer <token from ~/.grok/auth.json>` |
| X-XAI-Token-Auth | yes | `xai-grok-cli` |
| Accept | yes | `application/json` |

#### Response

```json
{
  "config": {
    "monthlyLimit": { "val": 60000 },
    "used": { "val": 4277 },
    "onDemandCap": { "val": 0 },
    "billingPeriodStart": "2026-05-01T00:00:00+00:00",
    "billingPeriodEnd": "2026-06-01T00:00:00+00:00",
    "history": [
      {
        "billingCycle": { "year": 2026, "month": 4 },
        "includedUsed": { "val": 0 },
        "onDemandUsed": { "val": 0 },
        "totalUsed": { "val": 0 }
      }
    ]
  }
}
```

### GET /settings

Returns remote CLI settings. OpenUsage reads `subscription_tier_display` from this response and shows it as the provider plan label, for example `SuperGrok Heavy`.

Used fields:

- `used.val` — current billing period usage
- `monthlyLimit.val` — included credit limit
- `onDemandCap.val` — pay-as-you-go cap; `0` means disabled
- `billingPeriodEnd` — current billing period reset time

## Displayed Lines

| Line | Description |
|------|-------------|
| Credits used | Percent of included monthly credits used |
| Pay as you go | Disabled, or the configured pay-as-you-go cap |
| Today / Yesterday / Last 30 Days / Usage Trend | Local coordinator `updates.jsonl` under `$GROK_HOME/sessions` or `~/.grok/sessions`. Shown even without CLI login when spend exists |

## Errors

| Condition | Message |
|-----------|---------|
| Missing auth file | "Grok not logged in. Run `grok login`." |
| Expired token with no refresh token | "Grok auth expired. Run `grok login` again." |
| Refresh token rejected | "Grok auth expired. Run `grok login` again." |
| 401/403 after retry | "Grok auth expired. Run `grok login` again." |
| HTTP error | "Grok billing request failed (HTTP {status}). Try again later." |
| Network error | "Grok billing request failed. Check your connection." |
| Invalid response | "Grok billing response changed." |
