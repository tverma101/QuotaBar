#!/usr/bin/env bash
# Selects the Linux CLI/provider-runtime CI leg. It builds the portable Rust crates
# (windows/crates/quotabar-core and quotabar-cli) plus the shared engine they link,
# so changes to any of those, to the workspace manifests, or to this workflow run it.
# Ordinary Markdown files under those trees are not compiled or bundled.
set -euo pipefail

source "$(dirname -- "${BASH_SOURCE[0]}")/ci_regular_markdown_only.sh"

if ci_regular_markdown_only "${1-}" \
    windows/crates \
    windows/Cargo.toml \
    windows/Cargo.lock \
    windows/plugins \
    Rust/quotabar-engine \
    Rust/quotabar-core \
    Rust/Cargo.toml \
    Rust/Cargo.lock \
    fixtures/accounting \
    fixtures/customization \
    fixtures/providers \
    Sources/QuotaBar/Resources/portable_layout.json \
    Sources/QuotaBar/Resources/pricing_litellm_snapshot.json \
    Sources/QuotaBar/Resources/pricing_models_dev_snapshot.json \
    Sources/QuotaBar/Resources/pricing_supplement.json \
    Sources/QuotaBar/Resources/freebuff_model_catalog.json \
    .github/workflows/linux-ci.yml \
    script/check_provider_fixtures.py \
    script/check_provider_fixtures.sh \
    script/check_cross_platform_parity.py \
    Tests/CrossPlatformParityScriptTests.py \
    script/ci_regular_markdown_only.sh \
    script/ci_apt_install.sh \
    script/ci_needs_linux.sh; then
    printf 'false\n'
else
    # Run Linux checks if the base is unavailable or Git cannot compare the full diff.
    printf 'true\n'
fi
