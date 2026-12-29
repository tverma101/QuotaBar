#!/usr/bin/env bash
set -euo pipefail

scripts="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
git init -q "$tmp/local"
git init --bare -q "$tmp/remote"
git -C "$tmp/local" remote add origin "$tmp/remote"
git -C "$tmp/local" -c user.name=Test -c user.email=test@example.invalid commit -q --allow-empty -m baseline
printf '{"version":"0.7.10-beta.1"}\n' > "$tmp/feed.json"

check() {
    bash "$scripts/check-quick-update.sh" "$1" "$tmp/feed.json" "$tmp/local"
}
assert_rejected() {
    local version="$1" expected="$2" output
    if output="$(check "$version" 2>&1)"; then
        echo "Unexpectedly accepted $version" >&2
        exit 1
    fi
    if [[ "$output" != *"$expected"* ]]; then
        printf 'Expected %s, got %s\n' "$expected" "$output" >&2
        exit 1
    fi
}

check 0.7.10-beta.2
assert_rejected 0.7.10-beta.1 'must be newer'
assert_rejected 0.7.10 'approved beta'
git -C "$tmp/local" tag v0.7.10-beta.20
git -C "$tmp/local" push -q origin refs/tags/v0.7.10-beta.20
check 0.7.10-beta.2 # A different tag with the same prefix does not fail preflight.
git -C "$tmp/local" tag v0.7.10-beta.2
git -C "$tmp/local" push -q origin refs/tags/v0.7.10-beta.2
assert_rejected 0.7.10-beta.2 'already has a tag'
git -C "$tmp/local" remote set-url origin "$tmp/unavailable"
assert_rejected 0.7.10-beta.3 'Could not check the remote'
echo 'Windows quick update preflight tests passed'
