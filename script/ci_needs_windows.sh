#!/usr/bin/env bash
set -euo pipefail

# Ordinary Markdown under windows is not compiled or bundled.
source "$(dirname -- "${BASH_SOURCE[0]}")/ci_regular_markdown_only.sh"

if ci_regular_markdown_only "${1-}" \
    windows \
    Rust/quotabar-engine \
    fixtures/accounting \
    fixtures/customization \
    fixtures/providers \
    Sources/QuotaBar/Resources/portable_layout.json \
    Sources/QuotaBar/Resources/pricing_litellm_snapshot.json \
    Sources/QuotaBar/Resources/pricing_models_dev_snapshot.json \
    Sources/QuotaBar/Resources/pricing_supplement.json \
    Sources/QuotaBar/Resources/freebuff_model_catalog.json \
    .github/workflows/windows-ci.yml \
    .github/workflows/update-feed.yml \
    script/check_provider_fixtures.py \
    script/check_provider_fixtures.sh \
    script/check_cross_platform_parity.py \
    Tests/CrossPlatformParityScriptTests.py \
    script/ci_regular_markdown_only.sh \
    script/ci_needs_windows.sh; then
    printf 'false\n'
else
    # Run Windows checks if the base is unavailable or Git cannot compare the full diff.
    printf 'true\n'
fi
