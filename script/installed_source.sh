#!/usr/bin/env bash
# Sourced by build_and_run.sh. Keeps an install from silently dropping app changes that only exist in
# the installed copy, such as unmerged work built from another checkout.
#
# Each install records the exact app source it was built from, uncommitted changes included, as a local
# Git commit: its ID goes in the app's Info.plist and `refs/quotabar/installed` keeps it recoverable.
# The commit never joins a branch and a normal push does not send it.

INSTALLED_SOURCE_REF="refs/quotabar/installed"

_installed_source_paths() {
  local path
  for path in Sources Rust Package.swift Package.resolved script; do
    if [ -n "$(git -C "$1" ls-files --cached --others --exclude-standard -- "$path" | head -n 1)" ]; then
      printf '%s\n' "$path"
    fi
  done
}

# Whether this is a Git checkout. A downloaded ZIP is not, so its source cannot be recorded.
app_source_is_recorded() {
  [ "$(git -C "$1" rev-parse --show-toplevel 2>/dev/null)" = "$(cd "$1" && pwd -P)" ] \
    && git -C "$1" rev-parse --verify --quiet HEAD >/dev/null
}

# Prints HEAD when the snapshot changed nothing, so a fresh clone can still recognize the install.
unchanged_source_base() {
  if [ "$(git -C "$1" rev-parse "$2^{tree}")" = "$(git -C "$1" rev-parse 'HEAD^{tree}')" ]; then
    git -C "$1" rev-parse HEAD
  fi
}

# Prints a commit holding the app source as it is now. Leaves the checkout and its index alone.
snapshot_app_source() {
  local root="$1" index tree branch path paths=()
  while IFS= read -r path; do paths+=("$path"); done < <(_installed_source_paths "$root")
  index="$(mktemp -d "${TMPDIR:-/tmp}/quotabar-source.XXXXXX")" || return 1
  branch="$(git -C "$root" symbolic-ref --quiet --short HEAD || echo detached)"
  if ! GIT_INDEX_FILE="$index/index" git -C "$root" read-tree HEAD \
    || ! GIT_INDEX_FILE="$index/index" git -C "$root" add -A -- "${paths[@]}" \
    || ! tree="$(GIT_INDEX_FILE="$index/index" git -C "$root" write-tree)"; then
    rm -rf "$index"
    return 1
  fi
  rm -rf "$index"
  git -C "$root" -c user.name=QuotaBar -c user.email=quotabar@localhost commit-tree "$tree" -p HEAD \
    -m "Installed QuotaBar source" -m "checkout: $(cd "$root" && pwd -P)
branch: $branch"
}

# Succeeds when the source about to be installed keeps every change in the installed app.
# Otherwise explains what would be lost and fails.
assert_installed_source_kept() {
  local root="$1" next="$2" installed="$3" base="${4:-}" path merged lost paths=()
  [ "${ALLOW_DROPPING_INSTALLED_CHANGES:-0}" = "1" ] && return 0
  if [ -n "$base" ] && ! git -C "$root" cat-file -e "$installed^{commit}" 2>/dev/null; then
    installed="$base"
  fi
  if ! git -C "$root" cat-file -e "$installed^{commit}" 2>/dev/null; then
    echo "refusing to replace the installed app: it was built from source this repository does not have ($installed)." >&2
    _installed_source_override_hint
    return 1
  fi
  git -C "$root" merge-base --is-ancestor "$installed" "$next" && return 0
  # Reinstalling while working on one branch is the normal loop, and may undo an earlier edit on purpose.
  if [ "$(git -C "$root" log -1 --format=%b "$installed")" = "$(git -C "$root" log -1 --format=%b "$next")" ]; then
    return 0
  fi
  # Nothing is lost when merging the installed source in would change nothing. This also recognizes
  # work that has since been committed, squashed, or rebased.
  while IFS= read -r path; do paths+=("$path"); done < <(_installed_source_paths "$root")
  merged="$(git -C "$root" merge-tree --write-tree "$next" "$installed" 2>/dev/null | head -n 1)" || true
  if [ -z "$merged" ] || ! git -C "$root" cat-file -e "$merged^{tree}" 2>/dev/null; then
    echo "refusing to replace the installed app: its source could not be compared with this checkout." >&2
    _installed_source_override_hint
    return 1
  fi
  lost="$(git -C "$root" diff --name-only "$next" "$merged" -- "${paths[@]}")"
  [ -z "$lost" ] && return 0
  echo "refusing to replace the installed app: it has changes this checkout does not." >&2
  git -C "$root" log -1 --format=%b "$installed" | sed -n 's/^/  /p' | sed '/^ *$/d' >&2
  printf '%s\n' "$lost" | head -n 12 | sed 's/^/    /' >&2
  [ "$(printf '%s\n' "$lost" | wc -l)" -le 12 ] || echo "    …" >&2
  echo "Merge that work first. It is also saved as commit $installed." >&2
  _installed_source_override_hint
  return 1
}

_installed_source_override_hint() {
  echo "Set ALLOW_DROPPING_INSTALLED_CHANGES=1 to install without it." >&2
}

record_installed_source() {
  git -C "$1" update-ref "$INSTALLED_SOURCE_REF" "$2"
}
