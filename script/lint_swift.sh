#!/usr/bin/env bash
# Runs the swift-format lint rules enabled in .swift-format as a ratchet.
# Formatting rules stay advisory until the tree is formatted in one pass.
set -euo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"

if ! command -v swift >/dev/null 2>&1 || ! swift format --version >/dev/null 2>&1; then
    printf 'swift format is required (install Xcode 16 or newer).\n' >&2
    exit 2
fi

output="$(mktemp)"
trap 'rm -f "$output"' EXIT

status=0
swift format lint --configuration "$repo_root/.swift-format" --recursive --parallel \
    Sources Tests Package.swift >"$output" 2>&1 || status=$?

python3 - "$repo_root/.swift-format" "$output" "$status" <<'PY'
import json
import re
import sys

config_path, output_path, swift_status = sys.argv[1], sys.argv[2], int(sys.argv[3])
with open(config_path, encoding="utf-8") as handle:
    config = json.load(handle)
enabled = {name for name, value in config.get("rules", {}).items() if value is True}
findings = []
errors = []
pattern = re.compile(r":\s+(?:warning|error):\s+\[([^\]]+)\]")
with open(output_path, encoding="utf-8", errors="replace") as handle:
    for raw in handle:
        line = raw.rstrip("\n")
        if not line:
            continue
        match = pattern.search(line)
        if match:
            if match.group(1) in enabled:
                findings.append(line)
            continue
        if (
            "Configuration contains an unrecognized rule" in line
            or line.startswith("error:")
            or ": error:" in line
        ):
            errors.append(line)

if errors:
    print("\n".join(errors), file=sys.stderr)
if findings:
    print("\n".join(findings), file=sys.stderr)
    print(
        f"Swift lint: {len(findings)} violation(s) in {len(enabled)} enabled rules.",
        file=sys.stderr,
    )
    sys.exit(1)
if errors or (swift_status not in (0, 1)):
    print(f"swift format lint exited with status {swift_status}.", file=sys.stderr)
    sys.exit(1)
print(f"Swift lint passed ({len(enabled)} rules; formatting rules are not enforced).")
PY
