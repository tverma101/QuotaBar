#!/usr/bin/env bash
# Build a portable CLI bundle: binary + resources/bundled_plugins (for INSTALL_MODE=cli).
#
# Every run: fresh `cargo build --release` and overwrites OUT for the current package.json
# version (same filename each time until you bump "version" in package.json).
# Output: quotabar-cli_<version>_<os>_<arch>.tar.gz (matches scripts/install.sh)
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

VERSION="$(node -p "require('./package.json').version")"

HOST="$(rustc -vV | sed -n 's/^host: //p')"
case "$HOST" in
  x86_64-unknown-linux-gnu)
    OS="linux"
    TAG="amd64"
    ;;
  aarch64-unknown-linux-gnu)
    OS="linux"
    TAG="arm64"
    ;;
  x86_64-apple-darwin)
    OS="darwin"
    TAG="amd64"
    ;;
  aarch64-apple-darwin)
    OS="darwin"
    TAG="arm64"
    ;;
  *)
    echo "Unsupported host: $HOST (build on Linux x86_64/aarch64 or macOS Intel/Apple Silicon)"
    exit 1
    ;;
esac

node "$ROOT/scripts/check-public-plugin-bundle.cjs" "$ROOT/src-tauri/resources/bundled_plugins"

echo "==> Building quotabar-cli (release) for $HOST"
cargo build --release -p quotabar-cli

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT

mkdir -p "$STAGE/root/resources"
cp "$ROOT/target/release/quotabar-cli" "$STAGE/root/"
cp -a "$ROOT/src-tauri/resources/bundled_plugins" "$STAGE/root/resources/"

node "$ROOT/scripts/check-public-plugin-bundle.cjs" "$STAGE/root/resources/bundled_plugins"

OUT="$ROOT/quotabar-cli_${VERSION}_${OS}_${TAG}.tar.gz"
rm -f "$OUT"
tar -czf "$OUT" -C "$STAGE/root" .
echo "==> Wrote $OUT"
ls -lh "$OUT"
