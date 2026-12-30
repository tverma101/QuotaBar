#!/usr/bin/env bash
# Installs Ubuntu packages on a CI runner. A slow mirror once held this step for 12 minutes, so each
# attempt has a deadline and a retry usually reaches a faster mirror.
set -euo pipefail

if [[ $# -eq 0 ]]; then
    printf 'Usage: %s PACKAGE...\n' "${0##*/}" >&2
    exit 2
fi

attempt() {
    # Skip the translation and app-catalog indexes, which package installs never read.
    sudo timeout -k 10 60 apt-get update \
        -o Acquire::Languages=none \
        -o Acquire::IndexTargets::deb::DEP-11::DefaultEnabled=false \
        -o Acquire::IndexTargets::deb::CNF::DefaultEnabled=false &&
        # Only the download has a deadline: stopping dpkg midway would leave packages half installed.
        sudo timeout -k 10 120 apt-get install -y --no-install-recommends --download-only "$@" &&
        sudo apt-get install -y --no-install-recommends "$@"
}

for try in 1 2 3; do
    if attempt "$@"; then
        exit 0
    fi
    printf 'Package install attempt %s failed.\n' "$try" >&2
    sleep "${CI_APT_RETRY_DELAY:-5}"
done
printf '::error::Could not install the Linux build packages after 3 attempts.\n'
exit 1
