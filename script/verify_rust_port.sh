#!/usr/bin/env bash
# Verify both Cargo feature sets and the linked public macOS products from one checkout.
set -uo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1
engine="Rust/quotabar-engine/Cargo.toml"
core="Rust/quotabar-core/Cargo.toml"
public_archive="Rust/quotabar-core/target/release/libquotabar_core.a"
private_archive="Rust/quotabar-core/target/private-google/release/libquotabar_core.a"
jobs="${QUOTABAR_TEST_JOBS:-2}"
passed=0
failed=0

# Configuration is chosen here so a caller's shell flags cannot change which target a stage verifies.
unset QUOTABAR_GOOGLE_PRIVATE_ACCESS RELEASE QUOTABAR_RUST_UNIVERSAL QUOTABAR_RUST_TARGET

stage() {
    local label="$1"
    shift
    printf '\n==> %s\n' "$label"
    if "$@"; then
        printf 'PASS  %s\n' "$label"
        passed=$((passed + 1))
    else
        printf 'FAIL  %s\n' "$label" >&2
        failed=$((failed + 1))
    fi
}

reject_release_with_private_access() {
    local entry output
    for entry in script/build_and_run.sh script/build_rust_core.sh; do
        if output="$(RELEASE=1 QUOTABAR_GOOGLE_PRIVATE_ACCESS=1 bash "$entry" build 2>&1)"; then
            return 1
        fi
        printf '%s\n' "$output"
        [[ "$output" == *"cannot be combined with RELEASE=1"* ]] || return 1
    done
}

check_public_artifacts() {
    local output public_bin product
    # The private archive is a positive control for the same marker used to check the public one.
    output="$(strings "$private_archive" | awk '/https:\/\/(oauth2\.googleapis\.com|[^ \/]*cloudcode-pa\.googleapis\.com)/ {print}')" || return 1
    [[ -n "$output" ]] || return 1
    output="$(strings "$public_archive" | awk '/https:\/\/(oauth2\.googleapis\.com|[^ \/]*cloudcode-pa\.googleapis\.com)/ {print}')" || return 1
    [[ -z "$output" ]] || return 1
    public_bin="$(swift build --show-bin-path)" || return 1
    for product in QuotaBar quotabar-cli; do
        output="$(strings "$public_bin/$product" | awk '/\/api\/v1\/(freebuff\/(session|models)|cloud\/history)/ {print}')" || return 1
        [[ -z "$output" ]] || return 1
    done
}

stage "Engine formatting" cargo fmt --manifest-path "$engine" -- --check
stage "Core formatting" cargo fmt --manifest-path "$core" -- --check
stage "Public engine tests" cargo test --release --locked --manifest-path "$engine"
stage "Private Google engine tests" cargo test --release --locked --manifest-path "$engine" --features google-private-access
stage "C ABI tests" cargo test --release --locked --manifest-path "$core"
stage "Private Google archive" env QUOTABAR_GOOGLE_PRIVATE_ACCESS=1 bash script/build_rust_core.sh
stage "Private Google Swift products" env QUOTABAR_GOOGLE_PRIVATE_ACCESS=1 swift build -j "$jobs" --disable-index-store --scratch-path .build/private-google -Xswiftc -DQUOTABAR_GOOGLE_PRIVATE_ACCESS
stage "Public archive" bash script/build_rust_core.sh
stage "Public Swift tests and products" swift test -j "$jobs" --disable-index-store
stage "Release rejects private access" reject_release_with_private_access
stage "Public archives and executables exclude private transport" check_public_artifacts

printf '\n%d passed, %d failed\n' "$passed" "$failed"
[[ "$failed" -eq 0 ]]
