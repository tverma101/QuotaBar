"""Regression tests for how test_suites.sh splits the Swift tests (Python stdlib only)."""

import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]

FAKE_SWIFT = """#!/usr/bin/env bash
printf '%s\\n' "$*" >> "$FAKE_LOG"
case " $* " in
  *" --filter "*) printf 'filtered shard output\\n'; [[ "$FAKE_FAIL" != filter ]] ;;
  *" --skip "*) [[ "$FAKE_FAIL" != skip ]] ;;
  *" build "*) [[ "$FAKE_FAIL" != build ]] ;;
esac
"""


class SplitSwiftTestsScriptTests(unittest.TestCase):
    def run_suites(self, *, split="1", shards=None, fail="", check_exit=0):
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
                (root / "script" / name).write_text(f"exit {check_exit}\n", encoding="utf-8")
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
            env = {
                "PATH": f"{root / 'bin'}:{os.environ['PATH']}",
                "FAKE_LOG": str(log),
                "FAKE_FAIL": fail,
                "QUOTABAR_SPLIT_TESTS": split,
            }
            if shards is not None:
                env["QUOTABAR_TEST_SHARDS"] = str(shards)
            result = subprocess.run(
                ["bash", str(root / "script" / "test_suites.sh")],
                env=env,
                capture_output=True, text=True, timeout=60, check=False,
            )
            return result, log.read_text(encoding="utf-8").splitlines() if log.exists() else []

    def test_the_shards_partition_every_test(self):
        samples = [
            *(f"QuotaBarTests.{chr(code)}Suite/testOne" for code in range(ord("A"), ord("Z") + 1)),
            "QuotaBarTests.lowercaseSuite/testOne",
            "QuotaBarCLITests.CLISuite/testOne",
            "Telemetry configuration/testOne",
        ]
        for shard_count in (2, 3, 4):
            with self.subTest(shards=shard_count):
                result, calls = self.run_suites(shards=shard_count)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn("filtered shard output", result.stdout)
                filters = [call.split(" --filter ")[1] for call in calls if " --filter " in call]
                skips = [call.split(" --skip ")[1] for call in calls if " --skip " in call]
                self.assertEqual(len(filters), shard_count - 1)
                self.assertEqual(len(skips), 1)
                skip_pattern = re.compile(skips[0])
                filter_patterns = [re.compile(pattern) for pattern in filters]
                for sample in samples:
                    hits = sum(bool(pattern.search(sample)) for pattern in filter_patterns)
                    if not skip_pattern.search(sample):
                        hits += 1
                    self.assertEqual(hits, 1, f"{sample} ran {hits} times under {shard_count} shards")

    def test_a_failure_in_the_build_or_any_shard_fails_the_run(self):
        for fail in ("build", "filter", "skip"):
            with self.subTest(fail=fail):
                result, _ = self.run_suites(fail=fail)
                self.assertNotEqual(result.returncode, 0, result.stdout)
                self.assertNotIn("All QuotaBar test suites passed", result.stdout)

    def test_a_failed_script_check_fails_the_run_before_swift_starts(self):
        result, calls = self.run_suites(check_exit=1)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("The script checks failed", result.stderr)
        self.assertEqual(calls, [])

    def test_single_process_mode_and_invalid_options(self):
        result, calls = self.run_suites(split="0")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(calls), 1)
        self.assertEqual(self.run_suites(split="2")[0].returncode, 2)
        self.assertEqual(self.run_suites(shards=5)[0].returncode, 2)


if __name__ == "__main__":
    unittest.main()
