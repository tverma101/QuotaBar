# Z.ai

Tracks [Z.ai](https://z.ai) (Zhipu AI) GLM Coding Plan usage quotas for coding subscriptions.

## What it tracks

| Metric | Meaning |
|---|---|
| Session | 5-hour rolling window token usage (percentage); suppressed when the account has no Coding Plan, otherwise visible even if the response omits the limit |
| Weekly | 7-day rolling window token usage (percentage); suppressed when the account has no Coding Plan, otherwise visible even if the response omits the limit |
| Weekend Build | A promotional one-time token grant read from local ZCode (used / total); shows its expiry and drops off the card once the grant ends; hidden when the account has none |
| Web Searches | Monthly web-search / web-reader / Zread calls (used / limit); hidden when the plan carries no web-search allowance |
| Today / Yesterday / Last 30 Days | Local ZCode usage history; sit below the caret |

When Z.ai reports your plan name, QuotaBar shows it beside the provider name. For promotional
plans (such as Start Plan) that the quota API doesn't cover, the plan name and grant come from the
local ZCode entitlement snapshot instead.

## Where credentials come from

QuotaBar uses an API key for Coding Plan quotas. Weekend Build and the local usage history read ZCode
data on this Mac independently and do not need a key.
QuotaBar reads it from the first place it finds one, in this order:

1. `~/.config/quotabar/zai.json` — `{"apiKey":"…"}` (the file Settings writes to)
2. `~/.config/zai/key.json`
3. The `ZAI_API_KEY` environment variable
4. The `GLM_API_KEY` environment variable (the legacy Zhipu name, still accepted)

Keys saved by older builds at `~/.config/openusage/zai.json` keep working.

You can also add and rotate the key from **Customize → Z.ai → API Key** without touching a file. Either
way, nothing leaves your Mac except the same API calls Z.ai's own subscription UI makes.

## Setup

1. [Subscribe to a GLM Coding plan](https://z.ai/subscribe) and get your API key from the
   [Z.ai console](https://z.ai/manage-apikey/apikey-list).
2. Add the key to QuotaBar via **Customize → Z.ai → API Key**, **or** export it:

```bash
export ZAI_API_KEY="YOUR_API_KEY"
```

3. Z.ai appears on the dashboard and (after you star a metric) the menu bar on the next refresh.

## Weekend Build

Promotional grants (like a one-time token bonus) are read from ZCode's local entitlement snapshot —
no API key involved. The row shows how much of the grant is used and, when the grant has a recorded
end date, how long it lasts; once that date passes the row is removed from display, even when the
quota refresh that would normally retire it can't run at that moment.
Grant data updates whenever ZCode refreshes its snapshot, so a fresh manual ZCode run feeds QuotaBar.

## ZCode History

The Today / Yesterday / Last 30 Days tiles come from this Mac's `~/.zcode/cli/db/db.sqlite`. They
count recorded input and output across models used in ZCode, including cached input once, and
estimate cost at public API rates. This is local app usage, not the Coding Plan quota or a billing
figure. A day with no recorded ZCode usage reads "No data" rather than a zero. They appear below
the caret and are not pinned by default. Damaged SQLite rows are skipped with a warning and a note on the card, so the rest of the history remains visible.

QuotaBar reuses local history only while the database, its WAL and rollback journal, the pricing
catalogue, and the local time zone stay unchanged. Build grants are cached separately by their
individual LevelDB files. The shared cache is bounded and atomically replaced, and frequent source
changes are coalesced to at most one disk write every five minutes while memory stays current;
recently changed files and incomplete reads never enter it and are scanned again on the next
refresh. Restarting the app preserves those checks and rechecks grant start and expiry times.

## Windows Shared Engine Preview

Windows and the Rust CLI still use the bundled Z.ai plugin by default; Hermes is the only provider
that uses the shared engine without a setting. To opt into the same Z.ai provider engine used by
macOS, set `QUOTABAR_ENGINE_PROVIDERS=zai` before starting the app or CLI. That explicit list
replaces the default selection, so Hermes returns to its plugin unless you use `hermes,zai` to run
both. Each saved account uses its own key; an extra account without a usable saved key never
borrows this machine's config or local ZCode history. The base card can use local config,
environment keys, ZCode history and entitlements.

The preview keeps the engine's quota errors and plan handling. It accepts decimal numeric strings
but rejects hexadecimal input, and reports no Coding Plan as an error rather than a warning badge.
The [Z.ai fixture guide](../../fixtures/providers/zai/README.md#existing-legacy-differences)
records these differences. Live provider TLS and remote proxy behavior have not been qualified
for this preview, and full local history parity still gates default cutover. To roll back, leave
Z.ai out of that environment setting (or unset it) and fully quit and restart the app or CLI. The
bundled plugin resumes using the same saved accounts. No key or data migration is needed.

## Under the hood

Two undocumented internal endpoints Z.ai's own subscription UI uses (stable in practice):

- `GET https://api.z.ai/api/biz/subscription/list` — plan name (best-effort; a failure here doesn't
  blank the meters). The plan name changes about once a month, so it is read at most hourly (a manual
  refresh re-reads it) and the last known name is kept when a request fails.
- `GET https://api.z.ai/api/monitor/usage/quota/limit` — the quota meters.

QuotaBar validates quota data before requesting a plan name. Malformed quota data leaves the cached
plan untouched; local ZCode history can still refresh.

The quota response carries a `limits` array, either under `data`, at the root, or as a legacy bare
array. Each `CREDIT_LIMIT` entry (called `TOKENS_LIMIT` in older responses) is a percentage quota
window; its window length decides which meter it feeds
(sub-daily → Session, multi-day → Weekly), while a `TIME_LIMIT` entry is the monthly web-search
count. If both window fields are omitted, the legacy duration is five hours; if only the count is
omitted, it is one unit. Token entries take priority over credit aliases, and the first usable
reading for each meter wins. Meters always appear in Session, Weekly, Web Searches order.
Reset times come back as epoch milliseconds. Missing required usage values are reported as
an invalid response instead of being shown as zero. Unreadable entries are skipped with a warning while their sibling meters still render. The payload is invalid only when recognized entries are damaged and no usable meter can be built; an empty or unknown limits list, or a zero web-search allowance, shows "No usage data" instead. A reset time that is zero, stale, or outside a
believable window is ignored, so the meter falls back to its own cadence ("Resets in 5h") instead of
reading "Resets soon" forever. A web-search entry with a zero cap means the plan has no web-search
allowance, so that entry is skipped rather than drawn empty; a later usable web-search entry can
still supply the meter.

## Troubleshooting

- **"No Z.ai API key"** — add a key in Customize → Z.ai → API Key, or export `ZAI_API_KEY`.
- **"Couldn't read the saved Z.ai API key"** — a saved config file exists but QuotaBar can't read it. The API Keys card shows an orange repair state; a valid environment key remains active and is labeled as a fallback. Check file permissions, enter a replacement, or remove the saved file, then refresh.
- **"Z.ai API key invalid"** — the key was rejected (401/403). Regenerate it in the
  [Z.ai console](https://z.ai/manage-apikey/apikey-list).
- **"No active GLM Coding Plan"** (amber notice by the name) — the key is valid, but the account has no
  GLM Coding Plan, so there's nothing to meter. Subscribe at [z.ai/subscribe](https://z.ai/subscribe);
  usage appears once your plan is active. Empty Session and Weekly rows are suppressed for this state.
- **Meters show "No data"** — you have a plan, but the quota endpoint returned no usable limits
  yet. The core rows stay visible so this state is distinguishable from an account with no plan. Check
  your [plan](https://z.ai/manage-apikey/coding-plan/personal/my-plan).
