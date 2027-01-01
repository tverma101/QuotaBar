#!/usr/bin/env bash
# Runs rustfmt on the shared engine and the clippy correctness ratchet for the
# shared and Windows crates. Existing C ABI pointer-entry warnings stay allowed
# until that boundary is made unsafe explicitly; other clippy groups are not
# gated while the current tree has warnings in them.
set -euo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"

if ! command -v cargo >/dev/null 2>&1; then
    printf 'cargo is required to lint Rust.\n' >&2
    exit 2
fi

run_stage() {
    local label="$1"
    shift
    local log
    log="$(mktemp)"
    if "$@" >"$log" 2>&1; then
        printf '==> %s passed\n' "$label"
        rm -f "$log"
    else
        printf '\n==> %s FAILED\n' "$label" >&2
        cat "$log" >&2
        rm -f "$log"
        exit 1
    fi
}

clippy_flags=(-D clippy::correctness -A clippy::not_unsafe_ptr_arg_deref)

run_stage "Rust formatting (shared engine)" \
    cargo fmt --manifest-path Rust/Cargo.toml --all -- --check
run_stage "Rust clippy correctness (shared engine)" \
    cargo clippy --locked --manifest-path Rust/Cargo.toml --workspace --all-targets -- "${clippy_flags[@]}"
run_stage "Rust clippy correctness (Windows crates)" \
    cargo clippy --locked --manifest-path windows/Cargo.toml \
    -p quotabar-core -p quotabar-cli -p quotabar-engine -p quotabar-win-launcher \
    --all-targets -- "${clippy_flags[@]}"

printf 'Rust lint passed.\n'
