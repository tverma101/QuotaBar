# Factory Droid

Sign in with the Droid CLI, then turn on **Factory Droid** in QuotaBar's Customize screen.
The card shows the standard pool's **Session** (5-hour), **Weekly**, and **Monthly** limits for current
plans. Older token-allowance plans show **Standard** and, when included, **Premium** instead.
Uncapped or unavailable windows do not display a fake meter.

The macOS card reads Droid's existing sign-in and requests Factory's
[billing limits](https://docs.factory.com/api-reference/organization) from
`api.factory.ai`. Older paid plans use the subscription usage endpoint. QuotaBar does not
write to Droid's credentials or renew them. If macOS needs permission to read the Keychain,
use **Retry** in Customize → Provider Health. If the sign-in expired, sign in again through Droid first.

Session, Weekly, Monthly, Standard, and Premium are visible by default when available, with no menu-bar pins.
