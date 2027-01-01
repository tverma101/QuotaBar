# Grok

Tracks Grok Build credit usage using the login from the Grok CLI.

## What it tracks

| Metric | Meaning |
|---|---|
| Weekly | The shared weekly pool's usage percent (the limit Grok's unified billing enforces), with the weekly reset countdown |
| Extra Usage | Pay-as-you-go cap as a status (e.g. `2500 cap` or `Disabled`) |
| Today / Yesterday / Last 30 Days | Local cost and tokens from completed Grok CLI sessions |

When Grok reports your subscription tier, QuotaBar shows it beside the provider name.

The weekly shared pool is the limit Grok enforces for unified-billing accounts (the old monthly credits meter is legacy and no longer shown). Accounts that haven't been migrated to unified billing have no weekly pool, so the Weekly tile reads "No data" there.

## Where credentials come from

Sign in once with the Grok CLI (`grok login`); QuotaBar reads the same `~/.grok/auth.json`. Access tokens refresh automatically before expiry, and rotated tokens are written back to the file. Keep the file readable and writable so QuotaBar can load your login and save refreshed tokens.

A saved account credential added in Settings on Windows uses its own token and never reads or overwrites the local Grok CLI login. Saved accounts do not include local Grok session history as their own usage.

## The spend tiles

Today / Yesterday / Last 30 Days are computed **locally** from completed Grok CLI sessions under `~/.grok/sessions/` (or `$GROK_HOME/sessions/`). Subagent usage is counted through its parent session, so parallel tasks do not inflate the totals. QuotaBar uses the cost Grok recorded for each completed turn when available; older turns without a recorded cost are estimated using the shared [model pricing](../pricing.md). Invalid token counts or recorded costs keep the last complete history instead of publishing a partial total. Days follow your Mac's local time zone, and each period shows cost and tokens together (`$4.08 · 1.2M tokens`). These amounts are separate from the credits reported by Grok's billing API, and no session data leaves your Mac. A period with no completed usage reads "No data" rather than `$0.00 · 0 tokens`.

## Troubleshooting

- **Tokens show but limits are missing** — on Windows, the card gives the reason, such as "Grok not logged in". Local token counts do not need a login; run `grok login` to bring limits back.
- **"Session expired" / auth errors** — run `grok login` again, then refresh.
- **"Grok billing request failed"** — check your connection and refresh later. A temporary network or server error while rotating a token does not by itself mean you need to sign in again.
- **"QuotaBar couldn't read Grok CLI credentials"** — check that `~/.grok/auth.json` is readable by your Mac account, then refresh.
- **"Grok auth invalid"** — `~/.grok/auth.json` is malformed or has no usable login. Run `grok login` again, then refresh.
- **Weekly shows "No data"** — your account still reports a monthly (non-weekly) period, meaning it hasn't been migrated to Grok's unified weekly billing yet.
- **Spend tiles show "No data"** — they need completed Grok CLI turns under `~/.grok/sessions/`; a turn that is still running has not been recorded yet. Finish a Grok CLI session, then refresh.

## Under the hood

`GET https://cli-chat-proxy.grok.com/v1/billing?format=credits` for the weekly pool and pay-as-you-go cap — the exact call the Grok CLI itself makes — and `…/v1/settings` for the plan name; token refresh via `auth.x.ai`. A 401/403 triggers one token refresh and retry. An invalid refresh grant asks you to sign in again; transport and server failures from the token endpoint remain network or HTTP request errors rather than expired-auth errors. The plan name changes about once a month, so it is read at most hourly (a manual refresh re-reads it) and the last known name is kept when a request fails.
