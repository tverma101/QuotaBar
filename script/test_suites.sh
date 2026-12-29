#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-15.0}"

if [[ $# -gt 1 || ( $# -eq 1 && "$1" != --build && "$1" != --scripts ) ]]; then
    printf 'Usage: %s [--build | --scripts]\n' "${0##*/}" >&2
    exit 2
fi

# These read the scripts and workflows, not the app, so CI runs them on Linux for every change.
run_script_checks() {
    printf '\n==> CI workflow and coverage contracts\n'
    bash script/test_ci_workflow.sh

    printf '\n==> Shell measurement-driver regression tests (mocked Swift)\n'
    bash script/test_measure_token_accounting.sh

    printf '\n==> Python pricing and CI contract tests\n'
    python3 -m unittest discover -v -s Tests -p '*Tests.py'
}
if [[ ${1:-} == --scripts ]]; then
    run_script_checks
    printf '\nAll QuotaBar script checks passed.\n'
    exit 0
fi
script_checks="${QUOTABAR_SCRIPT_CHECKS:-1}"
if [[ "$script_checks" != 0 && "$script_checks" != 1 ]]; then
    printf 'QUOTABAR_SCRIPT_CHECKS must be 0 or 1.\n' >&2
    exit 2
fi

printf '\n==> Rust core\n'
bash script/build_rust_core.sh --test

jobs="${QUOTABAR_TEST_JOBS:-2}"
if [[ ! "$jobs" =~ ^[1-9][0-9]*$ ]]; then
    printf 'QUOTABAR_TEST_JOBS must be a positive integer.\n' >&2
    exit 2
fi
split_tests="${QUOTABAR_SPLIT_TESTS:-0}"
if [[ "$split_tests" != 0 && "$split_tests" != 1 ]]; then
    printf 'QUOTABAR_SPLIT_TESTS must be 0 or 1.\n' >&2
    exit 2
fi

if [[ "$script_checks" == 1 ]]; then
    run_script_checks
fi

printf '\n==> Swift XCTest and Swift Testing suites (jobs=%s)\n' "$jobs"
swift_flags=()
if [[ ${QUOTABAR_CI_SWIFT_LINE_TABLES:-1} == 1 ]]; then
    swift_flags+=(-Xswiftc -gline-tables-only)
fi
if [[ "$split_tests" == 1 ]]; then
    swift build --build-tests -j "$jobs" --disable-index-store ${swift_flags[@]+"${swift_flags[@]}"}
    # Most tests wait more than they compute, so two halves share the machine well. The second half is
    # everything the first leaves out, so a new test always runs.
    first_half='^QuotaBarTests\.[A-GOR-Z]'
    run_half() {
        swift test --skip-build --ignore-lock --disable-index-store ${swift_flags[@]+"${swift_flags[@]}"} "$@"
    }
    half_log="$(mktemp)"
    trap 'rm -f "$half_log"' EXIT
    run_half --filter "$first_half" > "$half_log" 2>&1 &
    half_pid=$!
    second_status=0
    run_half --skip "$first_half" || second_status=$?
    first_status=0
    wait "$half_pid" || first_status=$?
    printf '\n==> Swift tests, other half\n'
    cat "$half_log"
    if [[ $first_status -ne 0 || $second_status -ne 0 ]]; then
        printf 'Swift tests failed (exit %s and %s).\n' "$second_status" "$first_status" >&2
        exit 1
    fi
else
    swift test -j "$jobs" --disable-index-store ${swift_flags[@]+"${swift_flags[@]}"}
fi

if [[ ${1:-} == --build ]]; then
    # SwiftPM builds both executable products as part of its test build graph.
    bin_dir=""
    for candidate in "$repo_root/.build/out/Products/Debug" "$repo_root/.build/arm64-apple-macosx/debug" "$repo_root/.build/x86_64-apple-macosx/debug"; do
        if [[ -x "$candidate/QuotaBar" && -x "$candidate/quotabar-cli" ]]; then
            bin_dir="$candidate"
            break
        fi
    done
    if [[ -z "$bin_dir" ]]; then
        bin_dir="$(swift build --disable-index-store ${swift_flags[@]+"${swift_flags[@]}"} --show-bin-path)"
    fi
    for product in QuotaBar quotabar-cli; do
        if [[ ! -x "$bin_dir/$product" ]]; then
            printf 'Swift test build did not produce %s.\n' "$product" >&2
            exit 1
        fi
    done

    printf '\n==> Headless panel opens every screen\n'
    panel_dir="$(mktemp -d)"
    trap 'rm -rf "$panel_dir" ${half_log:+"$half_log"}' EXIT
    "$bin_dir/quotabar-cli" headless-panel --out "$panel_dir" \
        open usage shot usage open history shot history open speed shot speed \
        open customize shot customize open settings shot settings
fi

printf '\nAll QuotaBar test suites passed.\n'
