#!/usr/bin/env bash
# Verification ladder for the Rust engine port.
#
# Runs every stage even when an earlier one fails, prints a PASS/FAIL/SKIP table,
# and exits nonzero if *any* stage failed. A missing prerequisite is a SKIP with
# a reason, never a crash. See docs/rust-port-verification.md.
#
# Env: VERIFY_KEEP_LOGS=1 keeps the per-stage logs and prints their directory.
#
# The driver intentionally does NOT use `set -e`: a failing stage must not abort
# the ladder. Individual commands' exit codes are checked explicitly below.
set -uo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/quotabar-verify.XXXXXX")"
trap 'if [ "${VERIFY_KEEP_LOGS:-0}" = 1 ]; then printf "\nStage logs: %s\n" "$WORK_DIR"; else rm -rf "$WORK_DIR"; fi' EXIT

LABELS=()
STATUSES=()
DETAILS=()
FAILURES=0
BUILD_PRIVATE_OK=0
BUILD_PUBLIC_OK=0
FEATURE="google-private-access"

pass() { STAGE_STATUS=PASS; STAGE_DETAIL="${1:-}"; }
skip() { STAGE_STATUS=SKIP; STAGE_DETAIL="$1"; }
fail() { STAGE_STATUS=FAIL; STAGE_DETAIL="$1"; }

# One-line, shell-safe reason from a stage log.
reason_from() {
    local line
    line="$(grep -m1 -E '(^error(:|\[)|FAILED|fatal error|Undefined symbols|ld: |test result: FAILED|error: build failed)' "$1" 2>/dev/null || true)"
    [ -n "$line" ] || line="$(tail -n 1 "$1" 2>/dev/null || true)"
    printf '%s' "$line" | cut -c1-150
}

show_tail() {
    printf '     --- tail of %s ---\n' "$(basename "$1")"
    tail -n 8 "$1" 2>/dev/null | sed 's/^/     | /'
}

require_cargo() {
    command -v cargo >/dev/null 2>&1 || { skip "cargo not installed"; return 1; }
    return 0
}

manifest_ok() { # path -> 0 if present
    [ -f "$1" ] || { skip "missing manifest: ${1#"$ROOT"/}"; return 1; }
    return 0
}

# ---------------------------------------------------------------------------
# 1. Rust formatting. There is no Rust/Cargo.toml workspace, so check each crate.
# ---------------------------------------------------------------------------
stage_fmt() {
    require_cargo || return 0
    if ! cargo fmt --version >/dev/null 2>&1; then
        skip "rustfmt / cargo-fmt not installed"
        return 0
    fi
    local -a manifests=("$ROOT/Rust/quotabar-engine/Cargo.toml" "$ROOT/Rust/quotabar-core/Cargo.toml")
    local manifest
    for manifest in "${manifests[@]}"; do manifest_ok "$manifest" || return 0; done

    local log="$WORK_DIR/01-fmt.log" rc=0
    : > "$log"
    printf '  -> cargo fmt --check (engine, core)\n'
    for manifest in "${manifests[@]}"; do
        printf '     crate: %s\n' "$(basename "$(dirname "$manifest")")"
        cargo fmt --manifest-path "$manifest" -- --check >>"$log" 2>&1 || rc=$?
    done
    if [ "$rc" -ne 0 ]; then
        show_tail "$log"
        local first_diff
        first_diff="$(grep -m1 '^Diff in' "$log" 2>/dev/null | cut -c1-120 || true)"
        fail "cargo fmt --check found diffs (exit $rc): ${first_diff:-see 01-fmt.log} — run cargo fmt in Rust/"
    else
        pass "both crates formatted"
    fi
}

# ---------------------------------------------------------------------------
# 2 & 3. Rust unit tests.
# ---------------------------------------------------------------------------
stage_cargo_tests() { # crate-name, log-name, stdout-label, [cargo-feature]
    local crate="$1" log="$WORK_DIR/$2" manifest="$ROOT/Rust/$1/Cargo.toml" feature="${4:-}"
    require_cargo || return 0
    manifest_ok "$manifest" || return 0
    local lock="${manifest%/Cargo.toml}/Cargo.lock"
    if [ ! -f "$lock" ]; then skip "missing lockfile: ${lock#"$ROOT"/}"; return 0; fi

    if [ -n "$feature" ]; then
        printf '  -> cargo test --release --locked --features %s (%s)\n' "$feature" "$crate"
    else
        printf '  -> cargo test --release --locked (%s)\n' "$crate"
    fi
    local rc=0
    if [ -n "$feature" ]; then
        cargo test --release --locked --features "$feature" --manifest-path "$manifest" >"$log" 2>&1 || rc=$?
    else
        cargo test --release --locked --manifest-path "$manifest" >"$log" 2>&1 || rc=$?
    fi
    if [ "$rc" -eq 0 ]; then
        local summary
        summary="$(grep -m1 -E 'test result: ok\.' "$log" | cut -c1-120 || true)"
        # Cargo also emits zero-test integration/doc targets after the unit-test summary. Use the
        # first summary; otherwise a crate with real unit tests would be misreported as testless.
        if [ "$3" = core ] && printf '%s' "$summary" | grep -q 'test result: ok\. 0 passed'; then
            pass "no tests defined (treated as pass)"
        else
            pass "$summary"
        fi
        return 0
    fi
    # Defensive: a crate with no test target should never make the ladder red.
    if [ "$3" = core ] && grep -Eq 'running 0 tests|test result: ok\. 0 passed|no tests to run' "$log" \
        && ! grep -Eq '(^error|FAILED|test result: FAILED)' "$log"; then
        pass "no tests defined (treated as pass)"
        return 0
    fi
    show_tail "$log"
    fail "exit $rc: $(reason_from "$log")"
}

# ---------------------------------------------------------------------------
# 4. Static library the SwiftPM target links. Run under `bash -x` so stage 8b
#    can inspect the exact public cargo invocation without rebuilding.
# ---------------------------------------------------------------------------
stage_build_core() { # private|public
    local kind="$1"
    local script="$ROOT/script/build_rust_core.sh"
    local log="$WORK_DIR/0$([ "$kind" = private ] && echo 4 || echo 6)-build-core-$kind.log"
    if [ ! -f "$script" ]; then skip "script/build_rust_core.sh missing"; return 0; fi
    require_cargo || return 0
    local archive="$ROOT/Rust/quotabar-core/target/release/libquotabar_core.a"

    printf '  -> bash script/build_rust_core.sh (%s env, traced)\n' "$kind"
    # The archive path is shared, so the private and public builds are sequenced rather than
    # assumed equivalent. `bash -x` leaves the exact feature flags in the log for the guardrail.
    local rc=0
    if [ "$kind" = private ]; then
        QUOTABAR_GOOGLE_PRIVATE_ACCESS=1 bash -x "$script" >"$log" 2>&1 || rc=$?
    else
        env -u QUOTABAR_GOOGLE_PRIVATE_ACCESS bash -x "$script" >"$log" 2>&1 || rc=$?
    fi
    if [ "$rc" -eq 0 ]; then
        if [ -f "$archive" ]; then
            pass "$kind archive ready: ${archive#"$ROOT"/}"
        else
            fail "script succeeded but $archive is missing"
        fi
        return 0
    fi
    show_tail "$log"
    fail "$kind core build exit $rc: $(reason_from "$log")"
}

# ---------------------------------------------------------------------------
# 5 & 6. Swift compiles (private config first, per the owner's priority).
# ---------------------------------------------------------------------------
stage_swift_build() { # private|public
    local kind="$1"
    local log="$WORK_DIR/0$([ "$kind" = private ] && echo 5 || echo 6)-swift-build-$kind.log"
    local archive="$ROOT/Rust/quotabar-core/target/release/libquotabar_core.a"
    if ! command -v swift >/dev/null 2>&1; then skip "swift not installed"; return 0; fi
    if [ ! -f "$archive" ]; then skip "Rust archive missing (stage 4 did not produce it)"; return 0; fi

    printf '  -> %s swift build --target QuotaBar\n' "$kind"
    local rc=0
    if [ "$kind" = private ]; then
        # The Swift compile-time gate is a `-D` flag. Merely exporting the environment variable
        # would compile a public Swift binary while naming the stage "private".
        swift build --target QuotaBar -Xswiftc -DQUOTABAR_GOOGLE_PRIVATE_ACCESS >"$log" 2>&1 || rc=$?
    else
        swift build --target QuotaBar >"$log" 2>&1 || rc=$?
    fi
    if [ "$rc" -eq 0 ]; then
        [ "$kind" = private ] && BUILD_PRIVATE_OK=1 || BUILD_PUBLIC_OK=1
        pass "swift build succeeded ($kind)"
    else
        show_tail "$log"
        fail "$kind swift build exit $rc: $(reason_from "$log")"
    fi
}

# ---------------------------------------------------------------------------
# 7. Swift tests, only when at least one Swift compile succeeded.
# ---------------------------------------------------------------------------
stage_swift_test() {
    local log="$WORK_DIR/07-swift-test.log"
    if [ "$BUILD_PRIVATE_OK" -ne 1 ] && [ "$BUILD_PUBLIC_OK" -ne 1 ]; then
        skip "no successful Swift compile in stages 5/6"
        return 0
    fi
    if ! command -v swift >/dev/null 2>&1; then skip "swift not installed"; return 0; fi
    local archive="$ROOT/Rust/quotabar-core/target/release/libquotabar_core.a"
    if [ ! -f "$archive" ]; then skip "Rust archive missing"; return 0; fi

    printf '  -> swift test\n'
    if swift test >"$log" 2>&1; then
        pass "swift test succeeded"
    else
        local rc=$?
        show_tail "$log"
        fail "exit $rc: $(reason_from "$log")"
    fi
}

# ---------------------------------------------------------------------------
# 8a. Release builds must REFUSE QUOTABAR_GOOGLE_PRIVATE_ACCESS=1. Tested live
#     against the real script, plus a static check that a conditional (not a
#     comment) backs the refusal.
# ---------------------------------------------------------------------------
stage_guardrail_release() {
    local script="$ROOT/script/build_and_run.sh" entry rc bad="" elog
    if [ ! -f "$script" ]; then skip "script/build_and_run.sh missing"; return 0; fi

    # Both public entry points must refuse the forbidden combination: the app
    # packager and the core builder it calls.
    for entry in "$script" "$ROOT/script/build_rust_core.sh"; do
        [ -f "$entry" ] || continue
        elog="$WORK_DIR/08a-$(basename "$entry").log"
        printf '  -> RELEASE=1 QUOTABAR_GOOGLE_PRIVATE_ACCESS=1 bash script/%s\n' "$(basename "$entry")"
        rc=0
        RELEASE=1 QUOTABAR_GOOGLE_PRIVATE_ACCESS=1 bash "$entry" build >"$elog" 2>&1 || rc=$?
        if [ "$rc" -eq 0 ]; then
            bad="${bad:+$bad; }$(basename "$entry") accepted the combination (exit 0)"
        elif ! grep -Eiq 'public builds must follow Google|QUOTABAR_GOOGLE_PRIVATE_ACCESS.*RELEASE=1' "$elog"; then
            bad="${bad:+$bad; }$(basename "$entry") exited $rc without a Google-terms refusal"
        fi
    done
    if [ -n "$bad" ]; then show_tail "$WORK_DIR/08a-build_and_run.sh.log"; fail "$bad"; return 0; fi

    # The live exit proves it is not a comment. This extra check documents where.
    if ! awk '
        /QUOTABAR_GOOGLE_PRIVATE_ACCESS/ && $0 !~ /^[[:space:]]*#/ {start=NR}
        start && NR>=start && NR<=start+12 && /RELEASE/ {saw_release=1}
        start && NR>=start && NR<=start+12 && $0 ~ /exit[[:space:]]+[0-9]+/ {saw_exit=1}
        END {exit !(start && saw_release && saw_exit)}
    ' "$script"; then
        fail "refusal is not backed by an exit conditional in build_and_run.sh"
        return 0
    fi
    pass "both release entry points exit nonzero and name Google terms (tested live, code-backed)"
}

# ---------------------------------------------------------------------------
# 8b. A PUBLIC build must not enable the cargo feature. If the feature does not
#     exist yet, report the guardrail as currently unsatisfied (do not invent a
#     check). The public cargo command was captured under `bash -x` in stage 4.
# ---------------------------------------------------------------------------
stage_guardrail_public_feature() {
    local found=0 manifest toml meta
    for manifest in "$ROOT/Rust/quotabar-engine/Cargo.toml" "$ROOT/Rust/quotabar-core/Cargo.toml"; do
        [ -f "$manifest" ] || continue
        if command -v cargo >/dev/null 2>&1; then
            meta="$(cargo metadata --no-deps --format-version 1 --manifest-path "$manifest" 2>/dev/null)" || meta=""
            if [[ "$meta" == *"\"$FEATURE\""* ]]; then found=1; fi
        fi
    done
    if [ "$found" -eq 0 ]; then
        while IFS= read -r toml; do
            if grep -q "$FEATURE" "$toml" 2>/dev/null; then found=1; break; fi
        done < <(find "$ROOT/Rust" -type f -name Cargo.toml 2>/dev/null)
    fi
    if [ "$found" -eq 0 ]; then
        fail "cargo feature '$FEATURE' not found in Rust/ — guardrail currently unsatisfied (another worker is adding it)"
        return 0
    fi

    local trace="$WORK_DIR/06-build-core-public.log"
    if [ ! -f "$trace" ]; then skip "no public core-build trace (stage 4 skipped)"; return 0; fi
    local line
    line="$(grep -m1 -E -- '--features[ =][^#]*'"$FEATURE"'|[ "-]F[ =][^#]*'"$FEATURE"'|--all-features|RUSTFLAGS=.*'"$FEATURE" "$trace" 2>/dev/null || true)"
    if [ -n "$line" ]; then
        fail "public build enables '$FEATURE': $(printf '%s' "$line" | cut -c1-140)"
        return 0
    fi
    pass "public core build trace does not enable '$FEATURE'"
}

run_stage() { # table-label, function, [function args...]
    local label="$1" fn="$2"
    shift 2
    STAGE_STATUS=PASS
    STAGE_DETAIL=""
    printf '\n==> [%s] %s\n' "${label%% *}" "$label"
    "$fn" "$@" || { [ "$STAGE_STATUS" = FAIL ] || fail "internal stage error"; }
    [ "$STAGE_STATUS" = FAIL ] && FAILURES=$((FAILURES + 1))
    LABELS+=("$label")
    STATUSES+=("$STAGE_STATUS")
    DETAILS+=("${STAGE_DETAIL:-}")
    printf '    %s — %s\n' "$STAGE_STATUS" "${STAGE_DETAIL:-ok}"
}

main() {
    printf 'QuotaBar Rust-port verification — %s\n' "$ROOT"
    printf 'Logs: %s\n' "$WORK_DIR"

    run_stage "1. Rust formatting"                       stage_fmt
    run_stage "2. Engine unit tests (public)"            stage_cargo_tests "quotabar-engine" "02-engine-tests.log" engine
    run_stage "2p. Engine unit tests (private feature)"  stage_cargo_tests "quotabar-engine" "02p-engine-private-tests.log" engine google-private-access
    run_stage "3. Core unit tests"                       stage_cargo_tests "quotabar-core" "03-core-tests.log" core
    run_stage "4. Private Rust static library"           stage_build_core private
    run_stage "5. Private Swift compile"                 stage_swift_build private
    run_stage "6. Public Rust static library"            stage_build_core public
    run_stage "7. Public Swift compile"                  stage_swift_build public
    run_stage "8. Swift tests"                           stage_swift_test
    run_stage "9a. Guardrail: release refuses private"   stage_guardrail_release
    run_stage "9b. Guardrail: public excludes feature"   stage_guardrail_public_feature

    printf '\n%-5s  %-42s  %s\n' "STATUS" "STAGE" "DETAIL"
    printf '%-5s  %-42s  %s\n' "------" "------------------------------------------" "------------------------------------------------------------"
    local i
    for i in "${!LABELS[@]}"; do
        printf '%-5s  %-42s  %s\n' "${STATUSES[$i]}" "${LABELS[$i]}" "${DETAILS[$i]}"
    done

    local passed=0 skipped=0
    for i in "${!STATUSES[@]}"; do
        case "${STATUSES[$i]}" in
            PASS) passed=$((passed + 1)) ;;
            SKIP) skipped=$((skipped + 1)) ;;
        esac
    done
    printf '\n%d passed, %d failed, %d skipped\n' "$passed" "$FAILURES" "$skipped"
    [ "$FAILURES" -eq 0 ] || return 1
    return 0
}

main "$@"
