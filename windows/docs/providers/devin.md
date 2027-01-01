# Devin

On Windows, Devin refreshes through the shared Rust engine (`Rust/quotabar-engine/src/providers/devin/`)
by default; the legacy plugin and duplicate local history scanner are deleted.

> Reverse-engineered from Devin CLI credentials and Devin app state. May change without notice.

## Overview

- **Vendor:** Cognition / Devin
- **Protocol:** Connect RPC v1, JSON over HTTPS
- **Service:** `exa.seat_management_pb.SeatManagementService`
- **Auth:** local Devin session token (`devin-session-token$...`)
- **Quota:** weekly quota percentage
- **Extra:** overage balance in micros
- **Quota requires:** `devin auth login` or a signed-in Devin app
- **Token history:** measured requests from local Devin sessions

QuotaBar gets account quota from the same local sign-in used by Devin. Token history comes from local session files and remains available when the quota request fails.

## Token History

The base Devin card shows Usage Trend by default. Expand the card for Today, Yesterday, and Last 30 Days. The same daily token counts appear in Usage History when history collection is enabled. Additional Devin account cards show their account quota, so local tokens are counted once per machine.

QuotaBar checks `%APPDATA%\devin\cli` on Windows, as well as an explicit `XDG_DATA_HOME` and the supported user-profile and Local AppData fallbacks. It reads `sessions.db` and `sessions\*\log.jsonl` when present and counts overlapping requests once. Exported transcripts are used when the session sources have no measured requests. The tiles count recorded local usage. Sessions stored only in Devin's cloud are outside that total.

## Auth Sources

An explicitly saved account is used on its own. Additional configured accounts require their own saved API key and never borrow the machine's CLI or app credentials. Only the base account without a saved key checks auth in this order:

| Order | Source | Path / key |
|---|---|---|
| 1 | Devin CLI | See platform paths below (`credentials.toml`) |
| 2 | Devin app | `state.vscdb` / `windsurfAuthStatus` (Devin app dir, legacy Windsurf fallback) |

### CLI credentials (`devin auth login`)

| OS | Path |
|---|---|
| Linux / macOS | `~/.local/share/devin/credentials.toml` |
| Windows | `%APPDATA%\devin\credentials.toml`, then the legacy `devin` and `cognition` folders under `%LOCALAPPDATA%` |
| Legacy (migration) | `~/.local/share/cognition/credentials.toml` |

### Devin Desktop app (`state.vscdb`)

Per [Devin Desktop FAQ](https://docs.devin.ai/desktop/devin-desktop-faq). QuotaBar also reads legacy Windsurf paths during the transition.

| OS | Devin path | Legacy read fallback |
|---|---|---|
| macOS | `~/Library/Application Support/Devin/User/globalStorage/state.vscdb` | `~/Library/Application Support/Windsurf/...` |
| Linux | `~/.config/Devin/User/globalStorage/state.vscdb` | `~/.config/Windsurf/...` |
| Windows | `%APPDATA%\Devin\User\globalStorage\state.vscdb` | `%APPDATA%\Windsurf\...` |

CLI credentials:

```toml
windsurf_api_key = "devin-session-token$..."
api_server_url = "https://server.codeium.com"
devin_api_url = "https://api.devin.ai"
```

Only `windsurf_api_key` and `api_server_url` are used. If `api_server_url` is missing or invalid, QuotaBar uses `https://server.codeium.com`.

App SQLite (macOS example):

```bash
sqlite3 ~/Library/Application\ Support/Devin/User/globalStorage/state.vscdb \
  "SELECT value FROM ItemTable WHERE key = 'windsurfAuthStatus'"
```

Linux:

```bash
sqlite3 ~/.config/Devin/User/globalStorage/state.vscdb \
  "SELECT value FROM ItemTable WHERE key = 'windsurfAuthStatus'"
```

Windows:

```powershell
sqlite3 "$env:APPDATA\Devin\User\globalStorage\state.vscdb" "SELECT value FROM ItemTable WHERE key = 'windsurfAuthStatus' LIMIT 1;"
```

The value is JSON:

```json
{ "apiKey": "devin-session-token$..." }
```

## GetUserStatus

```http
POST https://server.codeium.com/exa.seat_management_pb.SeatManagementService/GetUserStatus
Content-Type: application/json
Connect-Protocol-Version: 1
```

Request:

```json
{
  "metadata": {
    "apiKey": "devin-session-token$...",
    "ideName": "devin",
    "ideVersion": "1.108.2",
    "extensionName": "devin",
    "extensionVersion": "1.108.2",
    "locale": "en"
  }
}
```

Response fields used:

Observed response shape, sanitized:

```json
{
  "userStatus": {
    "teamsTier": "TEAMS_TIER_DEVIN_MAX",
    "planStatus": {
      "planInfo": {
        "planName": "Max",
        "teamsTier": "TEAMS_TIER_DEVIN_MAX",
        "hideDailyQuota": true,
        "isDevin": true,
        "billingStrategy": "BILLING_STRATEGY_QUOTA"
      },
      "availablePromptCredits": -1,
      "dailyQuotaRemainingPercent": 100,
      "overageBalanceMicros": "1829587876",
      "dailyQuotaResetAtUnix": "1780560000",
      "weeklyQuotaResetAtUnix": "1780819200"
    }
  },
  "planInfo": {
    "planName": "Max",
    "hideDailyQuota": true,
    "isDevin": true
  }
}
```

Response fields used:

| Response field | Display |
|---|---|
| `userStatus.planStatus.planInfo.planName` | Plan label |
| `userStatus.planStatus.dailyQuotaRemainingPercent` | Daily quota percent when visible; weekly fallback only when weekly percent **and** weekly reset are both missing and daily quota is hidden |
| `userStatus.planStatus.weeklyQuotaRemainingPercent` | Weekly quota percent remaining. Proto3 JSON omits zeros — a weekly reset with no percentage is treated as **0 remaining / 100% used** |
| `userStatus.planStatus.dailyQuotaResetAtUnix` | Daily reset time when daily quota is visible |
| `userStatus.planStatus.weeklyQuotaResetAtUnix` | Weekly reset time; also identifies an exhausted weekly window when the remaining percent is omitted |
| `userStatus.planStatus.overageBalanceMicros` | Extra usage balance |
| `userStatus.planStatus.planInfo.hideDailyQuota` | Hide daily quota line when `true` |

A present-but-unparsable weekly percentage is quota-unavailable (schema drift), not an exhausted window. Despite remaining-percent field names, tiles show percent **used** (`100 - remaining`).

Expired or implausible reset timestamps are not shown. A positive weekly reset still identifies an exhausted window when the weekly percentage is omitted, even if that reset time is not shown.

## Refresh strategy

1. Read CLI credentials.
2. Read Devin app SQLite auth if CLI credentials are missing or different.
3. POST `GetUserStatus` with `ideName: "devin"`.
4. Build weekly quota and extra balance lines. Show daily quota only if Devin does not mark it hidden.
5. Read measured local token history and show it on the base card, including when the quota request fails. Show the sign-in or quota error alongside any available local usage.
