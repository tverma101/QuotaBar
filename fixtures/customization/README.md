# Customization Golden Fixtures

Canonical cross-platform contract cases for `quotabar_engine::customization`.

Every JSON case in `cases/` specifies:
- `name`: human-readable case description
- `method`: synchronous JSON-RPC method name in `quotabar_engine::customization::dispatch`
- `input`: request payload (fixed synthetic IDs and timestamps; no real account data)
- `expected` or `expectedErrorContains`: exact canonical JSON reply or required error substring

The exact same corpus is verified from:
1. `Rust/quotabar-engine` (`cargo test --locked --manifest-path Rust/Cargo.toml -p quotabar-engine --lib`)
2. `windows/crates/quotabar-core` (`cd windows && cargo test --locked -p quotabar-core`)
3. macOS Swift bridge (`Tests/QuotaBarTests/CustomizationFixtureTests.swift` via `CQuotabarCore`)
4. Windows frontend (`windows/src/lib/customization-fixtures.test.ts`)
