# QuotaBar Documentation

Most behavior pages cover the macOS menu-bar app. For the Windows installer, tray dashboard, and local data locations, start with [QuotaBar for Windows](../windows/README.md). For shipped changes and downloads, see the [changelog](../CHANGELOG.md) and [GitHub Releases](https://github.com/tverma101/QuotaBar/releases).

## Using QuotaBar

- [Dashboard](dashboard.md) — the popover: Usage, History, and Speed, plus reordering and keyboard shortcuts
- [Menu bar](menu-bar.md) — pinning metrics into the menu bar
- [Settings](settings.md) — every option, what it changes
- [Which Providers Are On](provider-enablement.md) — local setup discovery and provider selection
- [Refreshing & caching](refreshing.md) — when data updates and what happens when a fetch fails
- [iCloud Sync](icloud-sync.md) — how spend history is combined across Macs
- [Codex automatic resets](codex-auto-reset.md) — use banked Codex resets before they expire
- [Diagnose a problem](triage.md) — have a coding agent find out why QuotaBar is misbehaving
- [Model pricing](pricing.md) — how spend tiles price tokens, and where the rates come from
- [Privacy & usage data](privacy.md) — daily activity and optional usage analytics

## Integrations

- [Command-line interface](cli.md) — one-shot cached and forced usage reads for agents and scripts
- Local HTTP API — read your usage from other apps on `127.0.0.1:6736`. [macOS](local-http-api.md) · [Windows](../windows/docs/local-http-api.md)
- [Proxy](proxy.md) — route provider requests through SOCKS5 or HTTP(S)

## Providers

What each provider tracks, where its credentials come from, and what to do when it shows an error.

- [Antigravity](providers/antigravity.md)
- [Capy](providers/capy.md)
- [Claude](providers/claude.md)
- [Codex](providers/codex.md)
- [Copilot](providers/copilot.md)
- [Devin](providers/devin.md)
- [Factory Droid](providers/factory.md)
- [Freebuff](providers/freebuff.md)
- [Grok](providers/grok.md)
- [Grok Build](providers/cursor.md) (formerly Cursor)
- [Hermes](providers/hermes.md)
- [Muse Code](providers/muse.md)
- [OpenCode](providers/opencode.md)
- [OpenRouter](providers/openrouter.md)
- [Z.ai](providers/zai.md)
- [Provider cards](provider-cards.md) — add another service from a JSON file

## Development

How the app is built and how to extend it. Start with [Contributing](../CONTRIBUTING.md) for the
pull-request workflow.

- [Architecture](development/architecture.md) — how the code is organized, the provider pipeline, the AppKit bridge
- [Adding a provider](development/adding-a-provider.md) — the metric contract and the register/test/document steps
- [Testing](development/testing.md) — run all CI suites locally, or a focused efficiency subset
- [Debugging & capturing logs](development/debugging.md) — running a local build and streaming logs
- [Logging](development/logging.md) — the file log, log levels, subsystem tags, and what is never logged
- [Rust core](development/rust-core.md) — the macOS provider engine, C ABI, and platform services
- [Memory and SSD audit](development/memory-ssd-audit.md) — measured RAM/disk use on macOS, cache bounds, and remaining opportunities
- [Performance audit](development/performance-audit.md) — T3 Code lessons applied to local-history probes and the log sink
- [Linux support](development/linux.md) — what runs on Linux, how to build and test it
- [Verify the Rust port](development/rust-port-verification.md) — one script that checks formatting, tests both feature sets, and links the app
- [Cross-platform consolidation](development/cross-platform-consolidation.md) — proposed macOS/Windows compatibility architecture
- [Preparing a release](development/releasing.md) — building, signing, and the Windows update feed
