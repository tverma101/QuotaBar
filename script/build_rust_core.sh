#!/usr/bin/env bash
# Builds the quotabar-core Rust static library that backs the CQuotabarCore clang target
# (see Sources/CQuotabarCore/ and docs/development/rust-core.md).
#
# By default this builds for the host architecture only, which is all a local SwiftPM build needs.
# Set QUOTABAR_RUST_UNIVERSAL=1 to build a universal arm64 + x86_64 archive instead (used by
# RELEASE=1 ./script/build_and_run.sh). Missing rust targets are installed via rustup.
#
# Package.swift uses target/release for public builds and target/private-google/release when
# QUOTABAR_GOOGLE_PRIVATE_ACCESS=1. Each configuration also has its own Cargo intermediates.
set -euo pipefail
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-15.0}"

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
crate_dir="$repo_root/Rust/quotabar-core"

# Google-backed Antigravity live quota is a compile-time engine feature, off for public builds.
# Mirror build_and_run.sh's refusal here so invoking this script directly cannot smuggle the
# feature into a release archive.
release="${RELEASE:-0}"
google_private_access="${QUOTABAR_GOOGLE_PRIVATE_ACCESS:-0}"
if [ "$google_private_access" = "1" ] && [ "$release" = "1" ]; then
    echo "QUOTABAR_GOOGLE_PRIVATE_ACCESS=1 cannot be combined with RELEASE=1: public builds must follow Google's terms" >&2
    exit 1
fi
# Local non-release builds skip single-threaded fat LTO so codegen parallelizes and incremental
# compilation works, while keeping opt-level = 3 for scanner performance. Shipping releases keep
# the workspace defaults (lto = true, codegen-units = 1).
if [ "$release" != "1" ]; then
    export CARGO_PROFILE_RELEASE_LTO="${CARGO_PROFILE_RELEASE_LTO:-false}"
    export CARGO_PROFILE_RELEASE_CODEGEN_UNITS="${CARGO_PROFILE_RELEASE_CODEGEN_UNITS:-16}"
fi
engine_features=()
target_dir="$crate_dir/target"
if [ "$google_private_access" = "1" ]; then
    echo "==> private owner build: enabling Rust engine's google-private-access feature (not for distribution)"
    engine_features=(--features google-private-access)
    target_dir="$target_dir/private-google"
fi

if ! command -v cargo >/dev/null 2>&1; then
    echo "error: cargo not found. Install Rust (https://rustup.rs) to build the QuotaBar core." >&2
    exit 1
fi

host_triple="$(rustc -vV | awk '/^host:/ {print $2}')"
if [[ -n "${QUOTABAR_RUST_TARGET:-}" ]]; then
    # Explicit cross-target, e.g. x86_64-pc-windows-msvc or x86_64-unknown-linux-gnu.
    # Cross-linking still needs that target's linker on PATH; `cargo check --target` verifies
    # the code compiles without one.
    targets=("$QUOTABAR_RUST_TARGET")
elif [[ "${QUOTABAR_RUST_UNIVERSAL:-0}" == "1" ]]; then
    targets=(aarch64-apple-darwin x86_64-apple-darwin)
else
    targets=("$host_triple")
fi

if [ "${QUOTABAR_REMAP_BUILD_PATHS:-0}" = "1" ]; then
    # Rust embeds source locations in panic messages even in optimized builds.
    # Cargo's separator preserves flag arguments when a path contains spaces.
    separator=$'\x1f'
    rust_flags="${CARGO_ENCODED_RUSTFLAGS-}"
    if [ -z "${CARGO_ENCODED_RUSTFLAGS+x}" ] && [ -n "${RUSTFLAGS:-}" ]; then
        read -r -a rust_flag_arguments <<< "$RUSTFLAGS"
        rust_flags="$(IFS="$separator"; printf '%s' "${rust_flag_arguments[*]}")"
    fi
    cargo_home_path="${CARGO_HOME:-$HOME/.cargo}"
    if [ -d "$cargo_home_path" ]; then
        cargo_home_path="$(cd "$cargo_home_path" && pwd -P)"
    fi
    export CARGO_ENCODED_RUSTFLAGS="${rust_flags:+$rust_flags$separator}--remap-path-prefix=$repo_root=/quotabar-source${separator}--remap-path-prefix=$cargo_home_path=/cargo"
fi

for target in "${targets[@]}"; do
    if ! rustup target list --installed 2>/dev/null | grep -qx "$target"; then
        echo "==> rustup target add $target"
        rustup target add "$target"
    fi
    cargo build --release --locked --manifest-path "$crate_dir/Cargo.toml" --target-dir "$target_dir" --target "$target" \
        ${engine_features[@]+"${engine_features[@]}"}
done

out_dir="$target_dir/release"
mkdir -p "$out_dir"

# MSVC emits quotabar_core.lib; every other staticlib target emits libquotabar_core.a.
lib_name="libquotabar_core.a"
if [[ "${targets[0]}" == *-windows-* ]]; then
    lib_name="quotabar_core.lib"
fi
archives=()
for target in "${targets[@]}"; do
    archives+=("$target_dir/$target/release/$lib_name")
done

if [[ ${#archives[@]} -eq 1 ]]; then
    if ! cmp -s "${archives[0]}" "$out_dir/$lib_name"; then
        cp "${archives[0]}" "$out_dir/$lib_name"
    fi
else
    lipo -create "${archives[@]}" -output "$out_dir/libquotabar_core.a"
fi
echo "==> Rust core ready: $out_dir/$lib_name (${targets[*]})"
