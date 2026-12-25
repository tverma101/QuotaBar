#!/usr/bin/env bash
set -euo pipefail

TEMPLATE="${1:?entitlements template path required}"
PROFILE="${2:?provisioning profile path required}"
OUTPUT="${3:?resolved entitlements output path required}"
CONTAINER_ID="${4:?iCloud container identifier required}"
BUNDLE_ID="${5:?bundle identifier required}"
RELEASE="${6:?release mode required}"
[[ "$RELEASE" = "0" || "$RELEASE" = "1" ]] || exit 1
[[ "$BUNDLE_ID" =~ ^[A-Za-z0-9][A-Za-z0-9.-]*$ ]] || exit 1
[[ "$CONTAINER_ID" =~ ^[A-Za-z0-9][A-Za-z0-9.-]*$ ]] || exit 1

PROFILE_PLIST="$(mktemp)"
trap 'rm -f "$PROFILE_PLIST"' EXIT
/usr/bin/security cms -D -i "$PROFILE" > "$PROFILE_PLIST"

# Inspect the typed XML output rather than trusting PlistBuddy's text formatting:
# text Print cannot distinguish a Boolean from the string "true", and shell
# command substitution drops trailing newlines. Compare the actual XML value.
profile_xml() {
  /usr/libexec/PlistBuddy -x -c "Print $1" "$PROFILE_PLIST"
}

profile_element_type() {
  profile_xml "$1" | /usr/bin/xmllint --nonet --xpath 'name(/plist/*[1])' -
}

# Only fixed entitlement literals and identifier-safe values are legal XPath
# literals here. Reject quote, whitespace, or other XPath syntax before use.
safe_literal() {
  [[ "$1" =~ ^[A-Za-z0-9.*-]+$ ]]
}

profile_string_equals() {
  local field="$1" expected="$2"
  safe_literal "$expected" || return 1
  profile_xml "$field" | /usr/bin/xmllint --nonet --xpath \
    "boolean(/plist/string[.='$expected'])" - | /usr/bin/grep -qx true
}

profile_string() {
  local field="$1" value
  value=$(/usr/libexec/PlistBuddy -c "Print $field" "$PROFILE_PLIST") || return 1
  profile_string_equals "$field" "$value" || return 1
  printf '%s\n' "$value"
}

profile_array_contains() {
  local field="$1" expected="$2"
  safe_literal "$expected" || return 1
  profile_xml "$field" | /usr/bin/xmllint --nonet --xpath \
    "boolean(/plist/array[not(*[not(self::string)])]/string[.='$expected'])" - | \
    /usr/bin/grep -qx true
}

TEAM_ID="$(profile_string :TeamIdentifier:0)"
[[ "$TEAM_ID" =~ ^[A-Z0-9]+$ ]] || exit 1
profile_array_contains :TeamIdentifier "$TEAM_ID" \
  || { echo "provisioning profile team identifier is malformed" >&2; exit 1; }
if [ -n "${DEVELOPMENT_TEAM:-}" ] && [ "$TEAM_ID" != "$DEVELOPMENT_TEAM" ]; then
  echo "provisioning profile does not match the requested development team" >&2
  exit 1
fi

APP_ID="$(profile_string :Entitlements:com.apple.application-identifier)"
case "$APP_ID" in
  *."$BUNDLE_ID") app_prefix="${APP_ID%."$BUNDLE_ID"}" ;;
  *) echo "provisioning profile identity does not match this bundle" >&2; exit 1 ;;
esac
[[ "$app_prefix" =~ ^[A-Z0-9]+$ ]] || exit 1
profile_string_equals :Entitlements:com.apple.developer.team-identifier "$TEAM_ID" \
  || { echo "provisioning profile team entitlements disagree" >&2; exit 1; }

# An older application identifier prefix can differ from the modern team ID.
# The only group emitted is the exact application ID, never a wildcard group.
if ! profile_array_contains :Entitlements:keychain-access-groups "$APP_ID" && \
   ! profile_array_contains :Entitlements:keychain-access-groups "$app_prefix.*"; then
  echo "provisioning profile does not authorize the application keychain group" >&2
  exit 1
fi

[ "$(profile_element_type :ExpirationDate)" = date ] \
  || { echo "provisioning profile expiration is malformed" >&2; exit 1; }
expiration=$(/usr/bin/plutil -extract ExpirationDate raw -o - "$PROFILE_PLIST")
expiration_epoch=$(/bin/date -j -u -f "%Y-%m-%dT%H:%M:%SZ" "$expiration" +%s)
[ "$expiration_epoch" -gt "$(/bin/date -u +%s)" ] \
  || { echo "provisioning profile expired" >&2; exit 1; }

has_devices=false
if /usr/libexec/PlistBuddy -c 'Print :ProvisionedDevices' "$PROFILE_PLIST" >/dev/null 2>&1; then
  [ "$(profile_element_type :ProvisionedDevices)" = array ] \
    || { echo "provisioning profile device list is malformed" >&2; exit 1; }
  has_devices=true
fi
debug_path=:Entitlements:com.apple.security.get-task-allow
debug_type=absent
if /usr/libexec/PlistBuddy -c "Print $debug_path" "$PROFILE_PLIST" >/dev/null 2>&1; then
  debug_type=$(profile_element_type "$debug_path")
  case "$debug_type" in
    true|false) ;;
    *) echo "provisioning profile debug entitlement is not Boolean" >&2; exit 1 ;;
  esac
fi
if [ "$RELEASE" = "1" ]; then
  if [ "$has_devices" = true ] || [ "$debug_type" = true ]; then
    echo "development provisioning profile cannot authorize a release build" >&2
    exit 1
  fi
  required_environment=Production
else
  if [ "$debug_type" != true ]; then
    echo "provisioning profile does not authorize development debugging" >&2
    exit 1
  fi
  required_environment=Development
fi

profile_array_contains :Entitlements:com.apple.developer.icloud-services CloudDocuments \
  || { echo "provisioning profile does not authorize CloudDocuments" >&2; exit 1; }
environment_path=:Entitlements:com.apple.developer.icloud-container-environment
if ! profile_string_equals "$environment_path" "$required_environment" && \
   ! profile_array_contains "$environment_path" "$required_environment"; then
  echo "provisioning profile does not authorize the requested iCloud environment" >&2
  exit 1
fi
profile_array_contains :Entitlements:com.apple.developer.icloud-container-identifiers "$CONTAINER_ID" \
  || { echo "provisioning profile does not authorize this iCloud container" >&2; exit 1; }
if profile_array_contains :Entitlements:com.apple.developer.ubiquity-container-identifiers "$CONTAINER_ID"; then
  UBIQUITY_ID="$CONTAINER_ID"
elif profile_array_contains :Entitlements:com.apple.developer.ubiquity-container-identifiers "$TEAM_ID.$CONTAINER_ID"; then
  UBIQUITY_ID="$TEAM_ID.$CONTAINER_ID"
else
  echo "provisioning profile does not authorize a ubiquity container" >&2
  exit 1
fi
if [ "$required_environment" = Development ]; then
  profile_array_contains :Entitlements:com.apple.developer.icloud-container-development-container-identifiers "$CONTAINER_ID" \
    || { echo "provisioning profile does not authorize this development container" >&2; exit 1; }
fi

/bin/cp "$TEMPLATE" "$OUTPUT"
/usr/libexec/PlistBuddy \
  -c "Set :com.apple.developer.icloud-container-identifiers:0 $CONTAINER_ID" \
  -c "Set :com.apple.developer.ubiquity-container-identifiers:0 $UBIQUITY_ID" "$OUTPUT"

# Xcode normally injects these identity entitlements while signing. The
# SwiftPM bundle is signed directly, so derive them from the selected profile.
/usr/libexec/PlistBuddy \
  -c "Add :com.apple.application-identifier string $APP_ID" \
  -c "Add :com.apple.developer.team-identifier string $TEAM_ID" \
  -c "Add :keychain-access-groups array" \
  -c "Add :keychain-access-groups:0 string $APP_ID" \
  -c "Add :com.apple.developer.icloud-container-environment string $required_environment" \
  "$OUTPUT"

if [ "$required_environment" = Development ]; then
  /usr/libexec/PlistBuddy \
    -c 'Add :com.apple.developer.icloud-container-development-container-identifiers array' \
    -c "Add :com.apple.developer.icloud-container-development-container-identifiers:0 string $CONTAINER_ID" \
    "$OUTPUT"
fi
/usr/bin/plutil -lint "$OUTPUT" >/dev/null
