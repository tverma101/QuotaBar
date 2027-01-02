# Z.ai Quota Fixtures

These 41 synthetic cases contain saved HTTP responses, independently checked engine facts and
Windows presentation. They contain no account data or usable credentials. The fixed clock is
2026-07-15T11:30:00Z. Expectations are literal measurements and arithmetic, not captured provider
output. The engine and Windows core suites read the same corpus.

Every case runs twice for a base identity and twice for an extra identity, with different saved
keys. The real shared provider handles quota validation, subscription admission and normalization.
Windows also runs the retained JavaScript plugin through its ordinary QuickJS account runtime and
HTTP mock. Tests check identity, selected-key authorization, endpoint order, repeatability, empty
history output and secret exclusion. Engine manual refreshes reread the optional subscription so
the corpus does not depend on cache age. Other account and dispatch tests cover subscription cache
isolation, cancellation and real temporary ZCode data.

Local credential discovery is disabled. The shared provider has empty temporary ZCode sources;
the plugin receives an empty ZCode scan. Neither path uses live HTTP or a native credential store.
No live probe compares both implementations. Z.ai supports explicit engine opt-in on Windows
(`QUOTABAR_ENGINE_PROVIDERS=zai`); the bundled plugin remains the default and rollback path.
Process-isolated rollout tests drive the real global engine and HTTP client through a local
CONNECT-rejecting proxy, then restart without the selection to prove routing returns to the
retained plugin while the same encrypted saved accounts stay on disk; no live provider request is
made. The rollback launch replaces the plugin script with a trap, so it verifies routing and
preserved accounts, not plugin transport. The production rollout case has empty ZCode sources, so
history payload emission is covered by the synthetic dispatch tests.

## Checked Rules

- The three accepted shapes are an object containing `data.limits`, a root `limits` object and a
  bare limits array. An invalid envelope, non-array limits or non-object entry invalidates the
  response, even alongside valid entries.
- Session 12.5/100 uses five hours: 5 × 3,600,000 = 18,000,000 ms. Weekly 40/100 uses
  604,800,000 ms. Web Searches 1828/4000 uses 2,592,000,000 ms; its utilization is 45.7%.
- Numeric strings and recorded zeroes are measurements. Token percentages are authoritative;
  they clamp to 0–100 independently of accompanying token counts. Web-search counts can exceed
  their allowance and are preserved without clamping.
- Omitted unit and count mean the legacy five-hour session. A supplied unit with omitted count
  means one unit; hours, days, weeks and 30-day months retain their durations. Explicit nulls are
  damaged values. Fractional counts truncate to whole milliseconds. Durations must fit JavaScript's
  positive safe-integer range; the large valid fixture is 2,500,000,000 hours × 3,600,000 ms.
- Either `type` or `name` can select a limit. Token aliases precede credit aliases; the first
  usable measurement per label wins. The output order is Session, Weekly, Web Searches. A bad
  token entry can recover through a credit alias. Duplicate measurements are never summed.
- Damaged entries do not hide useful siblings. Malformed and zero-cap web-search entries do not
  hide a later usable allowance. Only damaged recognized entries with no usable meter cause an
  invalid-response error; empty or unknown limits and a zero web allowance produce no-data status.
- Reset times are epoch milliseconds. At the fixed clock N, N+1 and N+63,072,000,000 are accepted;
  N, zero, nonfinite strings and N+63,072,000,001 are ignored without losing measured usage.
- Authentication, HTTP errors, malformed quota and no Coding Plan never request a subscription.
  Subscription failure or invalid JSON does not discard valid quota measurements.

The negative control changes Session from 12.5 to 12.51 and must fail. Presentation comparison
keeps measured values, row order, reset instants and periods; it only removes absent optional fields,
normalizes color case and trims insignificant dollar-text zeroes. The shared comparison helper also
proves that changed amounts and reordered rows remain different.

## Existing Legacy Differences

Every differing case records its expected legacy presentation and explanation:

- Invalid-key wording in the shared engine includes Z.ai's key-management address.
- No Coding Plan is a shared NotAvailable error that clears stale menu quota state. The plugin
  returns a no-data badge with a warning. Both suppress quota meters and subscription requests.
- The shared engine accepts decimal numeric strings. JavaScript's Number conversion also accepts
  hexadecimal strings; that nondecimal input remains intentionally invalid in the shared engine.

These fixtures qualify quota normalization only. Default cutover still requires full history detail
and input/output preservation, plus live TLS and remote proxy qualification. The explicit opt-in
has local rollout routing and account-preservation coverage.
