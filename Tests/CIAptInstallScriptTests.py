"""Regression tests for the Linux CI package installer's retries (Python stdlib only)."""

import os
import subprocess
import tempfile
import unittest
from pathlib import Path


SCRIPT = Path(__file__).resolve().parents[1] / "script" / "ci_apt_install.sh"
FAKE_SUDO = """#!/usr/bin/env bash
printf '%s\\n' "$*" >> "$FAKE_LOG"
# Fail the selected stage until it has run FAKE_FAILURES times.
case "$FAKE_FAILURE_STAGE:$*" in
    update:*"apt-get update"*) pattern='apt-get update' ;;
    download:*"--download-only"*) pattern='--download-only' ;;
    install:"apt-get install "*) pattern='^apt-get install ' ;;
    *) exit 0 ;;
esac
[[ "$(grep -c -- "$pattern" "$FAKE_LOG")" -gt "$FAKE_FAILURES" ]]
"""


class CIAptInstallScriptTests(unittest.TestCase):
    def install(self, failures, stage="update"):
        with tempfile.TemporaryDirectory() as directory:
            sudo = Path(directory) / "sudo"
            sudo.write_text(FAKE_SUDO, encoding="utf-8")
            sudo.chmod(0o755)
            log = Path(directory) / "log"
            result = subprocess.run(
                ["bash", str(SCRIPT), "cmake", "xvfb"],
                env={"PATH": f"{directory}:{os.environ['PATH']}", "FAKE_LOG": str(log),
                     "FAKE_FAILURES": str(failures), "FAKE_FAILURE_STAGE": stage,
                     "CI_APT_RETRY_DELAY": "0"},
                capture_output=True, text=True, timeout=30, check=False,
            )
            return result, log.read_text(encoding="utf-8").splitlines()

    def test_retries_a_stuck_mirror_then_installs(self):
        result, calls = self.install(failures=2)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(calls[-1], "apt-get install -y --no-install-recommends cmake xvfb")

    def test_fails_after_three_attempts(self):
        result, calls = self.install(failures=9)
        self.assertEqual(result.returncode, 1)
        self.assertEqual(len(calls), 3)

    def test_download_failure_never_starts_package_install(self):
        result, calls = self.install(failures=9, stage="download")
        self.assertEqual(result.returncode, 1)
        self.assertEqual(sum("apt-get update" in call for call in calls), 3)
        self.assertEqual(sum("--download-only" in call for call in calls), 3)
        self.assertFalse(any(call.startswith("apt-get install ") for call in calls))

    def test_install_failure_is_retried_and_reported(self):
        result, calls = self.install(failures=9, stage="install")
        self.assertEqual(result.returncode, 1)
        self.assertEqual(sum(call.startswith("apt-get install ") for call in calls), 3)
        self.assertIn("Could not install the Linux build packages", result.stdout)


if __name__ == "__main__":
    unittest.main()
