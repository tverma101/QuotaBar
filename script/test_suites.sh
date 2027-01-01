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

    printf '\n==> Cross-platform parity guardrails\n'
    python3 script/check_cross_platform_parity.py
    python3 script/check_cross_platform_parity.py --self-test

    printf '\n==> Shared provider fixture contract\n'
    python3 script/check_provider_fixtures.py
    python3 script/check_provider_fixtures.py --self-test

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

checks_dir=""
checks_pid=""
shard_dir=""
panel_dir=""
cleanup() {
    # A failed step must not leave the background checks running.
    if [[ -n "$checks_pid" ]]; then kill "$checks_pid" 2>/dev/null || true; wait "$checks_pid" 2>/dev/null || true; fi
    if [[ -n "$checks_dir" ]]; then rm -rf "$checks_dir"; fi
    if [[ -n "$shard_dir" ]]; then rm -rf "$shard_dir"; fi
    if [[ -n "$panel_dir" ]]; then rm -rf "$panel_dir"; fi
}
trap cleanup EXIT

ncpu="$(sysctl -n hw.ncpu 2>/dev/null || echo 2)"
mem_bytes="$(sysctl -n hw.memsize 2>/dev/null || echo 0)"
default_jobs=2
if [[ "$ncpu" -ge 4 && "$mem_bytes" -ge 16106127360 ]]; then
    default_jobs=4
fi
jobs="${QUOTABAR_TEST_JOBS:-$default_jobs}"
if [[ ! "$jobs" =~ ^[1-9][0-9]*$ ]]; then
    printf 'QUOTABAR_TEST_JOBS must be a positive integer.\n' >&2
    exit 2
fi
default_split=0
if [[ "$ncpu" -ge 2 ]]; then
    default_split=1
fi
split_tests="${QUOTABAR_SPLIT_TESTS:-$default_split}"
if [[ "$split_tests" != 0 && "$split_tests" != 1 ]]; then
    printf 'QUOTABAR_SPLIT_TESTS must be 0 or 1.\n' >&2
    exit 2
fi
default_shards=2
if [[ "$ncpu" -ge 4 ]]; then
    default_shards=4
elif [[ "$ncpu" -ge 3 ]]; then
    default_shards=3
fi
shards="${QUOTABAR_TEST_SHARDS:-$default_shards}"
if [[ ! "$shards" =~ ^[1-4]$ ]]; then
    printf 'QUOTABAR_TEST_SHARDS must be between 1 and 4.\n' >&2
    exit 2
fi

# The script checks only read scripts and workflows, so they run while the Rust core builds.
if [[ "$script_checks" == 1 ]]; then
    checks_dir="$(mktemp -d)"
    bash script/test_suites.sh --scripts > "$checks_dir/checks.log" 2>&1 &
    checks_pid=$!
fi

printf '\n==> Rust core\n'
bash script/build_rust_core.sh --test

if [[ -n "$checks_pid" ]]; then
    checks_status=0
    wait "$checks_pid" || checks_status=$?
    checks_pid=""
    cat "$checks_dir/checks.log"
    if [[ $checks_status -ne 0 ]]; then
        printf 'The script checks failed.\n' >&2
        exit 1
    fi
fi

printf '\n==> Swift XCTest and Swift Testing suites (jobs=%s, shards=%s)\n' "$jobs" "$([[ "$split_tests" == 1 ]] && echo "$shards" || echo 1)"
swift_flags=()
if [[ ${QUOTABAR_CI_SWIFT_LINE_TABLES:-1} == 1 ]]; then
    swift_flags+=(-Xswiftc -gline-tables-only -Xcc -g0)
fi
if [[ "$split_tests" == 1 && "$shards" -gt 1 ]]; then
    swift build --build-tests -j "$jobs" --disable-index-store ${swift_flags[@]+"${swift_flags[@]}"}
    # Most tests wait more than they compute, so parallel shards share the machine well.
    # The ranges balance measured test time; the largest groups are C, F, H, P and R.
    # The final shard skips the exact union of earlier patterns, so a new test always runs once.
    case "$shards" in
        2)
            shard_filters=('^QuotaBarTests\.[A-L]')
            shard_skip='^QuotaBarTests\.[A-L]'
            ;;
        3)
            shard_filters=('^QuotaBarTests\.[A-F]' '^QuotaBarTests\.[G-O]')
            shard_skip='^QuotaBarTests\.[A-O]'
            ;;
        4)
            shard_filters=('^QuotaBarTests\.[A-E]' '^QuotaBarTests\.[F-L]' '^QuotaBarTests\.[M-Q]')
            shard_skip='^QuotaBarTests\.[A-Q]'
            ;;
    esac
    run_shard() {
        swift test --skip-build --ignore-lock --disable-index-store ${swift_flags[@]+"${swift_flags[@]}"} "$@"
    }
    shard_dir="$(mktemp -d)"
    shard_pids=()
    shard_logs=()
    for idx in "${!shard_filters[@]}"; do
        log="$shard_dir/shard-$idx.log"
        shard_logs+=("$log")
        run_shard --filter "${shard_filters[$idx]}" > "$log" 2>&1 &
        shard_pids+=($!)
    done
    last_status=0
    run_shard --skip "$shard_skip" || last_status=$?
    failed_shards=0
    [[ $last_status -ne 0 ]] && failed_shards=1
    for idx in "${!shard_pids[@]}"; do
        status=0
        wait "${shard_pids[$idx]}" || status=$?
        printf '\n==> Swift tests, shard %d\n' "$((idx + 1))"
        cat "${shard_logs[$idx]}"
        if [[ $status -ne 0 ]]; then
            failed_shards=1
        fi
    done
    if [[ $failed_shards -ne 0 ]]; then
        printf 'One or more Swift test shards failed.\n' >&2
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
    "$bin_dir/quotabar-cli" headless-panel --out "$panel_dir" \
        open usage shot usage open history shot history open speed shot speed \
        open customize shot customize open settings shot settings
fi

printf '\nAll QuotaBar test suites passed.\n'
