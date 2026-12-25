"""Regression tests for verify_rust_port.sh stage execution (Python stdlib only)."""

import os
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "script" / "verify_rust_port.sh"


class VerifyRustPortScriptTests(unittest.TestCase):
    def setUp(self):
        self._temp = tempfile.TemporaryDirectory()
        self.root = Path(self._temp.name)
        (self.root / "script").mkdir()

    def tearDown(self):
        self._temp.cleanup()

    def write_executable(self, path, text, mode=0o644):
        path.write_text(text, encoding="utf-8")
        path.chmod(mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)

    def prepare_fake_toolchain(self):
        self.write_executable(
            self.root / "script" / "verify_rust_port.sh",
            SCRIPT.read_text(encoding="utf-8"),
            mode=0o755,
        )
        self.write_executable(
            self.root / "script" / "build_rust_core.sh",
            """#!/usr/bin/env bash
set -euo pipefail
if [[ "${RELEASE:-0}" == 1 && "${QUOTABAR_GOOGLE_PRIVATE_ACCESS:-0}" == 1 ]]; then
    printf 'cannot be combined with RELEASE=1\\n' >&2
    exit 1
fi
exit 0
""",
        )
        self.write_executable(
            self.root / "script" / "build_and_run.sh",
            """#!/usr/bin/env bash
if [[ "${RELEASE:-0}" == 1 && "${QUOTABAR_GOOGLE_PRIVATE_ACCESS:-0}" == 1 ]]; then
    printf 'cannot be combined with RELEASE=1\\n' >&2
    exit 1
fi
exit 0
""",
        )
        self.bin_dir = self.root / "bin"
        self.bin_dir.mkdir()
        self.write_executable(
            self.bin_dir / "rustc",
            "#!/usr/bin/env bash\nprintf 'rustc 1.0\\nhost: aarch64-apple-darwin\\n'\n",
        )
        self.write_executable(
            self.bin_dir / "cargo",
            """#!/usr/bin/env bash
set -euo pipefail
case " $* " in
  *" fmt "*) exit 0 ;;
  *" test "*)
    if [[ " $* " == *" google-private-access "* ]]; then
      printf 'fake private engine tests output\n'
      touch "${FAKE_DIR:?}/private-started"
      [[ "${FAKE_FAIL:-}" == private ]] && exit 1
      if [[ "${QUOTABAR_VERIFY_PARALLEL:-0}" == 1 ]]; then
        for _ in $(seq 1 3000); do
          if [[ -f "${FAKE_DIR}/public-started" ]]; then break; fi
          sleep 0.01
        done
        [[ -f "${FAKE_DIR}/public-started" ]] || exit 3
      fi
    else
      printf 'fake public engine tests output\n'
      touch "${FAKE_DIR:?}/public-started"
      [[ "${FAKE_FAIL:-}" == public ]] && exit 1
      if [[ "${QUOTABAR_VERIFY_PARALLEL:-0}" == 1 ]]; then
        for _ in $(seq 1 3000); do
          if [[ -f "${FAKE_DIR}/private-started" ]]; then break; fi
          sleep 0.01
        done
        [[ -f "${FAKE_DIR}/private-started" ]] || exit 3
      fi
    fi
    ;;
esac
exit 0
""",
        )
        self.write_executable(
            self.bin_dir / "swift",
            """#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == build && " $* " == *" --show-bin-path "* ]]; then
    printf '%s\\n' "${FAKE_BIN_PATH:?}"
    exit 0
fi
[[ "${FAKE_FAIL:-}" == swift ]] && exit 1
exit 0
""",
        )
        self.write_executable(
            self.bin_dir / "strings",
            """#!/usr/bin/env bash
set -euo pipefail
printf 'compiled \\377 bytes\\n'
for arg in "$@"; do
    if [[ "$arg" == *"/private-google/"* ]]; then
        printf 'https://oauth2.googleapis.com/token\\n'
    fi
done
exit 0
""",
        )

    def run_script(self, *, parallel="1", fail=None, timeout=120, mode="--without-public-suite"):
        state = self.root / "state"
        state.mkdir(exist_ok=True)
        for name in ("public-started", "private-started"):
            (state / name).unlink(missing_ok=True)
        env = {
            # Hosted runners use UTF-8, where macOS awk rejects bytes that are not valid text.
            "LC_ALL": "en_US.UTF-8",
            "PATH": f"{self.bin_dir}:{os.environ['PATH']}",
            "HOME": os.environ.get("HOME", str(self.root)),
            "FAKE_DIR": str(state),
            "FAKE_BIN_PATH": str(self.root / "product-bin"),
            "QUOTABAR_VERIFY_PARALLEL": parallel,
        }
        if fail:
            env["FAKE_FAIL"] = fail
        return subprocess.run(
            ["bash", str(self.root / "script" / "verify_rust_port.sh"), mode],
            cwd=self.root,
            env=env,
            capture_output=True,
            errors="replace",
            text=True,
            timeout=timeout,
            check=False,
        )

    def test_parallel_mode_overlaps_public_and_private_engine_tests(self):
        self.prepare_fake_toolchain()
        result = self.run_script()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("8 passed, 0 failed", result.stdout)
        self.assertIn("PASS  Public engine tests", result.stdout)
        self.assertIn("PASS  Private Google Swift products", result.stdout)
        self.assertIn("[public-engine] fake public engine tests output", result.stdout)

    def test_sequential_mode_prints_public_tests_before_private_stages(self):
        self.prepare_fake_toolchain()
        result = self.run_script(parallel="0")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("8 passed, 0 failed", result.stdout)
        public_output = result.stdout.index("fake public engine tests output")
        private_header = result.stdout.index("==> Private Google engine tests")
        self.assertLess(public_output, private_header)
        self.assertNotIn("[public-engine]", result.stdout)

    def test_rejects_invalid_parallel_value(self):
        self.prepare_fake_toolchain()
        result = self.run_script(parallel="2")
        self.assertEqual(result.returncode, 2)
        self.assertIn("QUOTABAR_VERIFY_PARALLEL must be 0 or 1", result.stderr)

    def test_parallel_mode_still_runs_every_stage_and_reports_failure(self):
        self.prepare_fake_toolchain()
        result = self.run_script(fail="public")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("7 passed, 1 failed", result.stdout)
        self.assertIn("FAIL  Public engine tests", result.stderr)
        self.assertIn("PASS  Private archive contains the private transport", result.stdout)

    def test_private_failure_does_not_skip_following_stages(self):
        self.prepare_fake_toolchain()
        result = self.run_script(fail="private")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("7 passed, 1 failed", result.stdout)
        self.assertIn("FAIL  Private Google engine tests", result.stderr)
        self.assertIn("PASS  Private Google archive", result.stdout)
        self.assertIn("PASS  Private archive contains the private transport", result.stdout)

    def test_public_artifacts_mode_only_scans_and_catches_private_transport(self):
        self.prepare_fake_toolchain()
        result = self.run_script(mode="--public-artifacts")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("1 passed, 0 failed", result.stdout)
        self.assertNotIn("engine tests", result.stdout)

        strings = self.bin_dir / "strings"
        strings.write_text("#!/usr/bin/env bash\nprintf 'https://oauth2.googleapis.com/token\\n'\n", encoding="utf-8")
        result = self.run_script(mode="--public-artifacts")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("0 passed, 1 failed", result.stdout)

    def test_rejects_unknown_mode(self):
        self.prepare_fake_toolchain()
        self.assertEqual(self.run_script(mode="--after-public-suite").returncode, 2)


if __name__ == "__main__":
    unittest.main()
