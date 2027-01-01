#!/usr/bin/env bash
# Verify public engine tests, rejection of private access, and linked public macOS products.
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
public_archive="$public_target/release/libquotabar_core.a"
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
    # Optimizing the engine is most of this stage's time and barely speeds up its tests. Dependencies stay
    # optimized, Linux CI tests the optimized engine, and the Swift suite links the optimized one.
    local profile='profile.release.package.quotabar-engine.opt-level=0'
    if [[ "$parallel_verify" == 1 ]]; then
        # Cap each of the two concurrent Cargo builds at two jobs so the 3-core / 7 GB hosted
        # runner stays within its CPU and memory budget.
        cargo test -j 2 --config "$profile" --release --locked --manifest-path "$engine" --target-dir "$public_target" --target "$host_triple"
    else
        cargo test --config "$profile" --release --locked --manifest-path "$engine" --target-dir "$public_target" --target "$host_triple"
    fi
}

start_background_stage() {
    local label="$1" tag="$2"
    shift 2
    async_label="$label"
    async_result="$work_dir/$tag.result"
    printf '\n==> %s (running alongside the public policy checks)\n' "$label"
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

reject_private_build_flags() {
    local entry release output
    for release in 0 1; do
        for entry in script/build_and_run.sh script/build_rust_core.sh; do
            if output="$(RELEASE="$release" QUOTABAR_GOOGLE_PRIVATE_ACCESS=1 bash "$entry" build 2>&1)"; then
                return 1
            fi
            [[ "$output" == *"Private Google access is unavailable in this public repository."* ]] || return 1
        done
    done
}

reject_private_manifest_flag() {
    local output
    if output="$(QUOTABAR_GOOGLE_PRIVATE_ACCESS=1 swift package dump-package 2>&1)"; then
        return 1
    fi
    [[ "$output" == *"Private Google access is unavailable in this public repository."* ]]
}

reject_private_swift_define() {
    local output
    if output="$(swiftc -typecheck -DQUOTABAR_GOOGLE_PRIVATE_ACCESS Sources/QuotaBar/Support/GoogleTermsPolicy.swift 2>&1)"; then
        return 1
    fi
    [[ "$output" == *"Private Google access is unavailable in this public repository."* ]]
}

reject_private_rust_feature() {
    local output
    if output="$(cargo check --release --locked --manifest-path "$engine" --target-dir "$public_target" --target "$host_triple" --features google-private-access 2>&1)"; then
        return 1
    fi
    [[ "$output" == *"Private Google access is unavailable in this public repository."* ]]
}

google_urls() {
    # Compiled output is not text: in a UTF-8 locale macOS awk stops at the first stray byte, so match
    # bytes instead.
    strings "$1" | LC_ALL=C awk '/https:\/\/(oauth2\.googleapis\.com|[^ \/]*cloudcode-pa\.googleapis\.com)/ {print}'
}

# Positive control for the artifact scanner, without compiling a private transport.
check_scanner_fixture() {
    local fixture output
    fixture="$(mktemp)" || return 1
    printf 'compiled \377 bytes\nhttps://oauth2.googleapis.com/token\n' > "$fixture"
    output="$(google_urls "$fixture")"
    local result=$?
    rm -f "$fixture"
    [[ "$result" == 0 && "$output" == *"https://oauth2.googleapis.com/token"* ]]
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
    # Stream public engine tests while the independent shell and Swift policy checks run.
    work_dir="$(mktemp -d)" || exit 1
    start_background_stage "Public engine tests" public-engine run_public_engine_tests
else
    stage "Public engine tests" run_public_engine_tests
fi

stage "Public build scripts reject private access" reject_private_build_flags
stage "SwiftPM manifest rejects private access" reject_private_manifest_flag
stage "Swift rejects private access" reject_private_swift_define
stage "Artifact scanner detects forbidden transport fixture" check_scanner_fixture

if [[ "$parallel_verify" == 1 ]]; then
    finish_background_stage
fi

stage "Rust rejects private access" reject_private_rust_feature
# The shared provider fixture harness needs the Windows bridge, so it runs after the public
# engine checks finish instead of competing with them for the hosted Mac's CPU.
stage "Shared provider fixtures" bash script/check_provider_fixtures.sh
if [[ "$mode" == all ]]; then
    stage "Public archive, C ABI, Swift products and test suites" bash script/test_suites.sh --build
fi
if [[ "$mode" == all ]]; then
    stage "Public archives and executables exclude private transport" check_public_artifacts
fi
finish
