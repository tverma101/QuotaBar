#!/usr/bin/env bash
set -euo pipefail

# Ordinary Markdown under windows is not compiled or bundled.
source "$(dirname -- "${BASH_SOURCE[0]}")/ci_regular_markdown_only.sh"

if ci_regular_markdown_only "${1-}" \
    windows \
    Rust/quotabar-engine \
    fixtures/customization \
    Sources/QuotaBar/Resources/portable_layout.json \
    Sources/QuotaBar/Resources/pricing_litellm_snapshot.json \
    Sources/QuotaBar/Resources/pricing_models_dev_snapshot.json \
    Sources/QuotaBar/Resources/pricing_supplement.json \
    Sources/QuotaBar/Resources/freebuff_model_catalog.json \
    .github/workflows/linux-desktop-ci.yml \
    script/ci_regular_markdown_only.sh \
    script/ci_apt_install.sh \
    script/ci_needs_linux_desktop.sh; then
    printf 'false\n'
else
    # Run Linux desktop checks if the base is unavailable or Git cannot compare the full diff.
    printf 'true\n'
fi
