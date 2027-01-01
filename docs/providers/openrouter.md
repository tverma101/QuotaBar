# OpenRouter

Tracks your [OpenRouter](https://openrouter.ai) credit balance and spend from your account API key.

## What it tracks

| Metric | Meaning |
|---|---|
| Credits | Lifetime spend against the credits you've purchased (a dollar meter); hidden by default when no purchased-credit meter is returned, unless you explicitly enable it in Customize |
| Balance | Prepaid credits remaining; hidden when `/credits` omits either required total |
| Today | Spend so far today |
| This Week | Spend so far this week |
| This Month | Spend so far this month |
| Key Limit | Spend in the current limit window against this key's cap — shown only when the key has one configured and the response reports how much of it is left |

QuotaBar shows the reported tier (such as "Pay as you go" or "Free tier") beside the provider name.

## Where credentials come from

Unlike the other providers, OpenRouter has no companion app or CLI that leaves a credential on your
machine, so you supply an API key. Create one at [openrouter.ai/keys](https://openrouter.ai/keys),
then add it in **Customize → OpenRouter → API Key** (recommended): expand OpenRouter, paste the key, and Save.
The key is stored at `~/.config/quotabar/openrouter.json` and picked up on the next refresh; keys
saved by older builds at `~/.config/openusage/openrouter.json` keep working.

You can also provide the key directly (checked in this order, first match wins):

1. **Config file:** `~/.config/quotabar/openrouter.json` — the file the Settings card writes:

   ```json
   { "apiKey": "sk-or-v1-..." }
   ```

   A plain-text file containing just the key, or `~/.config/openrouter/key.json`, also work.

2. **Environment variable:** set `OPENROUTER_API_KEY` in your shell profile (e.g. `~/.zshrc` or
   `~/.zprofile`). On launch the app reads your login shell's environment, so a key exported there is
   picked up even when the app is started from Finder or the Dock — not just when run from a terminal.
   When a key is found here, the API Keys card shows it as read-only ("From environment") with a
   checkbox to override it with a saved key.

A key saved through the app overrides an environment key (the config file is checked first); removing
the saved key falls back to the environment key, or to none.

## Troubleshooting

- **"No OpenRouter API key"** — add the key in Customize → OpenRouter → API Key (or the config file / env var), then refresh.
- **"Couldn't read the saved OpenRouter API key"** — a saved config file exists but QuotaBar can't read it. The API Keys card shows an orange repair state; a valid environment key remains active and is labeled as a fallback. Check file permissions, enter a replacement, or remove the saved file, then refresh.
- **"API key invalid"** — the key was rejected (401/403). Check or recreate it at openrouter.ai/keys.

## Under the hood

Two REST calls with a `Bearer` token against `https://openrouter.ai/api/v1`:

- `GET /credits` — account-wide `total_credits` and `total_usage`; the Credits meter and Balance come
  from these only when both values are present. A partial payload does not invent a zero balance. If
  this endpoint is gated, usable tier and spend data from `/key` still appears.
- `GET /key` — best-effort: the tier, daily/weekly/monthly spend, and an optional per-key cap
  (`limit` minus `limit_remaining` for the current window). If this call fails, the balance still
  renders from `/credits`. The Key Limit meter needs both numbers: when the response carries a cap
  but no remaining amount, the meter is hidden rather than reported as fully spent.

A period spend of `$0.00` is shown as a real, measured zero (the API reports it directly) rather than
"No data". Credit values may be up to ~60 seconds stale on OpenRouter's side.

## Windows Shared Engine Preview

Windows and the Rust CLI still use the bundled OpenRouter plugin by default; Hermes is the only
provider that uses the shared engine without a setting. To opt into the same OpenRouter provider
engine used by macOS, set `QUOTABAR_ENGINE_PROVIDERS=openrouter` before starting the app or CLI. That
explicit list replaces the default selection, so Hermes returns to its plugin unless you use
`hermes,openrouter` to run both. Each saved account uses its own key; an extra account without a
usable saved key never borrows this machine's config or environment key.

The preview keeps specific network and HTTP errors and accepts the engine's existing numeric tier
flags. Live provider TLS and remote proxy behavior have not been qualified for this preview. To
roll back, leave OpenRouter out of that environment setting (or unset it) and fully quit and restart
the app or CLI. The bundled plugin resumes using the same saved accounts. No key or data migration
is needed.
