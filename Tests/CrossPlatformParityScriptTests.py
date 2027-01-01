"""Regression tests for the cross-platform parity guardrail script (#351)."""

import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "script" / "check_cross_platform_parity.py"


class CrossPlatformParityScriptTests(unittest.TestCase):
    def run_script(self, *args):
        return subprocess.run(
            [sys.executable, str(SCRIPT), *args],
            cwd=ROOT,
            capture_output=True,
            text=True,
            check=False,
        )

    def test_self_test_proves_every_guardrail_failure_mode(self):
        result = self.run_script("--self-test")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("Cross-platform parity guardrail self-test passed", result.stdout)

    def test_reintroduced_module_fails_even_on_an_incomplete_tree(self):
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            retired = repo / "windows/crates/quotabar-core/src/codex_pricing.rs"
            retired.parent.mkdir(parents=True)
            retired.write_text("", encoding="utf-8")
            result = self.run_script("--repo-root", str(repo))
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("retired Windows duplicate module reappeared", result.stderr)

    def test_ci_runs_shared_provider_fixtures_on_all_three_platforms(self):
        windows = (ROOT / ".github/workflows/windows-ci.yml").read_text(encoding="utf-8")
        linux = (ROOT / ".github/workflows/linux-ci.yml").read_text(encoding="utf-8")
        macos = (ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
        fixture_command = "cargo test --locked --release -p quotabar-core --test provider_fixtures --test engine_bridge_fixture"
        self.assertIn(fixture_command, windows)
        self.assertIn(fixture_command, linux)
        self.assertIn("bash script/verify_rust_port.sh --without-public-suite", macos)
        verify = (ROOT / "script/verify_rust_port.sh").read_text(encoding="utf-8")
        self.assertIn("bash script/check_provider_fixtures.sh", verify)
        fixtures_script = (ROOT / "script/check_provider_fixtures.sh").read_text(encoding="utf-8")
        self.assertIn("script/check_cross_platform_parity.py", fixtures_script)
        scripts_driver = (ROOT / "script/test_suites.sh").read_text(encoding="utf-8")
        self.assertIn("script/check_cross_platform_parity.py --self-test", scripts_driver)

    def test_strict_all_provider_mode_flags_missing_fixtures(self):
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            fixtures = repo / "fixtures/providers"
            fixtures.mkdir(parents=True)
            (fixtures / "README.md").write_text("# fixtures\n", encoding="utf-8")
            result = self.run_script("--repo-root", str(repo), "--require-all-providers")
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("missing required fixture coverage for shared provider 'hermes'", result.stderr)


if __name__ == "__main__":
    unittest.main()
