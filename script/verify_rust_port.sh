#!/usr/bin/env bash
# Verify both Cargo feature sets and the linked public macOS products from one checkout.
set -uo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1
# CI splits the work across two runners. The one that ran the public suite checks its own artifacts with
# --public-artifacts; the other runs everything else with --without-public-suite.
mode="${1:-all}"
if [[ $# -gt 1 || ! "$mode" =~ ^(all|--without-public-suite|--public-artifacts)$ ]]; then
    printf 'Usage: %s [--without-public-suite | --public-artifacts]\n' "${0##*/}" >&2
    exit 2
fi
engine="Rust/quotabar-engine/Cargo.toml"
public_target="Rust/quotabar-core/target"
private_target="$public_target/private-google"
public_archive="$public_target/release/libquotabar_core.a"
private_archive="$private_target/release/libquotabar_core.a"
jobs="${QUOTABAR_TEST_JOBS:-2}"
parallel_verify="${QUOTABAR_VERIFY_PARALLEL:-0}"
if [[ "$parallel_verify" != 0 && "$parallel_verify" != 1 ]]; then
    printf 'QUOTABAR_VERIFY_PARALLEL must be 0 or 1.\n' >&2
    exit 2
fi
passed=0
failed=0
work_dir=""
cleanup() {
    if [[ -n "$work_dir" ]]; then
        rm -rf "$work_dir"
    fi
}
trap cleanup EXIT

# Configuration is chosen here so a caller's shell flags cannot change which target a stage verifies.
unset QUOTABAR_GOOGLE_PRIVATE_ACCESS RELEASE QUOTABAR_RUST_UNIVERSAL QUOTABAR_RUST_TARGET
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-15.0}"
host_triple="$(rustc -vV | awk '/^host:/ {print $2}')" || exit 1
swift_flags=(-Xswiftc -DQUOTABAR_GOOGLE_PRIVATE_ACCESS)
if [[ ${QUOTABAR_CI_SWIFT_LINE_TABLES:-0} == 1 ]]; then
    swift_flags+=(-Xswiftc -gline-tables-only)
fi

record_stage_result() {
    local label="$1" ok="$2"
    if [[ "$ok" == 1 ]]; then
        printf 'PASS  %s\n' "$label"
        passed=$((passed + 1))
    else
        printf 'FAIL  %s\n' "$label" >&2
        failed=$((failed + 1))
    fi
}

stage() {
    local label="$1"
    shift
    printf '\n==> %s\n' "$label"
    if "$@"; then
        record_stage_result "$label" 1
    else
        record_stage_result "$label" 0
    fi
}

run_public_engine_tests() {
    if [[ "$parallel_verify" == 1 ]]; then
        # Cap each of the two concurrent Cargo builds at two jobs so the 3-core / 7 GB hosted
        # runner stays within its CPU and memory budget.
        cargo test -j 2 --release --locked --manifest-path "$engine" --target-dir "$public_target" --target "$host_triple"
    else
        cargo test --release --locked --manifest-path "$engine" --target-dir "$public_target" --target "$host_triple"
    fi
}

run_private_engine_tests() {
    if [[ "$parallel_verify" == 1 ]]; then
        cargo test -j 2 --release --locked --manifest-path "$engine" --target-dir "$private_target" --target "$host_triple" --features google-private-access
    else
        cargo test --release --locked --manifest-path "$engine" --target-dir "$private_target" --target "$host_triple" --features google-private-access
    fi
}

start_background_stage() {
    local label="$1" tag="$2"
    shift 2
    async_label="$label"
    async_result="$work_dir/$tag.result"
    printf '\n==> %s (running alongside the private verification ladder)\n' "$label"
    (
        if "$@" 2>&1 | awk -v tag="[$tag] " '{ print tag $0; fflush() }' | tee "$work_dir/$tag.log"; then
            printf 'pass\n' > "$async_result"
        else
            printf 'fail\n' > "$async_result"
        fi
    ) &
    async_pid=$!
}

finish_background_stage() {
    wait "$async_pid" || true
    local result=""
    if [[ -f "$async_result" ]]; then
        result="$(<"$async_result")"
    fi
    if [[ "$result" == pass ]]; then
        record_stage_result "$async_label" 1
    else
        record_stage_result "$async_label" 0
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

google_urls() {
    # Compiled output is not text: in a UTF-8 locale macOS awk stops at the first stray byte, so match
    # bytes instead.
    strings "$1" | LC_ALL=C awk '/https:\/\/(oauth2\.googleapis\.com|[^ \/]*cloudcode-pa\.googleapis\.com)/ {print}'
}

# Proves that google_urls finds the private transport where it exists, so finding none in the public
# archive means something.
check_private_archive() {
    local output
    output="$(google_urls "$private_archive")" || return 1
    [[ -n "$output" ]]
}

check_public_artifacts() {
    local output public_bin product
    output="$(google_urls "$public_archive")" || return 1
    [[ -z "$output" ]] || return 1
    public_bin="$(swift build --show-bin-path)" || return 1
    for product in QuotaBar quotabar-cli; do
        output="$(strings "$public_bin/$product" | LC_ALL=C awk '/\/api\/v1\/(freebuff\/(session|models)|cloud\/history)/ {print}')" || return 1
        [[ -z "$output" ]] || return 1
    done
}

finish() {
    printf '\n%d passed, %d failed\n' "$passed" "$failed"
    [[ "$failed" -eq 0 ]]
    exit
}

if [[ "$mode" == --public-artifacts ]]; then
    stage "Public archives and executables exclude private transport" check_public_artifacts
    finish
fi

stage "Engine formatting" cargo fmt --manifest-path "$engine" -- --check
stage "Core formatting" cargo fmt --manifest-path Rust/quotabar-core/Cargo.toml -- --check

if [[ "$parallel_verify" == 1 ]]; then
    # The public engine tests use their own target directory and do not depend on the private
    # ladder, so stream their output while the private stages run.
    work_dir="$(mktemp -d)" || exit 1
    start_background_stage "Public engine tests" public-engine run_public_engine_tests
else
    stage "Public engine tests" run_public_engine_tests
fi

stage "Private Google engine tests" run_private_engine_tests
stage "Private Google archive" env QUOTABAR_GOOGLE_PRIVATE_ACCESS=1 bash script/build_rust_core.sh
stage "Private Google Swift products" env QUOTABAR_GOOGLE_PRIVATE_ACCESS=1 swift build -j "$jobs" --disable-index-store --scratch-path .build/private-google "${swift_flags[@]}"

if [[ "$parallel_verify" == 1 ]]; then
    finish_background_stage
fi

if [[ "$mode" == all ]]; then
    stage "Public archive, C ABI, Swift products and test suites" bash script/test_suites.sh --build
fi
stage "Release rejects private access" reject_release_with_private_access
stage "Private archive contains the private transport" check_private_archive
if [[ "$mode" == all ]]; then
    stage "Public archives and executables exclude private transport" check_public_artifacts
fi
finish
