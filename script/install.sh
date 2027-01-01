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

# Match the release workflow's canonical versions without relying on integer-width
# arithmetic (macOS ships Bash 3.2). A release outranks all betas of that release.
version_parts() {
  local pattern='^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-beta\.([1-9][0-9]*))?$'
  [[ "$1" =~ $pattern ]] || return 2
  printf '%s %s %s %s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" "${BASH_REMATCH[5]:-release}"
}
version_is_older() {
  local left_parts right_parts i a b LC_ALL=C
  local -a left right
  left_parts=$(version_parts "$1") || return 2
  right_parts=$(version_parts "$2") || return 2
  read -r -a left <<<"$left_parts"
  read -r -a right <<<"$right_parts"
  for i in 0 1 2 3; do
    a="${left[$i]}"; b="${right[$i]}"
    [ "$a" = "$b" ] && continue
    [ "$a" = release ] && return 1
    [ "$b" = release ] && return 0
    [ "${#a}" -lt "${#b}" ] && return 0
    [ "${#a}" -gt "${#b}" ] && return 1
    [[ "$a" < "$b" ]] && return 0
    return 1
  done
  return 1
}

work=""
replacement=""
committed=0
lock="${DEST%/*}/.quotabar-install.lock"
locked=0
cleanup() {
  trap '' HUP INT TERM
  # The previous app lives on the destination volume, not in the download temp
  # directory. Even an uncatchable kill leaves it available for manual recovery.
  if [ -n "$replacement" ] && [ -d "$replacement" ]; then
    if [ "$committed" != 1 ] && [ -e "$replacement/previous.app" ]; then
      if [ -e "$DEST" ]; then
        # If prepared.app still exists, the new app was not moved into DEST.
        # Do not overwrite a destination that appeared unexpectedly.
        if [ ! -e "$replacement/prepared.app" ]; then
          mv "$DEST" "$replacement/failed.app" || true
        fi
      fi
      if [ ! -e "$DEST" ] && [ ! -L "$DEST" ] && mv "$replacement/previous.app" "$DEST"; then
        printf 'Your previous copy was restored.\n' >&2
      fi
    fi
    if [ "$committed" != 1 ] && [ -e "$replacement/previous.app" ]; then
      printf 'Your previous copy is in %s\n' "$replacement" >&2
    else
      /usr/bin/trash "$replacement" 2>/dev/null || true
    fi
  fi
  if [ -n "$work" ] && [ -d "$work" ]; then /usr/bin/trash "$work" 2>/dev/null || true; fi
  if [ "$locked" = 1 ]; then rmdir "$lock" 2>/dev/null || true; fi
}

# Everything runs from here, so a download cut short cannot run half a script.
main() {
  [ "$(uname -s)" = "Darwin" ] || fail "this installer is for macOS."
  [ -n "$PUBLIC_KEY" ] || fail "no public macOS build is available yet."
  [ -w "${DEST%/*}" ] || fail "you can't write to ${DEST%/*}. Use an administrator account."
  trap cleanup EXIT
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM
  mkdir "$lock" 2>/dev/null || fail "another install is running or was interrupted. Check $lock before installing again."
  locked=1
  if [ -e "$DEST" ] && [ -z "$(plist "$DEST/Contents/Info.plist" QuotaBarUpdatePublicKey)" ] \
    && [ "${QUOTABAR_REPLACE_SOURCE_BUILD:-0}" != "1" ]; then
    fail "$DEST was built from source. Move it away first, or set QUOTABAR_REPLACE_SOURCE_BUILD=1."
  fi

  work="$(mktemp -d "${TMPDIR:-/tmp}/quotabar-install.XXXXXXXX")"
  curl -fsSL --proto '=https' "$FEED_URL" -o "$work/latest.json" || fail "couldn't reach the download page."
  local version url needs
  version="$(plist "$work/latest.json" version)" || fail "the download page is not readable."
  url="$(plist "$work/latest.json" url)" || fail "the download page is not readable."
  needs="$(plist "$work/latest.json" minimum_system_version)" || fail "the download page is not readable."
  version_parts "$version" >/dev/null || fail "the download page has an invalid version."
  if [ -e "$DEST" ] && [ -n "$(plist "$DEST/Contents/Info.plist" QuotaBarUpdatePublicKey)" ]; then
    local installed comparison
    installed="$(plist "$DEST/Contents/Info.plist" CFBundleShortVersionString)" || fail "the installed version is not readable."
    if version_is_older "$version" "$installed"; then
      fail "the offered version $version is older than the installed version $installed."
    else
      comparison=$?
      [ "$comparison" = 1 ] || fail "the installed version is not valid."
    fi
  fi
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

  # Stage the verified app beside the destination before disturbing the current
  # copy. Both replacement renames and the recovery rename are on one volume.
  replacement="$(mktemp -d "${DEST%/*}/.quotabar-install.XXXXXXXX")"
  mv "$app" "$replacement/prepared.app" || fail "the new copy could not be prepared."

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
    printf 'The previous copy will be kept in %s until the replacement is ready.\n' "$replacement"
    mv "$DEST" "$replacement/previous.app" || fail "the current copy could not be replaced."
  fi
  [ ! -e "$DEST" ] && [ ! -L "$DEST" ] || fail "the install destination appeared unexpectedly."
  mv "$replacement/prepared.app" "$DEST" || fail "the new copy could not be moved into place."

  if [ "${QUOTABAR_NO_OPEN:-0}" != "1" ]; then
    if ! /usr/bin/open -g "$DEST"; then
      [ -e "$replacement/previous.app" ] || fail "the app is in ${DEST%/*} but could not be opened."
      fail "the new copy could not be opened."
    fi
  fi
  committed=1
  printf 'QuotaBar %s is installed. Click the gauge in the menu bar.\n' "$version"
}

main "$@"
