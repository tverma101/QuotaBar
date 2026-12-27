"""Regression tests for how test_suites.sh splits the Swift tests (Python stdlib only)."""

import os
import subprocess
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]

FAKE_SWIFT = """#!/usr/bin/env bash
printf '%s\\n' "$*" >> "$FAKE_LOG"
case " $* " in
  *" --filter "*) printf 'filtered half output\\n'; [[ "$FAKE_FAIL" != filter ]] ;;
  *" --skip "*) [[ "$FAKE_FAIL" != skip ]] ;;
  *" build "*) [[ "$FAKE_FAIL" != build ]] ;;
esac
"""


class SplitSwiftTestsScriptTests(unittest.TestCase):
    def run_suites(self, *, split="1", fail=""):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "script").mkdir()
            (root / "bin").mkdir()
            (root / "Rust" / "quotabar-core").mkdir(parents=True)
            suites = (ROOT / "script" / "test_suites.sh").read_text(encoding="utf-8")
            (root / "script" / "test_suites.sh").write_text(suites, encoding="utf-8")
            (root / "script" / "build_rust_core.sh").write_text(
                '[[ "$#" == 1 && "$1" == --test ]]\n', encoding="utf-8"
            )
            for name in ("test_ci_workflow.sh", "test_measure_token_accounting.sh"):
                (root / "script" / name).write_text("exit 0\n", encoding="utf-8")
            for name, text in (
                ("swift", FAKE_SWIFT),
                ("rustc", "#!/usr/bin/env bash\necho 'host: aarch64-apple-darwin'\n"),
                ("cargo", "#!/usr/bin/env bash\n"),
                ("python3", "#!/usr/bin/env bash\n"),
            ):
                tool = root / "bin" / name
                tool.write_text(text, encoding="utf-8")
                tool.chmod(0o755)
            log = root / "swift.log"
            result = subprocess.run(
                ["bash", str(root / "script" / "test_suites.sh")],
                env={
                    "PATH": f"{root / 'bin'}:{os.environ['PATH']}",
                    "FAKE_LOG": str(log),
                    "FAKE_FAIL": fail,
                    "QUOTABAR_SPLIT_TESTS": split,
                },
                capture_output=True, text=True, timeout=60, check=False,
            )
            return result, log.read_text(encoding="utf-8").splitlines() if log.exists() else []

    def test_the_halves_cover_every_test(self):
        result, calls = self.run_suites()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("filtered half output", result.stdout)
        # One half runs what the other leaves out, so both must use the same pattern.
        patterns = {
            flag: call.split(f" {flag} ")[1] for call in calls for flag in ("--filter", "--skip") if f" {flag} " in call
        }
        self.assertEqual(set(patterns), {"--filter", "--skip"})
        self.assertEqual(patterns["--filter"], patterns["--skip"])

    def test_a_failure_in_the_build_or_either_half_fails_the_run(self):
        for fail in ("build", "filter", "skip"):
            with self.subTest(fail=fail):
                result, _ = self.run_suites(fail=fail)
                self.assertNotEqual(result.returncode, 0, result.stdout)
                self.assertNotIn("All QuotaBar test suites passed", result.stdout)

    def test_runs_once_by_default_and_rejects_other_values(self):
        result, calls = self.run_suites(split="0")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(calls), 1)
        self.assertEqual(self.run_suites(split="2")[0].returncode, 2)


if __name__ == "__main__":
    unittest.main()
