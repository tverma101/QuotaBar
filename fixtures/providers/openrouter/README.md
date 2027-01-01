# OpenRouter Fixtures

These 15 cases are synthetic. They contain no account data or usable credentials. Each file has
saved credits/key HTTP responses, hand-checked engine facts, and expected Windows presentation.
The fixed engine clock is 2026-07-15T11:30:00Z. These endpoints have no dated history or pricing
lookup, so machine time zones and pricing catalogs do not change the result.

The same files run in the engine tests and the Windows core tests. The latter also runs the retained
OpenRouter JavaScript plugin in QuickJS through its ordinary account-aware runtime and mock HTTP
host. Both paths replay every case twice. The plugin uses base and extra account IDs, with synthetic
saved keys; local credential discovery is disabled. No live probe runs both implementations.
The fixtures do not change provider selection. Hermes refreshes in the shared engine by default on
Windows; OpenRouter supports explicit engine opt-in, and `QUOTABAR_ENGINE_PROVIDERS` overrides the
selection for rollback.

Windows core tests also send every case twice through saved base and extra accounts, runtime
dispatch, the bridge and an injected engine containing the real OpenRouter provider. Each account
has a different synthetic key, and the JavaScript entry throws if dispatch reaches it. A control
without engine injection proves that entry runs and fails. The injection exists only in unit tests
and stays on one thread; it does not change the production provider allowlist or process environment.

These dispatch tests check key-specific requests, card identity and labels, errors, cancellation,
empty history output and account-store acceptance. Missing extra-account credentials never borrow
the local key, while an unconfigured base can use its temporary config file. Renaming remains valid;
removal, replacement and an unreadable store reject a collected result. No live HTTP or native
credential store is used.

## Checked rules

- Paid account: $100 credits minus $25.25 used leaves $74.75. A $20 key with $18.75 remaining has
  used $1.25. Period spend stays $0.50, $2.50 and $25.25 in Today/This Week/This Month order.
- Reported zeroes remain measurements. A zero credit total has no Credits meter but still has a
  zero balance. A missing credit total has neither. A limit without remaining amount has no meter.
- Either successful endpoint can provide useful measurements when the other fails. A plan flag
  without measurements is insufficient for a successful result.
- Numeric strings are accepted. Negative spend and remaining amounts clamp to zero. Overspent
  credits keep measured usage above the limit and show zero balance. Remaining above a key limit
  shows zero used. Non-finite numeric strings do not become measurements.
- Two auth failures classify as an invalid key. Malformed JSON and wrong data shapes classify as
  decoding failures. HTTP 429 and 5xx keep their specific error category. Error response bodies
  and the synthetic saved key must not appear in either result.

Raw engine facts compare exactly, including numeric precision, units, line order, error category
and the absence of local daily history. Windows presentation comparison removes null optional
fields, lowercases color hex text and drops insignificant decimal zeroes in dollar text
($1.00 equals $1). It does not round numbers, reorder rows, or hide a changed displayed amount.
Identity and icon are checked separately for both base and extra accounts.

## Existing legacy differences

Three cases include a separate legacy expectation and an explanation. These describe existing
behavior. Explicit engine opt-in accepts these choices:

| Case | Engine | Retained Windows plugin | Decision |
| --- | --- | --- | --- |
| server-failure | HTTP 503 message and http_5xx category | Generic no-data error | Keep the engine's specific failure |
| rate-limit | HTTP 429 message and rate_limited category | Generic no-data error | Keep the engine's specific failure |
| numeric-plan | Numeric 1 maps to Free tier, matching macOS Foundation compatibility | Only a JSON boolean sets a plan | Keep the existing engine mapping |

The retained plugin does not expose error categories. The comparison checks its exact error text
and badge, while the engine's category is checked against the shared facts. Explicit opt-in also
keeps the engine's friendly network error for transport failures and reports an unreadable saved
configuration when no usable environment fallback exists. These improve diagnostics without
changing measured usage or metric defaults.

Credential discovery, missing saved keys, cancellation and transport exceptions have separate
provider/account tests. A process-isolated rollout test uses the real global engine and HTTP client
through a CONNECT-rejecting loopback proxy, then proves JavaScript rollback after restart against
the same encrypted accounts. No live provider request is made. The synthetic corpus and local
transport tests qualify explicit opt-in; live TLS/remote proxies, the default switch and plugin
deletion remain separate cutover work.

## Run and update

From the repository root:

    cargo test --locked --manifest-path Rust/Cargo.toml -p quotabar-engine --lib openrouter::fixture_support
    cargo test --locked --manifest-path windows/Cargo.toml -p quotabar-core --lib openrouter_fixtures_tests
    cargo test --locked --manifest-path windows/Cargo.toml -p quotabar-core --lib openrouter_dispatch_tests

Normal engine and Windows core suites run these tests on macOS, Windows and Linux CI. Shared fixture
changes select those workflows through the existing routing rules.

When adding a case, add its JSON file and register it in the engine's fixture_support module. Derive
the expected values from the saved response and rules above, then obtain independent review. Never
copy observed output into the expected fields without checking its meaning. An intentional changed
measurement proves the comparison fails; another test checks that difference messages redact
credential fields and local paths. Run both commands after any golden change. See issues #343 and
#344 for broader parity and cutover requirements.
