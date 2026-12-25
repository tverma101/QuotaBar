#!/usr/bin/env bash
set -euo pipefail

base="${1-}"
if [[ -z "$base" ]]; then
    printf 'true\n'
    exit 0
fi
if git diff --quiet --no-ext-diff --no-renames "$base" HEAD -- . \
    ':(exclude,top)windows' \
    ':(exclude,top)docs' \
    ':(exclude,top,glob)*.md' \
    ':(exclude,top).github/workflows/windows-ci.yml' \
    ':(exclude,top).github/workflows/linux-ci.yml'; then
    printf 'false\n'
else
    # A missing shallow-history base, diff error, or relevant change runs the full suite.
    printf 'true\n'
fi
