#!/usr/bin/env bash
# Validate shared provider fixtures and run the runtime golden comparison.
# Usage: script/check_provider_fixtures.sh [--static-only]
set -euo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"

if [[ $# -gt 1 || ( $# -eq 1 && "$1" != --static-only ) ]]; then
    printf 'Usage: %s [--static-only]\n' "${0##*/}" >&2
    exit 2
fi

printf '\n==> Cross-platform parity guardrails\n'
python3 script/check_cross_platform_parity.py

printf '\n==> Provider fixture contract\n'
python3 script/check_provider_fixtures.py

if [[ ${1:-} == --static-only ]]; then
    exit 0
fi

printf '\n==> Provider fixture runtime goldens\n'
cargo test --locked --manifest-path windows/Cargo.toml -p quotabar-core \
    --test provider_fixtures --test engine_bridge_fixture
