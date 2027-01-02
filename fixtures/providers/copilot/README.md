# Copilot Fixtures

These 23 synthetic cases are saved HTTP response scripts. They contain no account data or usable
credentials. Each case has a URL-ordered response list, hand-checked engine facts, and expected
Windows presentation. The fixed engine clock is 2026-07-15T11:30:00Z. The fixtures contain no
dated history or pricing lookup, so machine time zones and pricing catalogs do not change results.

The same file runs in the engine tests and the Windows core tests. The latter also runs the retained
Copilot JavaScript plugin in QuickJS through its ordinary account runtime and mock HTTP host. Both
paths replay every case twice for each of two synthetic saved tokens. The plugin uses base and extra
account IDs and a saved token; local credential discovery is disabled. No live probe runs both
implementations. The fixtures do not change provider selection. Hermes refreshes in the shared
engine by default on Windows; OpenRouter and Copilot support explicit engine opt-in, and
`QUOTABAR_ENGINE_PROVIDERS` overrides the selection for rollback.

Windows core tests also send every case twice through saved base and extra accounts, runtime
dispatch, the bridge and an injected engine containing the real Copilot provider. Each account has
a different synthetic token, and the JavaScript entry throws if dispatch reaches it. A control
without engine injection proves that entry runs and fails. The injection exists only in unit tests
and stays on one thread; it does not change the production provider allowlist or process
environment.

These dispatch tests check token-specific requests, card identity and labels, errors, cancellation,
empty history output and account-store acceptance. Missing extra-account credentials never borrow
machine discovery, while an unconfigured base account may use its Windows discovery sources. The
dispatch suite also checks rename, replacement, clearing, deletion and unreadable-store rejection.
No live HTTP or native credential store is used. A process-isolated rollout test uses the real global
engine and HTTP client through a CONNECT-rejecting loopback proxy, then proves JavaScript rollback
after restart against the same encrypted accounts.

## Checked rules

- Snapshot percent remaining is authoritative: 41% remaining means 59% used. Without that field,
  entitlement and remaining compute the percentage. Snapshots clamp to 0–100%.
- Unlimited snapshots, `-1` values and zero entitlement are skipped. If no snapshot meter remains,
  limited user quotas and monthly quotas supply Chat and Completions. Date-only reset dates are UTC
  midnight.
- Numeric strings are accepted for quotas and credits. Saved-token 401 and non-rate-limit 403
  responses classify as an invalid saved token; GitHub's 403 secondary rate limit classifies as
  rate limited; 429 and 503 keep their HTTP categories.
- Token-based billing returns personal `credits_used` as Credits, then lists organizations and reads
  org billing summaries. Copilot `ai-credits` and `ai-units` items provide Org Credits and Org Spend.
  The engine follows GitHub pagination links and requires both quantities on every included item.
- Malformed JSON and a response without usable quota data keep their decoding and not-available
  errors. Response bodies and synthetic tokens must not appear in either result.

Raw engine facts compare exactly, including numeric values, line order, error category and the
absence of local daily history. Windows presentation comparison removes null optional fields,
lowercases color hex text and drops insignificant decimal zeroes in dollar text ($12.50 equals
$12.5). It does not round numbers, reorder rows, or hide a changed displayed amount. Identity and
icon are checked separately for both base and extra accounts.

## Existing legacy differences

Every differing case records its expected legacy presentation or response sequence and an
explanation. These describe existing behavior. Explicit engine opt-in accepts these choices:

| Case | Engine | Retained Windows plugin | Decision |
| --- | --- | --- | --- |
| overage-missing-count | Omits Extra Usage when `overage_count` is absent | Shows Extra Usage `0` | Keep the engine's unknown-count behavior |
| fractional-overage | Shows Extra Usage `12.7` | Floors to `12` | Keep the engine's one-decimal count display |
| fractional-personal-credits | Shows Credits `150.9` | Floors to `150` | Keep the engine's one-decimal count display |
| plan-label-separators | `copilot_pro_plus` becomes `Copilot Pro Plus` | `Copilot_pro_plus` | Keep the engine's title-cased plan label |
| org-pagination | Follows `Link: rel="next"` and finds an organization on page 2 | Reads only the first organization page | Keep engine pagination |
| org-missing-quantities | Omits org rows when a matching item lacks quantities | Shows zero Org Credits and `$0.00` org spend | Keep the engine's unknown-quantity behavior |
| token-based-no-data | Returns no rows for an org-managed seat with no usage | Adds a Status badge saying `No usage data` | Keep the engine's empty result |
| rate-limit-403 | Recognizes a 403 secondary rate limit as rate limited | Reports an invalid saved token | Keep the engine's rate-limit classification |
| rate-limit-429 | `Copilot usage request failed (HTTP 429)...`, `rate_limited` | `Usage request failed (HTTP 429)...` | Keep the engine wording and category |
| server-failure-503 | `Copilot usage request failed (HTTP 503)...`, `http_5xx` | `Usage request failed (HTTP 503)...` | Keep the engine wording and category |
| invalid-json | `Copilot usage response invalid...`, decoding | `Usage response invalid...` | Keep the engine wording and category |

The retained plugin does not expose error categories. The comparison checks its exact error text
and badge, while the engine's category is checked against the shared facts.

## Credential-discovery differences

These fixtures use saved tokens, so they do not exercise machine credential discovery. The
following differences remain for a base account without a saved token on Windows:

- Engine discovery retries every collected editor, GitHub CLI, keychain-cache and state-file token
  in plugin order and skips duplicates. Mixed 401/403 rejections report an invalid token; a 403-only
  rejection reports denied access. The retained plugin reports all 401/403 retries with its generic
  token-invalid message.
- The engine treats a 403 secondary rate limit as rate limited and stops without trying later
  candidates. The retained plugin treats any 403 as an invalid token and continues to later
  candidates, clearing a rejected cached keychain token.
- The engine never writes the QuotaBar keychain cache or plugin state file and never clears a legacy
  cache entry. The retained plugin writes an unscoped GitHub CLI token cache and clears stale cache
  entries. Keep those writes and clears in the plugin until cutover.
- Engine discovery reports missing local credentials with its shared not-logged-in wording. The
  retained plugin says `Not logged in. Run \`gh auth login\` first.`
- Transport failures use the engine wording `Couldn't reach GitHub. Check your connection.` The
  retained plugin says `Usage request failed. Check your connection.` Dispatch and rollout tests
  cover the engine transport path; HTTP response scripts cannot reproduce it.
- Engine org billing state is remembered per credential and observes probe/rate-limit cooldowns.
  The retained plugin repeats org discovery on every refresh.

Credential discovery, missing saved tokens, cancellation, redaction and transport failures have
separate provider/account tests. Live TLS and remote HTTP, HTTPS and SOCKS5 proxy behavior were
qualified on Windows 11 with a release CLI; the
[qualification note](../../../docs/development/windows-copilot-qualification.md) records the
scenarios, limits and default-cutover assessment. The opt-in ignored test
`engine_bridge::copilot_live_tests::live_copilot_transport` repeats the saved-account path, and a
live successful usage response still needs a licensed token.

## Run and update

From the repository root:

    cargo test --locked --manifest-path Rust/Cargo.toml -p quotabar-engine --lib copilot::fixture_support
    cargo test --locked --manifest-path windows/Cargo.toml -p quotabar-core --lib copilot_fixtures_tests
    cargo test --locked --manifest-path windows/Cargo.toml -p quotabar-core --lib copilot_dispatch_tests

Normal engine and Windows core suites run these tests on macOS, Windows and Linux CI. Shared fixture
changes select those workflows through the existing routing rules.

When adding a case, add its JSON entry to `cases.json`. Derive the expected values from the saved
responses and rules above, then obtain independent review. Never copy observed output into the
expected fields without checking its meaning. An intentional changed measurement proves the
comparison fails. Run all three commands after any golden change. See issues #343 and #344 for
broader parity and cutover requirements.
