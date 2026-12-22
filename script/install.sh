#!/bin/bash
# Installs the current public QuotaBar build for macOS:
#
#   curl -fsSL https://raw.githubusercontent.com/tverma101/QuotaBar/main/script/install.sh | bash
#
# It downloads QuotaBar from this repository, checks its signature, and puts it in Applications.
# It needs no administrator password and changes no macOS security setting.
set -euo pipefail

# The public half of QuotaBar's macOS update key (base64 DER, P-256). The app is built with this value.
PUBLIC_KEY=""
FEED_URL="https://raw.githubusercontent.com/tverma101/QuotaBar/update-feed/macos/latest.json"
BUNDLE_ID="com.tverma101.quotabar"
DEST="${QUOTABAR_INSTALL_DIR:-/Applications}/QuotaBar.app"

fail() { printf 'QuotaBar was not installed: %s\n' "$1" >&2; exit 1; }
plist() { /usr/bin/plutil -extract "$2" raw -o - "$1" 2>/dev/null; }

work=""
cleanup() { if [ -n "$work" ] && [ -d "$work" ]; then /usr/bin/trash "$work" 2>/dev/null || true; fi; }

# Everything runs from here, so a download cut short cannot run half a script.
main() {
  [ "$(uname -s)" = "Darwin" ] || fail "this installer is for macOS."
  [ -n "$PUBLIC_KEY" ] || fail "no public macOS build is available yet."
  [ -w "${DEST%/*}" ] || fail "you can't write to ${DEST%/*}. Use an administrator account."
  if [ -e "$DEST" ] && [ -z "$(plist "$DEST/Contents/Info.plist" QuotaBarUpdatePublicKey)" ] \
    && [ "${QUOTABAR_REPLACE_SOURCE_BUILD:-0}" != "1" ]; then
    fail "$DEST was built from source. Move it away first, or set QUOTABAR_REPLACE_SOURCE_BUILD=1."
  fi

  work="$(mktemp -d "${TMPDIR:-/tmp}/quotabar-install.XXXXXXXX")"
  trap cleanup EXIT
  curl -fsSL --proto '=https' "$FEED_URL" -o "$work/latest.json" || fail "couldn't reach the download page."
  local version url needs
  version="$(plist "$work/latest.json" version)" || fail "the download page is not readable."
  url="$(plist "$work/latest.json" url)" || fail "the download page is not readable."
  needs="$(plist "$work/latest.json" minimum_system_version)" || fail "the download page is not readable."
  case "$url" in
    *..*) fail "the download address is not QuotaBar's." ;;
    https://raw.githubusercontent.com/tverma101/QuotaBar/*) ;;
    https://github.com/tverma101/QuotaBar/releases/download/*) ;;
    *) fail "the download address is not QuotaBar's." ;;
  esac
  [ "$(/usr/bin/sw_vers -productVersion | cut -d. -f1)" -ge "${needs%%.*}" ] || fail "it needs macOS $needs or later."

  printf 'Downloading QuotaBar %s…\n' "$version"
  curl -fL --progress-bar --proto '=https' "$url" -o "$work/QuotaBar.zip" || fail "the download failed."
  plist "$work/latest.json" signature | /usr/bin/base64 -D > "$work/signature" || fail "the signature is not readable."
  printf -- '-----BEGIN PUBLIC KEY-----\n%s\n-----END PUBLIC KEY-----\n' "$(printf %s "$PUBLIC_KEY" | fold -w 64)" > "$work/key.pem"
  /usr/bin/openssl dgst -sha256 -verify "$work/key.pem" -signature "$work/signature" "$work/QuotaBar.zip" >/dev/null 2>&1 \
    || fail "the download's signature is not valid."

  /usr/bin/ditto -x -k "$work/QuotaBar.zip" "$work/unpacked" || fail "the download could not be opened."
  local app="$work/unpacked/QuotaBar.app"
  [ "$(plist "$app/Contents/Info.plist" CFBundleIdentifier)" = "$BUNDLE_ID" ] || fail "the download is not QuotaBar."
  [ "$(plist "$app/Contents/Info.plist" CFBundleShortVersionString)" = "$version" ] || fail "the download is a different version."
  /usr/bin/codesign --verify --deep --strict "$app" 2>/dev/null || fail "the app is damaged."

  if [ -e "$DEST" ]; then
    # Match the full path, so a copy running from another folder keeps running.
    local pid
    for pid in $(/usr/bin/pgrep -x QuotaBar || true); do
      if [ "$(/bin/ps -p "$pid" -o comm= || true)" = "$DEST/Contents/MacOS/QuotaBar" ]; then
        kill "$pid" 2>/dev/null || true
        for _ in $(seq 1 50); do kill -0 "$pid" 2>/dev/null || break; sleep 0.2; done
        kill -0 "$pid" 2>/dev/null && fail "QuotaBar is still running. Quit it and try again."
      fi
    done
    mv "$DEST" "$work/previous.app" || fail "the current copy could not be replaced."
    if ! mv "$app" "$DEST"; then
      mv "$work/previous.app" "$DEST" || printf 'Your previous copy is in %s\n' "$work" >&2
      work=""
      fail "the new copy could not be moved into place."
    fi
  else
    mv "$app" "$DEST" || fail "the new copy could not be moved into place."
  fi

  if [ "${QUOTABAR_NO_OPEN:-0}" != "1" ]; then
    /usr/bin/open -g "$DEST" || fail "it is in ${DEST%/*} but could not be opened."
  fi
  printf 'QuotaBar %s is installed. Click the gauge in the menu bar.\n' "$version"
}

main "$@"
