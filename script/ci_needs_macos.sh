#!/usr/bin/env bash
set -euo pipefail

base="${1-}"
if [[ -z "$base" ]]; then
    printf 'true\n'
    exit 0
fi
# Script and workflow checks run on Linux for every change, so they do not need a Mac.
if git diff --quiet --no-ext-diff --no-renames "$base" HEAD -- . \
    ':(exclude,top)windows' \
    ':(exclude,top)docs' \
    ':(exclude,top,glob)*.md' \
    ':(exclude,top).github/workflows/windows-ci.yml' \
    ':(exclude,top).github/workflows/linux-ci.yml' \
    ':(exclude,top).github/workflows/linux-desktop-ci.yml' \
    ':(exclude,top).github/workflows/update-feed.yml' \
    ':(exclude,top).github/workflows/stale.yml' \
    ':(exclude,top)script/ci_needs_windows.sh' \
    ':(exclude,top)script/ci_needs_linux.sh' \
    ':(exclude,top)script/ci_needs_linux_desktop.sh' \
    ':(exclude,top)script/ci_apt_install.sh' \
    ':(exclude,top)script/test_ci_workflow.sh' \
    ':(exclude,top,glob)Tests/*.py'; then
    printf 'false\n'
else
    # A missing shallow-history base, diff error, or relevant change runs the full suite.
    printf 'true\n'
fi
