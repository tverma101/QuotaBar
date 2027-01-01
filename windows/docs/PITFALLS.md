# Pitfalls

## Native tests need Windows Common Controls v6

From `windows/`, run `cargo test --locked -p quotabar --lib` to run the native Tauri unit tests.
The build script embeds the Common Controls v6 manifest in both the app and the test executable.
Tauri's default resource step only links the manifest into the app binary; without it the Windows
test executable can exit with `0xc0000139` before running any tests.

## 2026-12-31 — Shared providers must not regain Windows copies

All 11 shared providers now refresh in `Rust/quotabar-engine` through `engine_bridge.rs`; their
plugin directories and duplicate Windows scanners/pricing modules are deleted. Put provider fixes in
the engine and update `fixtures/providers/<id>/` with the checked golden output. Do not add a new
provider plugin or native scanner under `windows/` for these IDs. During the compatibility window,
`QUOTABAR_ENGINE_PROVIDERS` is a diagnostic allowlist and kill switch: it logs the active selection
at startup, and unlisted shared providers are unavailable because their legacy plugins are deleted.
`python3 script/check_cross_platform_parity.py` fails on a reintroduced retired module, duplicate
Windows pricing math, metadata drift, or missing fixture coverage.

## 2026-11-04 — Cloud Code may omit Gemini quota for an old or unversioned client identity

QuotaBar 1.6.1 displayed only the Claude/GPT Antigravity CLI quota although `agy /quota` showed Gemini five-hour and weekly quotas on the same account. The Cloud Code summary response was valid but incomplete for `User-Agent: antigravity`; the plugin accepted its two third-party buckets and skipped the legacy fallback. An isolated probe with `antigravity/cli/1.5.0` restored the Gemini buckets, while `antigravity/cli/1.0.0` reproduced the omission. Use a versioned client identity verified against the native CLI and check all expected bucket groups.
