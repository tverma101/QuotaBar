#!/usr/bin/env bash
set -euo pipefail

scripts="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
version="${1:?Expected an approved beta version}"
repository="${2:?Expected owner/repo}"
source_commit="${3:?Expected the source commit ID}"
artifact_dir="${4:?Expected the downloaded CI artifact directory}"
feed_dir="${5:?Expected the update-feed checkout}"
feed="$feed_dir/windows/latest.json"

node "$scripts/update-feed.mjs" --check-update-version "$version" --current "$feed"
if git -C "$feed_dir" ls-remote --exit-code --refs origin "refs/tags/v$version"; then
    echo "::error::Version $version already has a tag. Publish it through the release workflow."
    exit 1
else
    status=$?
    if [[ "$status" != 2 ]]; then
        exit "$status"
    fi
fi

installers=()
signatures=()
while IFS= read -r -d '' asset; do
    case "$asset" in
        *-setup.exe) installers+=("$asset") ;;
        *-setup.exe.sig) signatures+=("$asset") ;;
    esac
done < <(find "$artifact_dir" -type f \( -name '*-setup.exe' -o -name '*-setup.exe.sig' \) -print0)
if [[ ${#installers[@]} != 1 || ${#signatures[@]} != 1 ]]; then
    echo '::error::Expected exactly one installer and one updater signature.'
    exit 1
fi
installer="${installers[0]}"
if [[ "${installer##*/}" != "QuotaBar_${version}_x64-setup.exe" || "${signatures[0]}" != "$installer.sig" ]]; then
    echo '::error::The tested installer and signature must match the requested version.'
    exit 1
fi
if [[ "$(wc -c < "$installer")" -gt $((100 * 1024 * 1024)) ]]; then
    echo '::error::This installer exceeds the GitHub per-file limit. Use the release workflow.'
    exit 1
fi
node "$scripts/verify-update-signature.mjs" "$installer" "$installer.sig" "$scripts/../src-tauri/tauri.conf.json"

install_path="windows/quick-update/QuotaBar-x64-setup.exe"
mkdir -p "$feed_dir/${install_path%/*}"
cp "$installer" "$feed_dir/$install_path"
cp "$installer.sig" "$feed_dir/$install_path.sig"
git -C "$feed_dir" add -- "$install_path" "$install_path.sig"
author=(-c 'user.name=github-actions[bot]' -c 'user.email=41898282+github-actions[bot]@users.noreply.github.com')
git -C "$feed_dir" "${author[@]}" commit -m "Store Windows installer for $version" -m "Built from $source_commit"
artifact_commit="$(git -C "$feed_dir" rev-parse HEAD)"

node "$scripts/update-feed.mjs" --tag "v$version" --repo "$repository" --signature-file "$installer.sig" \
    --artifact-commit "$artifact_commit" --source-commit "$source_commit" --current "$feed" --out "$feed"
git -C "$feed_dir" add -- windows/latest.json
git -C "$feed_dir" "${author[@]}" commit -m "Offer $version to Windows updates"

# One fast-forward push publishes both commits. Stale writers cannot overwrite a newer feed.
git -C "$feed_dir" push origin HEAD:refs/heads/update-feed
