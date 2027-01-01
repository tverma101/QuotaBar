#!/usr/bin/env bash
set -euo pipefail

# Builds QuotaBar, stages a signed .app bundle under dist/, and launches it in place by default.
# The dev build:
#   - is signed with a stable Apple Development identity, so keychain/permission grants stick across
#     rebuilds (macOS keys those to the signing identity + bundle id, not the install location);
#   - uses its own bundle id (com.tverma101.quotabar.dev), so it never touches the real installed
#     app's settings or keychain. To run against the real app's data instead, set BUNDLE_ID to
#     com.tverma101.quotabar below;
#
# Usage: script/build_and_run.sh [run|build|install|logs|verify]
# Env:   CODESIGN_IDENTITY  override signing identity (exact name or hash)
#        ALLOW_ADHOC_SIGNING "1" permits signing without a stable identity (grants reset on rebuild)
#        CONFIG             "release" (default) or "debug"
#        BUILD_JOBS         SwiftPM worker count (default: 8 for fast local builds, 2 for release/WMO)
#        QUOTABAR_FAST_LOCAL  "1" (default when RELEASE=0 and path remapping is off) compiles Swift
#                           in parallel incremental mode with -O -gnone and skips fat Rust LTO
#                           (4x-10x+ faster rebuilds, ~3x lower peak memory). Set "0" for WMO release.
#        QUOTABAR_REMAP_BUILD_PATHS  "1" remaps absolute checkout paths and verifies none remain
#                           in staged binaries (always forced on for RELEASE=1).
#        LOCAL_APP_VERSION  preserve an existing installed version for a local non-release build
#        RELEASE            "1" requires a v-prefixed tag at HEAD and builds universal arm64 + x86_64
#                           with the production app identity; install preserves the destination identity
#        ICLOUD_PROVISIONING_PROFILE  optional override for the development provisioning profile;
#                         otherwise the newest matching installed profile is selected automatically
#        QUOTABAR_LOCAL_PROVIDERS  "1" compiles local provider overrides from
#                         Sources/QuotaBar/LocalProviders. See docs/development/local-providers.md.
#        QUOTABAR_LOCAL_PROVIDERS_DIR  folder holding those sources; linked into this checkout when
#                         it has no link yet.
#        ALLOW_DROPPING_INSTALLED_CHANGES  "1" lets `install` replace an app built from source this
#                         checkout does not contain.
#        QUOTABAR_BUILD_PROFILE  owner build profile sourced before the defaults (default
#                         ~/.config/quotabar/build.env). Use `: "${VAR:=value}"` assignments so an
#                         explicit environment variable still wins.
#        ALLOW_PUBLIC_OVER_PRIVATE  "1" permits `install` to replace an installed private owner
#                         build with a public one. Without it that replacement is refused.

MODE="${1:-run}"
# Resolve the checkout before sourcing: a profile may `cd`, and a relative invocation would then
# point ROOT_DIR (and dist/, .build) at the wrong directory.
ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"

# A local owner profile keeps local build flags across rebuilds from
# any checkout, so a plain `install` cannot silently change the installed app's flavor. It is
# sourced before the defaults below, so `: "${VAR:=value}"` assignments there lose to an explicit
# environment variable but win over a built-in default.
if [ "${QUOTABAR_GOOGLE_PRIVATE_ACCESS:-0}" = "1" ]; then
  echo "Private Google access is unavailable in this public repository." >&2
  exit 1
fi
LOCAL_BUILD_PROFILE="${QUOTABAR_BUILD_PROFILE:-$HOME/.config/quotabar/build.env}"
# The install override comes from the command line only, never from the profile.
ALLOW_PUBLIC_OVER_PRIVATE="${ALLOW_PUBLIC_OVER_PRIVATE:-0}"
if [ -e "$LOCAL_BUILD_PROFILE" ] || [ -L "$LOCAL_BUILD_PROFILE" ]; then
  if [ ! -f "$LOCAL_BUILD_PROFILE" ] || [ ! -r "$LOCAL_BUILD_PROFILE" ]; then
    echo "local build profile $LOCAL_BUILD_PROFILE is not a readable file" >&2
    exit 1
  fi
  bash -n "$LOCAL_BUILD_PROFILE" || {
    echo "local build profile has a syntax error: $LOCAL_BUILD_PROFILE" >&2
    exit 1
  }
  echo "==> local build profile: $LOCAL_BUILD_PROFILE"
  # Load the profile in a subshell, so it cannot define functions, change IFS or shell options,
  # install traps, or otherwise touch this script. `set -a` makes its assignments exportable and
  # only plain variable assignments are imported back.
  # shellcheck disable=SC2016
  if ! _QUOTABAR_PROFILE_ENV=$(bash -c '
      set -euo pipefail
      set -a
      source "$1" || exit 1
      set +x
      printf "\n__QUOTABAR_PROFILE_OK__\n"
      export -p
    ' _ "$LOCAL_BUILD_PROFILE"); then
    echo "local build profile failed to load: $LOCAL_BUILD_PROFILE" >&2
    exit 1
  fi
  case "$_QUOTABAR_PROFILE_ENV" in
    *__QUOTABAR_PROFILE_OK__*) ;;
    *)
      echo "local build profile exited before finishing: $LOCAL_BUILD_PROFILE" >&2
      exit 1
      ;;
  esac
  _QUOTABAR_PROFILE_ENV="${_QUOTABAR_PROFILE_ENV#*__QUOTABAR_PROFILE_OK__}"
  while IFS= read -r _quotabar_line; do
    case "$_quotabar_line" in
      "declare -x "*) ;;
      *) continue ;;
    esac
    _quotabar_name="${_quotabar_line#declare -x }"
    _quotabar_name="${_quotabar_name%%=*}"
    case "$_quotabar_name" in
      # Shell state, process identity and this script's own decisions are never imported.
      IFS|PATH|HOME|PWD|OLDPWD|PS1|PS2|PS4|SHELLOPTS|BASHOPTS|BASH_*|EUID|UID|PPID|SHLVL|_ \
        |RANDOM|SECONDS|LINENO|FUNCNAME|GROUPS|DIRSTACK|PIPESTATUS|CDPATH|GLOBIGNORE|ENV \
        |PROMPT_COMMAND|MODE|ALLOW_PUBLIC_OVER_PRIVATE|ALLOW_DROPPING_INSTALLED_CHANGES)
        continue ;;
    esac
    eval "$_quotabar_line"
  done <<<"$_QUOTABAR_PROFILE_ENV"
  unset _QUOTABAR_PROFILE_ENV _quotabar_line _quotabar_name
fi
CONFIG="${CONFIG:-release}"

TARGET_NAME="QuotaBar"                  # SwiftPM target / binary name
APP_DISPLAY="QuotaBar"                  # user-facing app name
# The dev id is deliberate: it keeps local work off the installed app's UserDefaults domain and its
# Keychain entries. But the iCloud container was *pinned* to the dev id, so even setting BUNDLE_ID by
# hand produced a bundle declaring the wrong container. Derive it instead. RELEASE=1 is the shipping
# configuration — and note that switching ids is not cosmetic: macOS keys Keychain grants to the app's
# designated requirement, which embeds the bundle id, and UserDefaults are per-domain, so a different id
# means a fresh settings store and every previously-granted Keychain item needing consent again.
RELEASE="${RELEASE:-0}"
if [ "$RELEASE" = "1" ]; then
  DEFAULT_BUNDLE_ID="com.tverma101.quotabar"
else
  DEFAULT_BUNDLE_ID="com.tverma101.quotabar.dev"
fi
BUNDLE_ID="${BUNDLE_ID:-$DEFAULT_BUNDLE_ID}"
ICLOUD_CONTAINER_ID="${ICLOUD_CONTAINER_ID:-iCloud.$BUNDLE_ID}"
# These values are interpolated into Info.plist and the keychain access group, so keep them to
# identifier-safe characters: a quote or XML/plist metacharacter could corrupt bundle metadata.
if [[ ! "$BUNDLE_ID" =~ ^[A-Za-z0-9][A-Za-z0-9.-]*$ ]]; then
  echo "invalid bundle id: $BUNDLE_ID" >&2
  exit 1
fi
if [[ ! "$ICLOUD_CONTAINER_ID" =~ ^[A-Za-z0-9][A-Za-z0-9.-]*$ ]]; then
  echo "invalid iCloud container id: $ICLOUD_CONTAINER_ID" >&2
  exit 1
fi
if [ -n "${LOCAL_APP_VERSION:-}" ] && [[ ! "$LOCAL_APP_VERSION" =~ ^[0-9]+(\.[0-9]+)*$ ]]; then
  echo "invalid LOCAL_APP_VERSION: $LOCAL_APP_VERSION" >&2
  exit 1
fi
MIN_SYSTEM_VERSION="15.0"
QUOTABAR_GOOGLE_PRIVATE_ACCESS="${QUOTABAR_GOOGLE_PRIVATE_ACCESS:-0}"
QUOTABAR_LOCAL_PROVIDERS="${QUOTABAR_LOCAL_PROVIDERS:-0}"
# Package.swift and the Rust build script read these from the environment, so profile values must
# be exported, not just set in this shell.
export QUOTABAR_GOOGLE_PRIVATE_ACCESS QUOTABAR_LOCAL_PROVIDERS
# Every new checkout needs the owner's provider sources, so link them instead of building without.
LOCAL_PROVIDERS_LINK="$ROOT_DIR/Sources/QuotaBar/LocalProviders"
if [ "$QUOTABAR_LOCAL_PROVIDERS" = "1" ] && [ -n "${QUOTABAR_LOCAL_PROVIDERS_DIR:-}" ] \
  && [ ! -e "$LOCAL_PROVIDERS_LINK" ] && [ ! -L "$LOCAL_PROVIDERS_LINK" ]; then
  if [ ! -f "$QUOTABAR_LOCAL_PROVIDERS_DIR/LocalProviderOverrides.swift" ]; then
    echo "QUOTABAR_LOCAL_PROVIDERS_DIR has no LocalProviderOverrides.swift: $QUOTABAR_LOCAL_PROVIDERS_DIR" >&2
    exit 1
  fi
  ln -s "$(cd "$QUOTABAR_LOCAL_PROVIDERS_DIR" && pwd -P)" "$LOCAL_PROVIDERS_LINK"
  echo "==> linked local providers: $QUOTABAR_LOCAL_PROVIDERS_DIR"
fi
SWIFT_BUILD_FLAGS=()
# Shipping releases always remap absolute paths and run full WMO + fat LTO. Local builds leave path
# remapping off by default so per-worktree paths do not bust sccache or emit broken PCM debug paths;
# pass QUOTABAR_REMAP_BUILD_PATHS=1 to opt back into path-remapped verification locally.
if [ "$RELEASE" = "1" ]; then
  QUOTABAR_REMAP_BUILD_PATHS=1
else
  QUOTABAR_REMAP_BUILD_PATHS="${QUOTABAR_REMAP_BUILD_PATHS:-0}"
fi
export QUOTABAR_REMAP_BUILD_PATHS
if [ "$QUOTABAR_REMAP_BUILD_PATHS" = "1" ]; then
  SWIFT_BUILD_FLAGS+=(
    -Xswiftc -file-prefix-map -Xswiftc "$ROOT_DIR=/quotabar-source"
    -Xcc "-ffile-prefix-map=$ROOT_DIR=/quotabar-source"
  )
fi
FAST_LOCAL=0
if [ "$RELEASE" != "1" ] && [ "$CONFIG" = "release" ] && [ "$QUOTABAR_REMAP_BUILD_PATHS" != "1" ] \
  && [ "${QUOTABAR_FAST_LOCAL:-1}" = "1" ]; then
  FAST_LOCAL=1
  SWIFT_CONFIG="debug"
  SWIFT_BUILD_FLAGS+=(
    -Xswiftc -O
    -Xswiftc -gnone
    -Xcc -g0
  )
else
  SWIFT_CONFIG="$CONFIG"
  if [ "$RELEASE" != "1" ] && [ "$QUOTABAR_REMAP_BUILD_PATHS" != "1" ]; then
    SWIFT_BUILD_FLAGS+=(-Xswiftc -gnone -Xcc -g0)
  fi
fi
if [ "$QUOTABAR_GOOGLE_PRIVATE_ACCESS" = "1" ]; then
  echo "Private Google access is unavailable in this public repository." >&2
  exit 1
fi
if [ "$RELEASE" = "1" ]; then
  RELEASE_TAG="$(git -C "$ROOT_DIR" describe --exact-match --tags HEAD 2>/dev/null || true)"
  if [[ "$RELEASE_TAG" != v* ]]; then
    echo "RELEASE=1 requires an exact v-prefixed Git release tag at HEAD" >&2
    exit 1
  fi
  APP_VERSION="${RELEASE_TAG#v}"
  APP_BUILD="${APP_VERSION%%-*}"
  DISPLAY_VERSION="$APP_VERSION"
else
  APP_VERSION="${LOCAL_APP_VERSION:-0.7.0}"
  APP_BUILD="$APP_VERSION"
  DISPLAY_VERSION="${LOCAL_APP_VERSION:-$APP_VERSION-dev}"
fi

DIST_DIR="$ROOT_DIR/dist"
APP_BUNDLE="$DIST_DIR/$APP_DISPLAY.app"
STAGING_APP_BUNDLE="$DIST_DIR/.$APP_DISPLAY.staging.$$"
DIST_BACKUP_BUNDLE="$DIST_DIR/.$APP_DISPLAY.backup.$$"
PACKAGE_SCRATCH_DIR="$ROOT_DIR/.build/package-staging"
APP_CONTENTS="$STAGING_APP_BUNDLE/Contents"
APP_MACOS="$APP_CONTENTS/MacOS"
APP_HELPERS="$APP_CONTENTS/Helpers"
APP_RESOURCES="$APP_CONTENTS/Resources"
APP_BINARY="$APP_MACOS/$TARGET_NAME"
CLI_BINARY="$APP_HELPERS/quotabar"
INFO_PLIST="$APP_CONTENTS/Info.plist"
RESOURCE_BUNDLE_NAME="${TARGET_NAME}_${TARGET_NAME}.bundle"
ENTITLEMENTS="$ROOT_DIR/script/QuotaBar.dev.entitlements.plist"
SIGN_ENTITLEMENTS="$ROOT_DIR/script/QuotaBar.local.entitlements.plist"
INSTALL_DEST="/Applications/$APP_DISPLAY.app"
SOURCE_COMMIT=""
SOURCE_BASE=""
# shellcheck source=script/installed_source.sh
source "$ROOT_DIR/script/installed_source.sh"
INSTALL_STAGE="${INSTALL_DEST}.staging.$$"
INSTALL_BACKUP="${INSTALL_DEST}.backup.$$"
DIST_NEW_MOVED=0
DIST_BACKUP_MOVED=0
DIST_COMMITTED=0
INSTALL_NEW_MOVED=0
INSTALL_BACKUP_MOVED=0
INSTALL_COMMITTED=0

# Refuses to replace the installed app with a different identity or a less capable build. The
# installed bundle can change during a long build, so re-run this immediately before the swap.
assert_install_replacement_allowed() {
  [ -e "$INSTALL_DEST" ] || return 0
  local installed_id installed_google installed_local
  installed_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$INSTALL_DEST/Contents/Info.plist" 2>/dev/null || true)
  if [ "$installed_id" != "$BUNDLE_ID" ]; then
    echo "refusing to replace $INSTALL_DEST with a different app identity (installed: ${installed_id:-unknown}, requested: $BUNDLE_ID)" >&2
    exit 1
  fi
  [ "$ALLOW_PUBLIC_OVER_PRIVATE" = "1" ] && return 0
  installed_google=$(/usr/libexec/PlistBuddy -c 'Print :QuotaBarGooglePrivateAccess' "$INSTALL_DEST/Contents/Info.plist" 2>/dev/null || true)
  installed_local=$(/usr/libexec/PlistBuddy -c 'Print :QuotaBarLocalProviders' "$INSTALL_DEST/Contents/Info.plist" 2>/dev/null || true)
  # An owner build carries access the public build lacks. A missing marker means the installed
  # app predates it and may itself be an owner build, so fail closed in that case too.
  if [ "$QUOTABAR_GOOGLE_PRIVATE_ACCESS" != "1" ]; then
    case "$installed_google" in
      false) : ;;
      "")
        echo "refusing to replace $INSTALL_DEST: it has no Google-access marker, so it may be an owner build; set ALLOW_PUBLIC_OVER_PRIVATE=1 if it is public" >&2
        exit 1
        ;;
      *)
        echo "refusing to replace an owner build with Google live limits ($INSTALL_DEST, marker: $installed_google) with a public build; use the separate owner checkout or set ALLOW_PUBLIC_OVER_PRIVATE=1 for an intentional replacement" >&2
        exit 1
        ;;
    esac
  fi
  if [ "$QUOTABAR_LOCAL_PROVIDERS" != "1" ]; then
    case "$installed_local" in
      false) : ;;
      "")
        echo "refusing to replace $INSTALL_DEST: it has no local-provider marker, so it may be an owner build; set ALLOW_PUBLIC_OVER_PRIVATE=1 if it is public" >&2
        exit 1
        ;;
      *)
        echo "refusing to replace an owner build with local provider overrides ($INSTALL_DEST, marker: $installed_local) with a public build; rebuild with QUOTABAR_LOCAL_PROVIDERS=1 or set ALLOW_PUBLIC_OVER_PRIVATE=1" >&2
        exit 1
        ;;
    esac
  fi
}

# The installed app may hold work from another checkout that this one does not have.
assert_installed_changes_kept() {
  [ -e "$INSTALL_DEST" ] || return 0
  local installed base
  installed=$(/usr/libexec/PlistBuddy -c 'Print :QuotaBarSourceCommit' "$INSTALL_DEST/Contents/Info.plist" 2>/dev/null || true)
  base=$(/usr/libexec/PlistBuddy -c 'Print :QuotaBarSourceBase' "$INSTALL_DEST/Contents/Info.plist" 2>/dev/null || true)
  if [ -z "$installed" ]; then
    # Apps installed before this check carry no record. Only an owner build is likely to hold extra work.
    if [ "$(/usr/libexec/PlistBuddy -c 'Print :QuotaBarLocalProviders' "$INSTALL_DEST/Contents/Info.plist" 2>/dev/null || true)" = "true" ] \
      && [ "${ALLOW_DROPPING_INSTALLED_CHANGES:-0}" != "1" ]; then
      echo "refusing to replace an owner build that does not record its source: it may hold changes this checkout lacks. Confirm it does not, then set ALLOW_DROPPING_INSTALLED_CHANGES=1 once." >&2
      exit 1
    fi
    return 0
  fi
  if [ -z "$SOURCE_COMMIT" ]; then
    [ "${ALLOW_DROPPING_INSTALLED_CHANGES:-0}" = "1" ] && return 0
    [ -n "$base" ] && return 0
    echo "refusing to replace the installed app: it was built with its own changes, and this folder is not a Git checkout to compare them with. Set ALLOW_DROPPING_INSTALLED_CHANGES=1 to install without them." >&2
    exit 1
  fi
  assert_installed_source_kept "$ROOT_DIR" "$SOURCE_COMMIT" "$installed" "$base" || exit 1
}

assert_staged_marker() {
  local found
  found=$(/usr/libexec/PlistBuddy -c "Print :$1" "$INSTALL_STAGE/Contents/Info.plist" 2>/dev/null || true)
  if [ "$found" != "$2" ]; then
    echo "staged install flavor mismatch for $1: expected $2, found ${found:-none}" >&2
    exit 1
  fi
}

if [ "$MODE" = "install" ]; then
  if [ ! -d /Applications ] || [ ! -w /Applications ]; then
    echo "cannot install: /Applications is not writable by the current user" >&2
    exit 1
  fi
  assert_install_replacement_allowed
  if [ "$RELEASE" = "1" ]; then
    SOURCE_COMMIT="$(git -C "$ROOT_DIR" rev-parse HEAD)"
  elif ! app_source_is_recorded "$ROOT_DIR"; then
    echo "==> not a Git checkout, so this install will not record its source"
  elif ! SOURCE_COMMIT="$(snapshot_app_source "$ROOT_DIR")"; then
    echo "could not record the source being installed" >&2
    exit 1
  fi
  if [ -n "$SOURCE_COMMIT" ]; then SOURCE_BASE="$(unchanged_source_base "$ROOT_DIR" "$SOURCE_COMMIT")"; fi
  assert_installed_changes_kept
fi

bundle_is_running() {
  local bundle_path="$1"
  local expected="$bundle_path/Contents/MacOS/$TARGET_NAME"
  local pids pid actual
  pids="$(pgrep -x "$TARGET_NAME" 2>/dev/null || true)"
  while IFS= read -r pid; do
    [ -n "$pid" ] || continue
    actual="$(ps -p "$pid" -o command= 2>/dev/null || true)"
    if [[ "$actual" == "$expected" || "$actual" == "$expected "* ]]; then
      return 0
    fi
  done <<< "$pids"
  return 1
}

stop_running_bundle() {
  local bundle_path="$1"
  local expected="$bundle_path/Contents/MacOS/$TARGET_NAME"
  local pids pid actual attempt
  pids="$(pgrep -x "$TARGET_NAME" 2>/dev/null || true)"
  while IFS= read -r pid; do
    [ -n "$pid" ] || continue
    actual="$(ps -p "$pid" -o command= 2>/dev/null || true)"
    [[ "$actual" == "$expected" || "$actual" == "$expected "* ]] || continue
    kill "$pid" 2>/dev/null || true
    for ((attempt = 0; attempt < 25; attempt++)); do
      kill -0 "$pid" 2>/dev/null || break
      sleep 0.2
    done
    if kill -0 "$pid" 2>/dev/null; then
      kill -KILL "$pid" 2>/dev/null || true
    fi
  done <<< "$pids"
}

trash_if_present() {
  if [ -e "$1" ] || [ -L "$1" ]; then
    /usr/bin/trash -v "$1"
  fi
}

cleanup_build() {
  local status=$?
  trap - EXIT
  if [ -e "$STAGING_APP_BUNDLE" ]; then
    trash_if_present "$STAGING_APP_BUNDLE"
  fi
  if [ -e "$PACKAGE_SCRATCH_DIR" ]; then
    trash_if_present "$PACKAGE_SCRATCH_DIR"
  fi
  if [ -e "$INSTALL_STAGE" ]; then
    trash_if_present "$INSTALL_STAGE"
  fi
  if [ "$INSTALL_COMMITTED" -eq 0 ]; then
    if [ "$INSTALL_NEW_MOVED" -eq 1 ] && [ -e "$INSTALL_DEST" ]; then
      stop_running_bundle "$INSTALL_DEST"
      trash_if_present "$INSTALL_DEST" || echo "could not remove failed replacement; recovery bundle: $INSTALL_DEST" >&2
    fi
    if [ "$INSTALL_BACKUP_MOVED" -eq 1 ] && [ -e "$INSTALL_BACKUP" ]; then
      mv "$INSTALL_BACKUP" "$INSTALL_DEST" || echo "could not restore prior install; recovery bundle: $INSTALL_BACKUP" >&2
    fi
  fi
  if [ "$DIST_COMMITTED" -eq 0 ]; then
    if [ "$DIST_NEW_MOVED" -eq 1 ] && [ -e "$APP_BUNDLE" ]; then
      stop_running_bundle "$APP_BUNDLE"
      trash_if_present "$APP_BUNDLE" || echo "could not remove failed dist replacement: $APP_BUNDLE" >&2
    fi
    if [ "$DIST_BACKUP_MOVED" -eq 1 ] && [ -e "$DIST_BACKUP_BUNDLE" ]; then
      mv "$DIST_BACKUP_BUNDLE" "$APP_BUNDLE" || echo "could not restore prior dist app; recovery bundle: $DIST_BACKUP_BUNDLE" >&2
    fi
  fi
  exit "$status"
}
trap cleanup_build EXIT

# Resolve signing before building. Quietly falling back to ad hoc signing changes the designated
# requirement on every rebuild and loses the user's Always Allow grants.
CODESIGN_IDENTITY="${CODESIGN_IDENTITY:-}"
if [ -z "$CODESIGN_IDENTITY" ]; then
  CODESIGN_IDENTITY=$(/usr/bin/security find-identity -p codesigning -v 2>/dev/null \
    | /usr/bin/awk -F\" '/Apple Development:/ { print $2; exit }')
fi
if { [ -z "$CODESIGN_IDENTITY" ] || [ "$CODESIGN_IDENTITY" = "-" ]; } && [ "${ALLOW_ADHOC_SIGNING:-0}" != "1" ]; then
  echo "cannot preserve Keychain grants: select a stable CODESIGN_IDENTITY; use ALLOW_ADHOC_SIGNING=1 only for an intentional ad hoc build" >&2
  exit 1
fi

if [ "$FAST_LOCAL" = "1" ]; then
  _default_jobs="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"
  [ "$_default_jobs" -gt 8 ] && _default_jobs=8
  BUILD_JOBS="${BUILD_JOBS:-$_default_jobs}"
  unset _default_jobs
else
  BUILD_JOBS="${BUILD_JOBS:-2}"
fi
if [ "$RELEASE" = "1" ]; then
  echo "==> Rust core (universal arm64 + x86_64)"
  QUOTABAR_RUST_UNIVERSAL=1 bash "$ROOT_DIR/script/build_rust_core.sh"
else
  echo "==> Rust core"
  bash "$ROOT_DIR/script/build_rust_core.sh"
fi
if [ "$RELEASE" = "1" ]; then
  ARM64_SCRATCH="$ROOT_DIR/.build/$CONFIG-arm64"
  X86_64_SCRATCH="$ROOT_DIR/.build/$CONFIG-x86_64"
  CAP_CONFIG="$(tr '[:lower:]' '[:upper:]' <<< "${CONFIG:0:1}")${CONFIG:1}"
  resolve_release_bin_dir() {
    local scratch="$1" triple="$2" candidate
    for candidate in "$scratch/out/Products/$CAP_CONFIG" "$scratch/arm64-apple-macosx/$CONFIG" "$scratch/x86_64-apple-macosx/$CONFIG"; do
      if [ -x "$candidate/$TARGET_NAME" ] && [ -x "$candidate/quotabar-cli" ]; then
        printf '%s\n' "$candidate"
        return 0
      fi
    done
    swift build -c "$CONFIG" -j "$BUILD_JOBS" --disable-index-store \
      --scratch-path "$scratch" --triple "$triple" --show-bin-path
  }
  echo "==> swift build ($CONFIG arm64, $BUILD_JOBS jobs, index store disabled)"
  swift build -c "$CONFIG" -j "$BUILD_JOBS" --disable-index-store \
    --scratch-path "$ARM64_SCRATCH" --triple arm64-apple-macosx15.0 ${SWIFT_BUILD_FLAGS[@]+"${SWIFT_BUILD_FLAGS[@]}"}
  ARM64_BUILD_DIR="$(resolve_release_bin_dir "$ARM64_SCRATCH" arm64-apple-macosx15.0)"
  echo "==> swift build ($CONFIG x86_64, $BUILD_JOBS jobs, index store disabled)"
  swift build -c "$CONFIG" -j "$BUILD_JOBS" --disable-index-store \
    --scratch-path "$X86_64_SCRATCH" --triple x86_64-apple-macosx15.0 ${SWIFT_BUILD_FLAGS[@]+"${SWIFT_BUILD_FLAGS[@]}"}
  X86_64_BUILD_DIR="$(resolve_release_bin_dir "$X86_64_SCRATCH" x86_64-apple-macosx15.0)"
  unset CAP_CONFIG
  RESOURCE_BUILD_DIR="$ARM64_BUILD_DIR"
else
  LOCAL_SCRATCH_FLAGS=()
  LOCAL_SCRATCH_DIR="$ROOT_DIR/.build"
  if [ "$FAST_LOCAL" = "1" ]; then
    # Keep fast-local (-O -gnone) artifacts apart from `.build` so switching between
    # `build_and_run.sh` and `swift test` never invalidates either build cache.
    LOCAL_SCRATCH_DIR="$ROOT_DIR/.build/fast-local"
    LOCAL_SCRATCH_FLAGS=(--scratch-path "$LOCAL_SCRATCH_DIR")
    echo "==> swift build (fast-local -O incremental, $BUILD_JOBS jobs, debug info & index store disabled)"
  else
    echo "==> swift build ($SWIFT_CONFIG, $BUILD_JOBS jobs, index store disabled)"
  fi
  swift build -c "$SWIFT_CONFIG" -j "$BUILD_JOBS" --disable-index-store \
    ${LOCAL_SCRATCH_FLAGS[@]+"${LOCAL_SCRATCH_FLAGS[@]}"} ${SWIFT_BUILD_FLAGS[@]+"${SWIFT_BUILD_FLAGS[@]}"}
  CAP_SWIFT_CONFIG="$(tr '[:lower:]' '[:upper:]' <<< "${SWIFT_CONFIG:0:1}")${SWIFT_CONFIG:1}"
  BUILD_DIR=""
  for _candidate in "$LOCAL_SCRATCH_DIR/out/Products/$CAP_SWIFT_CONFIG" "$LOCAL_SCRATCH_DIR/arm64-apple-macosx/$SWIFT_CONFIG" "$LOCAL_SCRATCH_DIR/x86_64-apple-macosx/$SWIFT_CONFIG"; do
    if [ -x "$_candidate/$TARGET_NAME" ] && [ -x "$_candidate/quotabar-cli" ]; then
      BUILD_DIR="$_candidate"
      break
    fi
  done
  unset _candidate CAP_SWIFT_CONFIG
  if [ -z "$BUILD_DIR" ]; then
    BUILD_DIR="$(swift build -c "$SWIFT_CONFIG" -j "$BUILD_JOBS" --disable-index-store \
      ${LOCAL_SCRATCH_FLAGS[@]+"${LOCAL_SCRATCH_FLAGS[@]}"} ${SWIFT_BUILD_FLAGS[@]+"${SWIFT_BUILD_FLAGS[@]}"} --show-bin-path)"
  fi
  BUILD_BINARY="$BUILD_DIR/$TARGET_NAME"
  BUILD_CLI_BINARY="$BUILD_DIR/quotabar-cli"
  RESOURCE_BUILD_DIR="$BUILD_DIR"
fi

if [ "$RELEASE" = "1" ]; then
  for build_dir in "$ARM64_BUILD_DIR" "$X86_64_BUILD_DIR"; do
    if [ ! -x "$build_dir/$TARGET_NAME" ] || [ ! -x "$build_dir/quotabar-cli" ]; then
      echo "missing release binaries in $build_dir" >&2
      exit 1
    fi
  done
else
  if [ ! -x "$BUILD_BINARY" ]; then
    echo "missing built binary: $BUILD_BINARY" >&2
    exit 1
  fi
  if [ ! -x "$BUILD_CLI_BINARY" ]; then
    echo "missing built CLI: $BUILD_CLI_BINARY" >&2
    exit 1
  fi
fi

echo "==> staging $STAGING_APP_BUNDLE"
trash_if_present "$STAGING_APP_BUNDLE"
mkdir -p "$APP_MACOS" "$APP_HELPERS" "$APP_RESOURCES"
cp "$ROOT_DIR/THIRD_PARTY_NOTICES.txt" "$APP_RESOURCES/"
if [ "$RELEASE" = "1" ]; then
  trash_if_present "$PACKAGE_SCRATCH_DIR"
  mkdir -p "$PACKAGE_SCRATCH_DIR"
  for arch in arm64 x86_64; do
    if [ "$arch" = "arm64" ]; then
      build_dir="$ARM64_BUILD_DIR"
    else
      build_dir="$X86_64_BUILD_DIR"
    fi
    app_slice="$PACKAGE_SCRATCH_DIR/$TARGET_NAME-$arch"
    cli_slice="$PACKAGE_SCRATCH_DIR/quotabar-cli-$arch"
    # Stamp thin binaries before lipo combines them; vtool edits one Mach-O slice at a time.
    vtool -set-build-version macos "$MIN_SYSTEM_VERSION" 26.0 -replace \
      -output "$app_slice" "$build_dir/$TARGET_NAME"
    cp "$build_dir/quotabar-cli" "$cli_slice"
    install_name_tool -add_rpath "@executable_path/../Frameworks" "$cli_slice"
  done
  lipo -create "$PACKAGE_SCRATCH_DIR/$TARGET_NAME-arm64" "$PACKAGE_SCRATCH_DIR/$TARGET_NAME-x86_64" \
    -output "$APP_BINARY"
  lipo -create "$PACKAGE_SCRATCH_DIR/quotabar-cli-arm64" "$PACKAGE_SCRATCH_DIR/quotabar-cli-x86_64" \
    -output "$CLI_BINARY"
  chmod +x "$APP_BINARY" "$CLI_BINARY"
  echo "==> universal app and CLI: $(lipo -archs "$APP_BINARY")"
else
  cp "$BUILD_BINARY" "$APP_BINARY"
  cp "$BUILD_CLI_BINARY" "$CLI_BINARY"
  chmod +x "$APP_BINARY" "$CLI_BINARY"
  # Helpers sit one directory below Contents, so give dyld the same embedded-framework location as the app
  # binary, matching where the app's own dependencies are embedded.
  install_name_tool -add_rpath "@executable_path/../Frameworks" "$CLI_BINARY"

  # SwiftPM stamps LC_BUILD_VERSION's `sdk` field with the deployment target (macOS 15), not the real
  # SDK it compiled against. Restamp to 26.0 while keeping minos at MIN_SYSTEM_VERSION, then re-sign.
  echo "==> stamping linked SDK 26.0 for Liquid Glass controls (minos stays $MIN_SYSTEM_VERSION)"
  vtool -set-build-version macos "$MIN_SYSTEM_VERSION" 26.0 -replace -output "$APP_BINARY.tmp" "$APP_BINARY"
  mv "$APP_BINARY.tmp" "$APP_BINARY"
  chmod +x "$APP_BINARY"
fi

if [ "$RELEASE" = "1" ] || [ "$QUOTABAR_REMAP_BUILD_PATHS" = "1" ]; then
  # Remove the Darwin debug map, whose object paths are inserted by the linker.
  xcrun strip -S "$APP_BINARY" "$CLI_BINARY"
  # Check the actual staged files for any personal paths left by the toolchain.
  build_home="$(cd "$HOME" && pwd -P)"
  if LC_ALL=C /usr/bin/grep -aFq -e "$ROOT_DIR/" -e "$build_home/" -e "${HOME%/}/" -- "$APP_BINARY" "$CLI_BINARY"; then
    echo "error: staged app or CLI still contains an absolute checkout or home path" >&2
    exit 1
  else
    [ "$?" -eq 1 ] || exit 1
  fi
fi
# Stage every SwiftPM resource bundle produced by the build (the app's own
# QuotaBar_QuotaBar.bundle, which carries the provider SVGs + model manifest)
# into Contents/Resources, the standard app layout. Bundle.openUsageResources
# (see Support/ResourceBundle.swift) loads it from there.
shopt -s nullglob
for bundle in "$RESOURCE_BUILD_DIR"/*.bundle; do
  cp -R "$bundle" "$APP_RESOURCES/$(basename "$bundle")"
done
shopt -u nullglob

# Compile the Icon Composer source (assets/AppIcon.icon) into Assets.car so
# Tahoe renders the real Liquid Glass icon. CFBundleIconName below must match
# the .icon file stem ("AppIcon"). The app floor is macOS 15, so a classic .icns
# fallback is relevant there (the release build supplies one); this dev build only
# stages the Assets.car and runs on the maintainer's current OS.
ICON_CACHE_KEY="$(
  {
    printf 'min=%s\n' "$MIN_SYSTEM_VERSION"
    find "$ROOT_DIR/assets/AppIcon.icon" -type f | LC_ALL=C sort | while IFS= read -r _icon_file; do
      shasum -a 256 "$_icon_file"
    done
  } | shasum -a 256 | awk '{print $1}'
)"
ICON_CACHE_DIR="$ROOT_DIR/.build/icon-cache/$ICON_CACHE_KEY"
PREBUILT_ICON_DIR="$ROOT_DIR/assets/AppIcon.prebuilt"
if [ -f "$ICON_CACHE_DIR/Assets.car" ]; then
  echo "==> reusing cached app icon ($ICON_CACHE_KEY)"
  cp "$ICON_CACHE_DIR/Assets.car" "$APP_RESOURCES/Assets.car"
  [ -f "$ICON_CACHE_DIR/AppIcon.icns" ] && cp "$ICON_CACHE_DIR/AppIcon.icns" "$APP_RESOURCES/AppIcon.icns"
elif xcrun actool "$ROOT_DIR/assets/AppIcon.icon" --compile "$APP_RESOURCES" \
  --app-icon AppIcon \
  --enable-on-demand-resources NO \
  --development-region en \
  --target-device mac \
  --platform macosx \
  --minimum-deployment-target "$MIN_SYSTEM_VERSION" \
  --output-partial-info-plist /dev/null \
  --output-format human-readable-text --errors --warnings; then
  mkdir -p "$ICON_CACHE_DIR"
  [ -f "$APP_RESOURCES/Assets.car" ] && cp "$APP_RESOURCES/Assets.car" "$ICON_CACHE_DIR/Assets.car"
  [ -f "$APP_RESOURCES/AppIcon.icns" ] && cp "$APP_RESOURCES/AppIcon.icns" "$ICON_CACHE_DIR/AppIcon.icns"
elif [ -f "$PREBUILT_ICON_DIR/Assets.car" ]; then
  # actool is broken on some toolchains; commit 08863d7 ships a prebuilt icon so release CI bypasses
  # it. Reuse the same prebuilt here, so a failed actool doesn't abort the dev build under set -e and
  # the app still gets its real icon.
  echo "==> actool failed; using prebuilt icon (assets/AppIcon.prebuilt)"
  cp "$PREBUILT_ICON_DIR/Assets.car" "$APP_RESOURCES/Assets.car"
  [ -f "$PREBUILT_ICON_DIR/AppIcon.icns" ] && cp "$PREBUILT_ICON_DIR/AppIcon.icns" "$APP_RESOURCES/AppIcon.icns"
else
  echo "WARNING: actool failed and no prebuilt icon found; continuing without an icon" >&2
fi

cat >"$INFO_PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key>
  <string>$TARGET_NAME</string>
  <key>CFBundleIdentifier</key>
  <string>$BUNDLE_ID</string>
  <key>CFBundleName</key>
  <string>$APP_DISPLAY</string>
  <key>CFBundleDisplayName</key>
  <string>$APP_DISPLAY</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>$DISPLAY_VERSION</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>LSApplicationCategoryType</key>
  <string>public.app-category.developer-tools</string>
  <key>NSHumanReadableCopyright</key>
  <string>MIT licensed. Derived from OpenUsage by Robin Ebers.</string>
  <key>CFBundleVersion</key>
  <string>$APP_BUILD</string>
  <key>QuotaBarGooglePrivateAccess</key>
  $(if [ "$QUOTABAR_GOOGLE_PRIVATE_ACCESS" = "1" ]; then echo '<true/>'; else echo '<false/>'; fi)
  <key>QuotaBarLocalProviders</key>
  $(if [ "$QUOTABAR_LOCAL_PROVIDERS" = "1" ]; then echo '<true/>'; else echo '<false/>'; fi)
  $(if [ -n "$SOURCE_COMMIT" ]; then printf '<key>QuotaBarSourceCommit</key>\n  <string>%s</string>' "$SOURCE_COMMIT"; fi)
  $(if [ -n "$SOURCE_BASE" ]; then printf '<key>QuotaBarSourceBase</key>\n  <string>%s</string>' "$SOURCE_BASE"; fi)
  <key>LSMinimumSystemVersion</key>
  <string>$MIN_SYSTEM_VERSION</string>
  <key>CFBundleIconName</key>
  <string>AppIcon</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSPrincipalClass</key>
  <string>NSApplication</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSUbiquitousContainers</key>
  <dict>
    <key>$ICLOUD_CONTAINER_ID</key>
    <dict>
      <key>NSUbiquitousContainerIsDocumentScopePublic</key>
      <false/>
      <key>NSUbiquitousContainerName</key>
      <string>QuotaBar</string>
      <key>NSUbiquitousContainerSupportedFolderLevels</key>
      <string>None</string>
    </dict>
  </dict>
  <key>LSEnvironment</key>
  <dict>
    <key>MallocLargeCache</key>
    <string>0</string>
  </dict>
</dict>
</plist>
PLIST

if [ -n "${ICLOUD_PROVISIONING_PROFILE:-}" ] && [ ! -f "$ICLOUD_PROVISIONING_PROFILE" ]; then
  echo "iCloud provisioning profile not found: $ICLOUD_PROVISIONING_PROFILE" >&2
  exit 1
fi

if [ -z "${ICLOUD_PROVISIONING_PROFILE:-}" ]; then
  ICLOUD_PROVISIONING_PROFILE=$("$ROOT_DIR/script/find_icloud_provisioning_profile.sh" \
    "$BUNDLE_ID" "$ICLOUD_CONTAINER_ID" || true)
fi

if [ -n "${ICLOUD_PROVISIONING_PROFILE:-}" ]; then
  echo "==> using iCloud provisioning profile: $ICLOUD_PROVISIONING_PROFILE"
  cp "$ICLOUD_PROVISIONING_PROFILE" "$APP_CONTENTS/embedded.provisionprofile"
  SIGN_ENTITLEMENTS="$DIST_DIR/QuotaBar.dev.resolved.entitlements.plist"
  "$ROOT_DIR/script/render_icloud_entitlements.sh" \
    "$ENTITLEMENTS" "$ICLOUD_PROVISIONING_PROFILE" "$SIGN_ENTITLEMENTS" \
    "$ICLOUD_CONTAINER_ID"
else
  echo "WARNING: no matching installed iCloud provisioning profile was found; iCloud Sync will be unavailable in this build." >&2
fi

# Resolve the entitlements actually used for signing.
#
# The keychain access group is only claimed when this build is backed by a provisioning profile.
# An app signed with a bare development certificate and no profile is not authorized for any access
# group, and declaring one anyway makes launchd refuse to spawn the app (RBSRequestErrorDomain
# Code=5 / POSIX 163, "Launchd job spawn failed"). So the group is added only once a profile has been
# resolved above; dev builds fall back to the implicit group derived from the bundle id.
#
# The profile's own application identifier names that group (see render_icloud_entitlements.sh), so a dev
# bundle and a production bundle stay in different groups and cannot read each other's keychain items.
#
# Note the code, not this entitlement, is what stops the refresh-time Keychain dialogs: provider reads
# go through `readGenericPasswordForRefresh`, which is silent unless the user asked for a refresh.
RESOLVED_ENTITLEMENTS="$DIST_DIR/$APP_DISPLAY.signed.entitlements.plist"
/bin/cp "$SIGN_ENTITLEMENTS" "$RESOLVED_ENTITLEMENTS"
if [ -z "$ICLOUD_PROVISIONING_PROFILE" ]; then
  echo "==> no provisioning profile: omitting keychain-access-groups (unclaimed groups block launch)"
fi

if [ -n "$CODESIGN_IDENTITY" ] && [ "$CODESIGN_IDENTITY" != "-" ]; then
  /usr/bin/codesign --force --options runtime --sign "$CODESIGN_IDENTITY" "$CLI_BINARY" >/dev/null
  /usr/bin/codesign --force --options runtime \
    --sign "$CODESIGN_IDENTITY" \
    --entitlements "$RESOLVED_ENTITLEMENTS" \
    "$STAGING_APP_BUNDLE" >/dev/null
  echo "==> signed with: $CODESIGN_IDENTITY"
else
  /usr/bin/codesign --force --sign - "$CLI_BINARY" >/dev/null
  /usr/bin/codesign --force --sign - --entitlements "$RESOLVED_ENTITLEMENTS" "$STAGING_APP_BUNDLE" >/dev/null
  echo "WARNING: no Apple Development identity found; ad-hoc signed." >&2
fi

STAGED_BUNDLE_ID=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$INFO_PLIST")
if [ "$STAGED_BUNDLE_ID" != "$BUNDLE_ID" ]; then
  echo "staged app identity mismatch: expected $BUNDLE_ID, found $STAGED_BUNDLE_ID" >&2
  exit 1
fi
/usr/bin/codesign --verify --deep --strict "$STAGING_APP_BUNDLE" >/dev/null

echo "==> verifying staged bundle identity and signature"
stop_running_bundle "$APP_BUNDLE"
if [ -e "$APP_BUNDLE" ]; then
  mv "$APP_BUNDLE" "$DIST_BACKUP_BUNDLE"
  DIST_BACKUP_MOVED=1
fi
if ! mv "$STAGING_APP_BUNDLE" "$APP_BUNDLE"; then
  echo "could not move staged app into place: $APP_BUNDLE" >&2
  exit 1
fi
DIST_NEW_MOVED=1
/usr/bin/codesign --verify --deep --strict "$APP_BUNDLE" >/dev/null
DIST_COMMITTED=1
if [ "$DIST_BACKUP_MOVED" -eq 1 ]; then
  trash_if_present "$DIST_BACKUP_BUNDLE"
  DIST_BACKUP_MOVED=0
fi

launch_app() {
  # -g keeps the launch in the background so rebuilds never steal focus from the active app.
  /usr/bin/open -g -n "$APP_BUNDLE"
}

case "$MODE" in
  run)
    stop_running_bundle "$APP_BUNDLE"
    launch_app
    echo "==> launched $APP_DISPLAY (dist/$APP_DISPLAY.app)"
    ;;
  build)
    : # build + stage + sign only
    ;;
  install)
    echo "==> install target: $INSTALL_DEST (bundle: $BUNDLE_ID, flavor: $([ "$QUOTABAR_GOOGLE_PRIVATE_ACCESS" = "1" ] && echo private-google || echo public))"
    # Copy into /Applications so the app is somewhere macOS actually looks.
    #
    # Running out of `dist/` is why this app was hard to find. A menu-bar app (LSUIElement) has no Dock
    # icon and no Launchpad entry by design, which is correct — but it means /Applications is the only
    # place Spotlight and Finder treat it as an installed application. From a build directory it is
    # effectively invisible: no Spotlight hit, no way to relaunch after the checkout is gone.
    trash_if_present "$INSTALL_STAGE"
    mkdir -p "$INSTALL_STAGE"
    rsync -a --delete "$APP_BUNDLE/" "$INSTALL_STAGE/"
    /usr/bin/codesign --verify --deep --strict "$INSTALL_STAGE" >/dev/null
    INSTALL_STAGE_ID=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$INSTALL_STAGE/Contents/Info.plist")
    if [ "$INSTALL_STAGE_ID" != "$BUNDLE_ID" ]; then
      echo "staged install identity mismatch: expected $BUNDLE_ID, found $INSTALL_STAGE_ID" >&2
      exit 1
    fi
    # The guard above reasons about the requested flavor; verify the staged app actually says it.
    assert_staged_marker QuotaBarGooglePrivateAccess \
      "$([ "$QUOTABAR_GOOGLE_PRIVATE_ACCESS" = "1" ] && echo true || echo false)"
    assert_staged_marker QuotaBarLocalProviders \
      "$([ "$QUOTABAR_LOCAL_PROVIDERS" = "1" ] && echo true || echo false)"
    echo "==> staged and signature verified: $INSTALL_STAGE"

    # Build and verify the replacement before stopping either copy. Stop only the exact bundle paths,
    # because dev and release builds share the QuotaBar process name but use different identities.
    # Re-check the installed bundle: it may have changed while this build ran.
    assert_install_replacement_allowed
    assert_installed_changes_kept
    stop_running_bundle "$APP_BUNDLE"
    stop_running_bundle "$INSTALL_DEST"

    if [ -e "$INSTALL_DEST" ]; then
      mv "$INSTALL_DEST" "$INSTALL_BACKUP"
      INSTALL_BACKUP_MOVED=1
    fi
    if ! mv "$INSTALL_STAGE" "$INSTALL_DEST"; then
      echo "could not move staged app into place: $INSTALL_DEST" >&2
      exit 1
    fi
    INSTALL_NEW_MOVED=1
    /usr/bin/codesign --verify --deep --strict "$INSTALL_DEST" >/dev/null
    INSTALL_FINAL_ID=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$INSTALL_DEST/Contents/Info.plist")
    if [ "$INSTALL_FINAL_ID" != "$BUNDLE_ID" ]; then
      echo "installed app identity verification failed: $INSTALL_DEST" >&2
      exit 1
    fi
    echo "==> installed and signature verified: $INSTALL_DEST"
    if [ -n "$SOURCE_COMMIT" ]; then
      record_installed_source "$ROOT_DIR" "$SOURCE_COMMIT" \
        || echo "could not save a reference to the installed source" >&2
    fi
    /usr/bin/mdimport -r "$INSTALL_DEST" >/dev/null 2>&1 || true
    /usr/bin/open -g -a "$INSTALL_DEST"
    for ((attempt = 0; attempt < 25; attempt++)); do
      bundle_is_running "$INSTALL_DEST" && break
      sleep 0.2
    done
    if ! bundle_is_running "$INSTALL_DEST"; then
      echo "installed app did not start; the prior bundle will be restored from $INSTALL_BACKUP" >&2
      exit 1
    fi
    INSTALL_COMMITTED=1
    if [ -e "$INSTALL_BACKUP" ]; then
      trash_if_present "$INSTALL_BACKUP"
      INSTALL_BACKUP_MOVED=0
    fi
    echo "==> launched from $INSTALL_DEST"
    ;;
  logs)
    stop_running_bundle "$APP_BUNDLE"
    launch_app
    /usr/bin/log stream --info --style compact --predicate "process == \"$TARGET_NAME\""
    ;;
  verify)
    stop_running_bundle "$APP_BUNDLE"
    launch_app
    for ((attempt = 0; attempt < 25; attempt++)); do
      bundle_is_running "$APP_BUNDLE" && break
      sleep 0.2
    done
    bundle_is_running "$APP_BUNDLE" && echo "==> running"
    ;;
  *)
    echo "usage: $0 [run|build|install|logs|verify]" >&2
    exit 2
    ;;
esac
