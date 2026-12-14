# Model Pricing

How QuotaBar turns token counts into estimated dollars across providers. OpenRouter usage and OpenCode usage continue to use the costs their sources report directly.

## Where prices come from

Prices are layered from four sources; when the same model appears in more than one, the earlier source wins:

1. **Pricing supplement** — a bundled JSON file with aliases for provider log and CSV names, verified price overrides, and rates for gaps in public catalogues. QuotaBar also checks the public supplement hosted by OpenUsage upstream.
2. **OpenRouter** — the live `/api/v1/models` catalogue supplies automatically discovered model IDs and published prompt/completion rates. Exact route IDs and unambiguous bare model IDs can match; OpenRouter entries are never fuzzy-matched.
3. **LiteLLM** — the community-maintained `model_prices_and_context_window.json`, used as a fallback for models OpenRouter does not list.
4. **models.dev** — a final exact-ID gap-filler for models the earlier sources miss.

The app ships the supplement and LiteLLM and models.dev snapshots for offline use and first launch. OpenRouter is cache-only after its first successful fetch. Sources refresh about once an hour under `~/Library/Application Support/QuotaBar/pricing/`; LiteLLM, models.dev, and the supplement use ETag revalidation. OpenRouter requests all pages in batches of up to 1,000 models and replaces its cached list only after every page validates. A refresh never blocks a usage scan. If OpenRouter cannot refresh, QuotaBar keeps using its last complete cached catalogue; other sources fill models that have no matching OpenRouter entry.

On Windows, the desktop app refreshes the same four sources on a single background worker and keeps each last usable catalog in its app data directory. The supplement, LiteLLM, and models.dev use ETag revalidation. Bundled prices are available offline, and models.dev IDs with conflicting prices remain unpriced by that source.

During scheduled broad accounting passes, the long-lived app checks whether catalogue revalidation is due. Engine folds use the on-disk catalogues immediately; a later eligible fold picks up any saved refresh.

A model without a curated price or an exact OpenRouter rate queues a public catalogue revalidation,
even when LiteLLM or models.dev currently supplies a fallback estimate. Repeated names are combined,
with at most one discovery fetch every five minutes. After three completed checks without an exact
priced OpenRouter route, that name stops triggering discovery; normal hourly catalogue refreshes
continue to find later releases. Unrelated catalogue rebuilds do not reset the miss cap. Failed
requests retain the existing 30-minute source backoff. Model names stay on the device: discovery only
fetches the public catalogue. The next usage refresh picks up a newly available exact rate, and
unchanged catalogue contents keep the same accounting cache identity. Ambiguous routes and models
without published prompt/completion rates stay on their safe fallback estimate or remain unpriced.

Updates to the upstream supplement can reach installed apps at their next successful pricing check. QuotaBar ships its own bundled corrections with app builds.

Updating the app also works. The supplement carries an ISO-8601 `updated_at` timestamp, and the app uses whichever of the cached and bundled copies is newer, so a build shipping fresher rates applies them straight away instead of waiting on the cache to expire. Timestamp precision matters because multiple pricing changes can land on the same day. Older date-only values remain supported. This matters most offline: without it, an old cache would shadow the shipped rates for as long as the feed stayed unreachable.

LiteLLM and models.dev cache files also carry a retrieval timestamp. For models present in both a cache and the shipped snapshot, QuotaBar uses the newer copy; models present only in the older copy remain available. Caches created by older versions without timestamps are treated as older than a dated bundled snapshot, so an offline app update can apply the shipped rate corrections immediately. A complete models.dev compact cache records its conflict-tombstone set, even when empty. This lets a newer refreshed catalogue clear a resolved conflict while preventing a legacy cache with an arbitrary provider price from undoing a bundled tombstone. When Foundation's JSON decoder cannot handle a compact cache (for example, an out-of-range number), QuotaBar retries it with a Rust parser and logs the substitution; both paths produce the same catalog shape, and if both fail the cache is treated as missing. See [Rust core](development/rust-core.md) for the exact-half-decimal story.

## How a model name resolves

Log and CSV model names rarely match a catalog key exactly. Supplement alias rules first rewrite known provider slugs. QuotaBar then checks curated supplement rates, OpenRouter exact route IDs and unique bare model IDs, LiteLLM exact rates, fast-variant rules, LiteLLM fuzzy matches (provider prefixes, dated suffixes, and separator differences), and finally exact models.dev IDs. OpenRouter prices are never fuzzy-matched, which avoids choosing between similarly named routes. If a fallback supplies a rate but OpenRouter has no exact priced route, the model name is queued locally for catalog revalidation; a later exact OpenRouter rate wins automatically. Fast variants use an exact fast rate, or an exact base rate (including the newest matching date-suffixed LiteLLM entry) with a known model-specific multiplier; a fuzzy sibling never supplies the base rate.

Codename (stealth) models get one extra exact retry: log slugs spelled with spaces or underscores are normalized to hyphens before the exact lookups are retried (`space bunny` → `space-bunny`), so the moment a public catalogue lists the codename — OpenRouter's stealth listings carry the model's real rates — discovery prices it. There is no manual mapping step: resolution, pricing, and the backfill of older days all happen automatically on later refreshes.

A provider that exports one slug per reasoning effort needs its variants collapsed onto the base route, or the same model prices once while its sibling spellings price at nothing. Cursor does this for DeepSeek V4.1 Flash 10/17 (`deepseek-v41-flash-1017-high`, `-medium`, `-max`), which now aliases to `deepseek-v4.1-flash-1017`; the dated and undated routes stay separate keys so a later price change to one cannot reprice the other.

Requests routed by [Cursor Router](https://cursor.com/docs/cursor-router.md) are a special case: instead of a slug, Cursor's export names the model it picked in plain words, like `Opus 5 (Auto Balanced)`. Cursor-scoped aliases map its CSV slugs and labels to Cursor-specific rates when those differ from the public API rate; other models keep using the shared catalog rates. Grok 4.5 and 4.6 use separate Cursor rates and aliases, while xAI logs keep xAI's cached-input prices and 200K long-context tiers. The label stays as written in the model breakdown, so you can still tell which requests the router handled.

A model no source can price is never hidden: its tokens still count toward the day's tile, the Usage Trend, the Usage History screen, and the model breakdown. Its cost is excluded, while known priced usage remains visible as a partial subtotal with a warning triangle naming the unpriced model. A day with no priced usage shows tokens without dollars. Cursor Grok Bot/Sand product rows keep their measured tokens under the product label without guessing a model rate. A `-free` suffix alone does not establish a rate or inherit one from a paid sibling; verified free models have explicit zero-rate entries in the supplement. (A session that records its own actual cost keeps showing that cost as-is.) When a catalogue later lists the model (or a codename normalizes onto an entry), the automatic discovery path prices it and every affected day backfills on the next refresh — no action needed. Cached totals are recalculated when the rates they depend on change, including rates discovered from OpenRouter.

Known subtotals are shown when the source identifies a safe partial cause, such as named unknown models, an active session, or numeric overflow. If token totals do not reconcile, or older synced history lacks enough model detail to verify the cause, QuotaBar keeps the tokens and warning but hides the uncertain dollar subtotal until a fresh source scan replaces that history.

When a source count or combined total exceeds the safe integer range, QuotaBar keeps the capped count as a lower bound and withholds model-share bars whose percentages cannot be trusted. Router `estimatedInputTokens` remains a cost-coverage hint and never changes measured token totals. If finite source costs overflow when summed, QuotaBar keeps the finite priced subtotal as a lower bound and keeps its incomplete-coverage flag; it never serializes infinity or discards the known amount.

## What the estimate includes

Costs are computed per usage event from input, cache, and output token buckets. OpenRouter supplies prompt/completion rates, cache prices when published, request-length overrides, and UTC weekday/time overrides. QuotaBar applies published minimum-prompt tiers to the whole request; GPT-6.1 Sol's official 272K boundary is exclusive, so exactly 272,000 prompt tokens keep standard rates. Event-level sources with timestamps can apply the matching UTC rate window. Aggregate logs without event timestamps use the source's base rates. Freebuff rows have timestamps but can still combine several requests, so a turn spanning a rate-window boundary remains approximate. DeepSeek V4.1 Flash and V4 Pro cost twice as much in DeepSeek's weekday peak hours (01:00–04:00 and 06:00–10:00 UTC), and the supplement carries that schedule. It cannot express DeepSeek's Chinese-public-holiday exception, so a weekday holiday can be estimated at the peak rate when DeepSeek direct would charge off-peak. When a source omits a cache-read price, QuotaBar uses the selected input rate without a cache discount; it estimates one-hour cache writes at twice the selected input rate unless an explicit rate is published in the base or a context tier. A cache-read discount published only in a specific tier applies only when that tier matches; otherwise QuotaBar falls back to the selected input price if no base cache-read price is published. Other sources may publish cache rates, long-context tiers, and fast-variant multipliers. Cursor's export combines many requests into each row, so QuotaBar uses the normal rate there rather than guessing that one request crossed the limit. When a Claude or Grok session records its own cost, that amount is used as-is. Nested Claude advisor usage has no carried cost, so it is priced separately from its tokens using the advisor model. These are public-catalog estimates, not the provider's bill: route, cache, account, subscription, and negotiated rates can differ.

When a vendor serves a model free for a limited time, QuotaBar can still use its announced list price so the estimate shows what the usage is worth. Muse Ember 1.1 works this way: it is free through December 15, 2026, and every day is priced at the rate that applies afterwards. Expired discounts are removed instead. GPT-5.6 Sol's promotional price ended on November 21, 2026, so recalculated days show the list price, including earlier days that cost less at the time.

Codex events for GPT-6.1 Sol, GPT-6.2 Sol, GPT-6 Astra, and GPT-6.2 Astra preserve their reported service tier: Fast is estimated at 2× standard, Flex and Batch at 0.5×, and Ultrafast at 6×. GPT-6.2 Ultrafast is 3× standard until OpenAI's promotional price ends on February 28, 2027. Unknown tiers and other models keep their standard or existing Codex priority pricing. The bundled LiteLLM snapshot carries GPT-6.1 Sol's published long-context tiers for offline use.

## Privacy

The pricing refresh fetches public model catalogues from OpenRouter, LiteLLM, models.dev, and the OpenUsage upstream pricing supplement. It sends no usage or log data and does not send an OpenRouter API key. If OpenRouter cannot be reached, QuotaBar uses its last cached catalogue and the other pricing sources.

## Maintainer notes

- **Supplement changes** cover provider aliases, verified overrides (including model-specific cache rates, request-length tiers in `prompt_rate_tiers`, and time-of-day rates in `utc_price_overrides`), and models missing from public catalogues, including Cursor-native names that OpenRouter cannot price. Use `cursor_alias_rules` and `cursor-` rate keys when a Cursor model's price differs from its public API rate. When renaming/removing a rate key, add its old key to `retired_pricing_keys`; when removing a global alias, add its exact regex to `retired_alias_patterns` so an older cached supplement cannot restore it. Include the complete retirement fields in each current feed; a newer feed can restore an alias by publishing its rule with that pattern absent from `retired_alias_patterns`, while legacy caches remain subordinate to bundle retirements. Ordinary model additions and rates are discovered from OpenRouter automatically. For an exceptional supplement edit, update `updated_at`. QuotaBar reads the upstream public feed; merging here does not publish that feed. The bundled copy ships with the next release for first launches.
- **Bundled snapshots** (`pricing_litellm_snapshot.json`, `pricing_models_dev_snapshot.json`): regenerate before a release with `script/update_pricing_snapshots.sh`. Staleness is not free: first launches and offline machines price only from the bundle, and the runtime merge keeps bundled-only keys alive so a long-stale bundle can resurrect rates the live feed corrected. Regenerating merges the live feeds over the previous snapshot — fresh rates win per model, models the feed dropped stay priced for historical usage. The generator records base cache-read pricing separately from tier-only cache prices, and models.dev snapshots carry a complete conflict-tombstone list. Older cached catalogues may need a fresh catalogue download before they can distinguish a synthesized base price from a published rate. When a feed drops a field (LiteLLM dropped the Opus `fast` multipliers in October 2026), pin the value in the supplement's `fast_multipliers` instead of relying on the feed.

Freebuff Desktop estimates use exact OpenRouter routes and explicit curated public-route aliases,
including the route's published UTC rate windows when a receipt has a timestamp. A historical
DeepSeek Flash Fast receipt uses the public Fast route rate only when the receipt itself names that
exact route. Ambiguous DeepSeek V4.1 Flash Fast labels use standard Flash rates as a disclosed
assumption; an exact route recorded by the receipt takes precedence.
Saved thread model selections can stand in for older receipts without model IDs, as explained in
their model details. Tokens remain measured; prices are public API comparisons, not Freebuff charges.
See [Freebuff](providers/freebuff.md).
