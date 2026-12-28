#!/usr/bin/env bash
set -euo pipefail

# Markdown and `windows/docs` changes cannot affect Windows builds or tests.
if [[ -n "${1-}" ]] && git diff --quiet --no-ext-diff --no-renames "$1" HEAD -- \
    windows \
    ':(exclude)windows/docs' \
    ':(exclude,glob)windows/**/*.md' \
    Rust/quotabar-engine \
    Sources/QuotaBar/Resources/pricing_litellm_snapshot.json \
    Sources/QuotaBar/Resources/pricing_models_dev_snapshot.json \
    .github/workflows/windows-ci.yml \
    .github/workflows/update-feed.yml \
    script/ci_needs_windows.sh; then
    printf 'false\n'
else
    # Run Windows checks if the base is unavailable or Git cannot compare the full diff.
    printf 'true\n'
fi
