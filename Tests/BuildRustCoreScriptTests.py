"""Keep the local Rust archive and unit tests on the same Cargo build settings."""

import os
import subprocess
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
FAKE_CARGO = """#!/usr/bin/env bash
set -eu
printf '%s|%s|%s\\n' "${CARGO_PROFILE_RELEASE_LTO-unset}" \\
    "${CARGO_PROFILE_RELEASE_CODEGEN_UNITS-unset}" "$*" >> "$CARGO_LOG"
if [[ "$1" == build ]]; then
    shift
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --target-dir) target_dir="$2"; shift ;;
            --target) target="$2"; shift ;;
        esac
        shift
    done
    mkdir -p "$target_dir/$target/release"
    printf 'test archive' > "$target_dir/$target/release/libquotabar_core.a"
elif [[ "$1" == test ]]; then
    exit "${TEST_STATUS:-0}"
fi
"""


class BuildRustCoreScriptTests(unittest.TestCase):
    def run_build(self, *args, **overrides):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "script").mkdir()
            tools = root / "bin"
            tools.mkdir()
            script = root / "script" / "build_rust_core.sh"
            script.write_bytes((ROOT / "script" / script.name).read_bytes())
            for name, body in {
                "cargo": FAKE_CARGO,
                "rustc": "#!/usr/bin/env bash\necho 'host: aarch64-apple-darwin'\n",
                "rustup": "#!/usr/bin/env bash\necho aarch64-apple-darwin\n",
            }.items():
                tool = tools / name
                tool.write_text(body, encoding="utf-8")
                tool.chmod(0o755)
            log = root / "cargo.log"
            result = subprocess.run(
                ["bash", str(script), *args],
                env={"PATH": f"{tools}:{os.environ['PATH']}", "CARGO_LOG": str(log), **overrides},
                capture_output=True,
                text=True,
                timeout=20,
            )
            calls = log.read_text(encoding="utf-8").splitlines() if log.exists() else []
            return result, calls

    def test_build_and_test_share_the_fast_local_configuration(self):
        result, calls = self.run_build("--test")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(calls), 2)
        self.assertTrue(calls[0].startswith("off|16|build --release --locked"), calls)
        self.assertEqual(calls[1], calls[0].replace("|build ", "|test ", 1))

    def test_shipping_build_preserves_the_workspace_profile(self):
        result, calls = self.run_build(RELEASE="1")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(calls), 1)
        self.assertTrue(calls[0].startswith("unset|unset|build --release --locked"), calls)

    def test_test_failure_propagates_and_explicit_profile_settings_win(self):
        result, calls = self.run_build(
            "--test", CARGO_PROFILE_RELEASE_LTO="thin", CARGO_PROFILE_RELEASE_CODEGEN_UNITS="8", TEST_STATUS="7"
        )
        self.assertEqual(result.returncode, 7, result.stderr)
        self.assertEqual(len(calls), 2)
        self.assertTrue(calls[0].startswith("thin|8|build "), calls)
        self.assertEqual(calls[1], calls[0].replace("|build ", "|test ", 1))

    def test_rejects_running_host_tests_for_a_cross_target(self):
        result, calls = self.run_build("--test", QUOTABAR_RUST_TARGET="x86_64-apple-darwin")
        self.assertEqual(result.returncode, 2, result.stderr)
        self.assertIn("requires a single host Rust target", result.stderr)
        self.assertEqual(calls, [])
