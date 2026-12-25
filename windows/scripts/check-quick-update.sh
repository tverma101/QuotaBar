#!/usr/bin/env bash
set -euo pipefail

scripts="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
version="${1:?Expected an approved beta version}"
feed="${2:?Expected a current update feed file}"
repo_dir="${3:-.}"

node "$scripts/update-feed.mjs" --check-update-version "$version" --current "$feed"
if git -C "$repo_dir" ls-remote --exit-code --refs origin "refs/tags/v$version" >/dev/null; then
    echo "::error::Version $version already has a tag. Publish it through the release workflow." >&2
    exit 1
else
    status=$?
    # git uses 2 specifically for no matching ref. Never mistake lookup failure for no tag.
    if [[ "$status" != 2 ]]; then
        echo '::error::Could not check the remote for an existing release tag.' >&2
        exit "$status"
    fi
fi
