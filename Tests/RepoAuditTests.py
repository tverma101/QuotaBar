"""Regression tests for the stdlib repository audit (Python stdlib only)."""

import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "script" / "audit_repo.py"


class RepoAuditTests(unittest.TestCase):
    def run_audit(self, files):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for name, content in files.items():
                path = root / name
                path.parent.mkdir(parents=True, exist_ok=True)
                if isinstance(content, bytes):
                    path.write_bytes(content)
                else:
                    path.write_text(content, encoding="utf-8")
            return subprocess.run(
                [sys.executable, str(SCRIPT), "--root", str(root)],
                capture_output=True, text=True, check=False,
            )

    def test_repository_passes_audit(self):
        result = subprocess.run(
            [sys.executable, str(SCRIPT)], capture_output=True, text=True, check=False
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("0 errors", result.stdout)

    def test_clean_tree_passes(self):
        result = self.run_audit({
            "Sources/Example.swift": "let x = 1\n",
            "docs/note.md": "See [itself](note.md).\n",
        })
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_detects_trailing_whitespace_and_missing_newline(self):
        result = self.run_audit({"example.swift": "let x = 1   \nlet y = 2"})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("trailing whitespace", result.stderr)
        self.assertIn("missing final newline", result.stderr)

    def test_detects_invalid_json_and_python_syntax(self):
        result = self.run_audit({"data.json": "{", "script.py": "def broken(:\n"})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("invalid JSON", result.stderr)
        self.assertIn("Python syntax error", result.stderr)

    def test_detects_private_session_link_and_personal_path(self):
        result = self.run_audit({
            "docs/note.md": "See https://app.devin.ai/sessions/private-id\nPath /Users/tejas/file\n"
        })
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("private coding-session", result.stderr)
        self.assertIn("personal home path", result.stderr)

    def test_detects_broken_markdown_link(self):
        result = self.run_audit({"docs/note.md": "See [missing](other.md).\n"})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("broken link", result.stderr)

    def test_checks_skill_frontmatter(self):
        result = self.run_audit({".agents/skills/demo/SKILL.md": "# no front matter\n"})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("front matter", result.stderr)


if __name__ == "__main__":
    unittest.main()
