#!/usr/bin/env bash
# Runs the Windows app's type check, frontend and provider tests, and Rust tests side by side.
set -uo pipefail

cd "$(dirname -- "${BASH_SOURCE[0]}")/../windows" || exit 1
if [[ ! -d node_modules ]]; then
    printf 'Install the frontend dependencies first: (cd windows && bun install)\n' >&2
    exit 2
fi

logs="$(mktemp -d)"
names=("Type check" "Frontend lint" "Frontend and provider tests" "Rust core and CLI tests")
pids=()
cleanup() {
    for pid in ${pids[@]+"${pids[@]}"}; do kill "$pid" 2>/dev/null; done
    rm -rf "$logs"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

node_modules/.bin/tsc --noEmit > "$logs/0" 2>&1 &
pids+=($!)
node_modules/.bin/biome lint . > "$logs/1" 2>&1 &
pids+=($!)
node_modules/.bin/vitest run > "$logs/2" 2>&1 &
pids+=($!)
cargo test --locked -p quotabar-core -p quotabar-cli > "$logs/3" 2>&1 &
pids+=($!)

failed=0
for index in "${!names[@]}"; do
    if wait "${pids[$index]}"; then
        printf '==> %s passed\n' "${names[$index]}"
        grep -E '^ +Tests |^test result: ' "$logs/$index"
    else
        printf '\n==> %s FAILED\n' "${names[$index]}"
        cat "$logs/$index"
        failed=1
    fi
done
pids=()
exit "$failed"
