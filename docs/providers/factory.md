# Factory Droid

Sign in with the Droid CLI, then turn on **Factory Droid** in QuotaBar's Customize screen.
The card shows the standard pool's **Session** (5-hour), **Weekly**, and **Monthly** limits for current
plans. Older token-allowance plans show **Standard** and, when included, **Premium** instead.
Uncapped or unavailable windows do not display a fake meter.

The macOS card reads Droid's existing sign-in and requests Factory's
[billing limits](https://docs.factory.com/api-reference/organization) from
`api.factory.ai`. Older paid plans use the subscription usage endpoint. QuotaBar does not write to Droid's credentials or renew them. Droid's Keychain decryption key is cached in memory while QuotaBar runs so scheduled refreshes avoid repeated Keychain lookups; if Droid rotates the key, QuotaBar re-reads it automatically. If macOS needs permission to read the Keychain,
use **Retry** in Customize → Provider Health. If the sign-in expired, sign in again through Droid first.

On Windows, the card shows the same limits. It reads the login Droid keeps in `.factory` and Windows
Credential Manager, and never changes it.

Session, Weekly, Monthly, Standard, and Premium are visible by default when available, with no menu-bar pins.

## Tokens and Spend

On macOS, the card also shows a usage trend, **Today**, **Yesterday**, and **Last 30 Days** from the
sessions Droid saves in `~/.factory/sessions` (or under `FACTORY_HOME`). They count toward Total Spend
and Usage History. The trend is visible by default; the other rows start On Demand.

- **Dollar amounts are estimates** at public model prices, not your Factory bill. A model without a known
  price still counts its tokens.
- **Sub-agents count once**, from their own session.
- Counts stay after Droid clears old sessions, for up to a year. QuotaBar saves only the counts, in
  `~/Library/Application Support/QuotaBar/factory-usage.json`.
- Sessions from Droid versions that do not save per-turn token figures are not included.
- Local usage still shows when you are signed out or Factory cannot be reached.

Windows shows limits only.
