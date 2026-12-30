#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"

ncpu="$(sysctl -n hw.ncpu 2>/dev/null || echo 2)"
mem_bytes="$(sysctl -n hw.memsize 2>/dev/null || echo 0)"
default_jobs=2
if [[ "$ncpu" -ge 4 && "$mem_bytes" -ge 16106127360 ]]; then
    default_jobs=4
fi
jobs="${QUOTABAR_TEST_JOBS:-$default_jobs}"
if [[ ! "$jobs" =~ ^[1-9][0-9]*$ ]]; then
    printf 'QUOTABAR_TEST_JOBS must be a positive integer.\n' >&2
    exit 2
fi

swift_flags=()
if [[ ${QUOTABAR_CI_SWIFT_LINE_TABLES:-1} == 1 ]]; then
    swift_flags+=(-Xswiftc -gline-tables-only -Xcc -g0)
fi

# One SwiftPM invocation avoids eight repeated build/index-store startups, and shares flags with test_suites.sh.
# The full suite is covered by test_suites.sh; this is a fast, focused subset.
printf '==> QuotaBar deterministic efficiency and account-isolation contracts\n'
swift test -j "$jobs" --disable-index-store ${swift_flags[@]+"${swift_flags[@]}"} --filter \
  'JSONLFileReaderEfficiencyTests|AppendOnlyFileTailCacheTests|IncrementalJSONLScannerTests|ResourceEfficiencyContractTests|ResourceSoakContractTests|CrossProviderAccountIsolationContractTests|CodexIncrementalEfficiencyTests|CodexLogUsageScannerTests|LogUsageAggregateCacheTests'
printf '==> Efficiency-focused suites passed\n'
