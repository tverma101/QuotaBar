#!/usr/bin/env bash
set -euo pipefail

# Markdown and `windows/docs` changes cannot affect the Linux desktop build or tests.
if [[ -n "${1-}" ]] && git diff --quiet --no-ext-diff --no-renames "$1" HEAD -- \
    windows \
    ':(exclude)windows/docs' \
    ':(exclude,glob)windows/**/*.md' \
    Rust/quotabar-engine \
    Sources/QuotaBar/Resources/pricing_litellm_snapshot.json \
    Sources/QuotaBar/Resources/pricing_models_dev_snapshot.json \
    Sources/QuotaBar/Resources/pricing_supplement.json \
    .github/workflows/linux-desktop-ci.yml \
    script/ci_needs_linux_desktop.sh; then
    printf 'false\n'
else
    # Run Linux desktop checks if the base is unavailable or Git cannot compare the full diff.
    printf 'true\n'
fi
