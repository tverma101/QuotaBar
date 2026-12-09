"""Regression tests for CI workflow, routing, and public-history guards (Python stdlib only)."""

import subprocess
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "script" / "test_ci_workflow.sh"
WORKFLOW = ROOT / ".github" / "workflows" / "ci.yml"
WINDOWS_WORKFLOW = ROOT / ".github" / "workflows" / "windows-ci.yml"
CLASSIFIER = ROOT / "script" / "ci_needs_macos.sh"
HISTORY = ROOT / "script" / "check_public_history.py"


class CIWorkflowContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.workflow = WORKFLOW.read_text(encoding="utf-8")

    def run_contract(self, text, windows_text=None):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "ci.yml"
            path.write_text(text, encoding="utf-8")
            windows_path = Path(directory) / "windows-ci.yml"
            windows_path.write_text(
                WINDOWS_WORKFLOW.read_text(encoding="utf-8") if windows_text is None else windows_text,
                encoding="utf-8",
            )
            return subprocess.run(
                ["bash", str(SCRIPT), str(path), str(windows_path)],
                capture_output=True,
                text=True,
                check=False,
            )

    def substitute(self, before, after):
        self.assertIn(before, self.workflow, "fixture no longer matches CI; update this test")
        return self.workflow.replace(before, after, 1)

    def test_repository_workflow_satisfies_contract(self):
        result = self.run_contract(self.workflow)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_rejects_missing_full_suite_driver(self):
        altered = self.substitute("run: bash script/test_suites.sh", "run: echo no tests")
        self.assertNotEqual(self.run_contract(altered).returncode, 0)

    def test_rejects_missing_product_build(self):
        altered = self.substitute("run: bash script/test_suites.sh --build", "run: bash script/test_suites.sh")
        self.assertNotEqual(self.run_contract(altered).returncode, 0)

    def test_rejects_rebuilding_public_suite_in_rust_port_ladder(self):
        altered = self.substitute(
            "run: bash script/verify_rust_port.sh --after-public-suite",
            "run: bash script/verify_rust_port.sh",
        )
        result = self.run_contract(altered)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("must reuse the public suite build", result.stderr)

    def test_rejects_comment_only_pretend_suite(self):
        altered = self.substitute(
            "run: bash script/test_suites.sh", "run: |\n          # bash script/test_suites.sh\n          echo no tests"
        )
        self.assertNotEqual(self.run_contract(altered).returncode, 0)

    def test_rejects_missing_pull_request_trigger(self):
        altered = self.substitute("  pull_request:\n", "  pull_request_target:\n")
        self.assertNotEqual(self.run_contract(altered).returncode, 0)

    def test_rejects_path_filtered_pr(self):
        altered = self.substitute(
            "  pull_request:\n    branches: [main]\n",
            "  pull_request:\n    branches: [main]\n    paths: [Sources/**]\n",
        )
        self.assertNotEqual(self.run_contract(altered).returncode, 0)

    def test_rejects_credentials_persisted_in_route_or_check(self):
        route_half, check_half = self.workflow.split("  check:\n", 1)
        self.assertEqual(route_half.count("persist-credentials: false"), 1)
        self.assertEqual(check_half.count("persist-credentials: false"), 1)
        for name, altered_route, altered_check in (
            ("route", route_half.replace("persist-credentials: false", "persist-credentials: true", 1), check_half),
            ("check", route_half, check_half.replace("persist-credentials: false", "persist-credentials: true", 1)),
        ):
            with self.subTest(job=name):
                altered = altered_route + "  check:\n" + altered_check
                self.assertNotEqual(self.run_contract(altered).returncode, 0)

    def test_rejects_always_skipped_check_condition(self):
        altered = self.substitute(
            "    if: ${{ !cancelled() && (needs.route.result != 'success' || needs.route.outputs.macos != 'false') }}",
            "    if: ${{ false }}",
        )
        self.assertNotEqual(self.run_contract(altered).returncode, 0)

    def test_rejects_wrong_runner(self):
        altered = self.substitute("runs-on: macos-26", "runs-on: self-hosted")
        self.assertNotEqual(self.run_contract(altered).returncode, 0)

    def test_rejects_missing_main_branch(self):
        altered = self.substitute("branches: [main]", "branches: [develop]")
        self.assertNotEqual(self.run_contract(altered).returncode, 0)

    def test_rejects_windows_workflow_missing_release_tag_trigger(self):
        windows_text = WINDOWS_WORKFLOW.read_text(encoding="utf-8")
        needle = "    tags: ['v*']\n"
        self.assertIn(needle, windows_text, "fixture no longer matches Windows CI; update this test")
        result = self.run_contract(self.workflow, windows_text.replace(needle, "", 1))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Windows CI must run on release tag pushes", result.stderr)

    def test_rejects_windows_pull_request_missing_engine_path(self):
        windows_text = WINDOWS_WORKFLOW.read_text(encoding="utf-8")
        pull_request = windows_text.split("  pull_request:\n", 1)[1]
        needle = "'Rust/quotabar-engine/**'"
        self.assertIn(needle, pull_request, "fixture no longer matches Windows CI; update this test")
        altered_pr = pull_request.replace(needle + ", ", "", 1)
        altered = windows_text.split("  pull_request:\n", 1)[0] + "  pull_request:\n" + altered_pr
        result = self.run_contract(self.workflow, altered)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Windows pull_request must include Rust/quotabar-engine/**", result.stderr)


class TemporaryGitRepoMixin:
    def run_git(self, repo, *args):
        return subprocess.run(
            ["git", *args],
            cwd=repo,
            capture_output=True,
            text=True,
            check=True,
        )

    def write_file(self, repo, relative_path, contents):
        path = repo / relative_path
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(contents, encoding="utf-8")

    def commit_paths(
        self,
        repo,
        paths,
        subject,
        body=None,
        author_name="Test",
        author_email="test@example.com",
    ):
        for path in paths:
            self.run_git(repo, "add", "--", str(path))
        command = [
            "git",
            "-c",
            "commit.gpgsign=false",
            "-c",
            "core.hooksPath=/dev/null",
            "-c",
            f"user.name={author_name}",
            "-c",
            f"user.email={author_email}",
            "commit",
            "-q",
            "-m",
            subject,
        ]
        if body is not None:
            command.extend(["-m", body])
        subprocess.run(command, cwd=repo, capture_output=True, text=True, check=True)

    def initialize_repo(self, repo):
        self.run_git(repo, "init", "-q", "--template=")
        files = {
            "README.md": "# fixture\n",
            "docs/guide.md": "guide\n",
            "windows/app.txt": "windows\n",
            ".github/workflows/windows-ci.yml": "name: Windows\n",
            ".github/workflows/ci.yml": "name: CI\n",
            "Package.resolved": "{}\n",
            "Sources/App.swift": "struct App {}\n",
        }
        for relative_path, contents in files.items():
            self.write_file(repo, relative_path, contents)
        self.commit_paths(repo, files, "baseline")

    def short_oid(self, repo, ref="HEAD"):
        return self.run_git(repo, "rev-parse", "--short", ref).stdout.strip()


class CINeedsMacOSClassifierTests(TemporaryGitRepoMixin, unittest.TestCase):
    def classifier_result(self, repo, base):
        return subprocess.run(
            ["bash", str(CLASSIFIER), base],
            cwd=repo,
            capture_output=True,
            text=True,
            check=False,
        )

    def assert_classifier(self, repo, base, expected):
        result = self.classifier_result(repo, base)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, expected + "\n")

    def test_docs_windows_and_windows_ci_only_changes_skip_macos(self):
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            self.initialize_repo(repo)
            for relative_path in (
                "README.md",
                "docs/guide.md",
                "windows/app.txt",
                ".github/workflows/windows-ci.yml",
            ):
                path = repo / relative_path
                path.write_text(path.read_text(encoding="utf-8") + "change\n", encoding="utf-8")
            self.commit_paths(
                repo,
                [
                    "README.md",
                    "docs/guide.md",
                    "windows/app.txt",
                    ".github/workflows/windows-ci.yml",
                ],
                "ignored changes",
            )
            self.assert_classifier(repo, "HEAD^1", "false")

    def test_mixed_docs_and_source_changes_run_macos(self):
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            self.initialize_repo(repo)
            docs = repo / "docs/guide.md"
            source = repo / "Sources/App.swift"
            docs.write_text(docs.read_text(encoding="utf-8") + "change\n", encoding="utf-8")
            source.write_text(source.read_text(encoding="utf-8") + "// change\n", encoding="utf-8")
            self.commit_paths(repo, ["docs/guide.md", "Sources/App.swift"], "mixed changes")
            self.assert_classifier(repo, "HEAD^1", "true")

    def test_sources_readme_addition_runs_macos(self):
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            self.initialize_repo(repo)
            self.write_file(repo, "Sources/README.md", "# runtime input documentation\n")
            self.commit_paths(repo, ["Sources/README.md"], "add source readme")
            self.assert_classifier(repo, "HEAD^1", "true")

    def test_package_resolved_change_runs_macos(self):
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            self.initialize_repo(repo)
            self.write_file(repo, "Package.resolved", "{\"pins\": []}\n")
            self.commit_paths(repo, ["Package.resolved"], "package change")
            self.assert_classifier(repo, "HEAD^1", "true")

    def test_ci_workflow_change_runs_macos(self):
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            self.initialize_repo(repo)
            self.write_file(repo, ".github/workflows/ci.yml", "name: Changed CI\n")
            self.commit_paths(repo, [".github/workflows/ci.yml"], "ci change")
            self.assert_classifier(repo, "HEAD^1", "true")

    def test_source_moved_into_docs_runs_macos(self):
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            self.initialize_repo(repo)
            source = repo / "Sources/App.swift"
            self.write_file(repo, "docs/App.swift", source.read_text(encoding="utf-8"))
            source.unlink()
            self.commit_paths(repo, ["Sources/App.swift", "docs/App.swift"], "move source")
            self.assert_classifier(repo, "HEAD^1", "true")

    def test_nonexistent_base_runs_macos(self):
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            self.initialize_repo(repo)
            self.assert_classifier(repo, "does-not-exist", "true")

    def test_empty_base_runs_macos(self):
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            self.initialize_repo(repo)
            self.assert_classifier(repo, "", "true")


class PublicHistoryCheckTests(TemporaryGitRepoMixin, unittest.TestCase):
    def history_result(self, repo, base, head=None):
        command = ["python3", str(HISTORY), base]
        if head is not None:
            command.append(head)
        return subprocess.run(command, cwd=repo, capture_output=True, text=True, check=False)

    def test_flags_generated_checkpoints_attribution_and_private_links_without_leaking_content(self):
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            self.initialize_repo(repo)
            base = self.short_oid(repo)
            private_url = "https://app.devin.ai/sessions/private-fixture-id"
            author_email = "freebuff@example.invalid"

            self.write_file(repo, "incoming-one.txt", "one\n")
            self.commit_paths(
                repo,
                ["incoming-one.txt"],
                "WIP: Freebuff/private checkpoint",
                body="Generated with Freebuff\n\n" + private_url,
                author_name="Freebuff",
                author_email=author_email,
            )
            first = self.short_oid(repo)

            self.write_file(repo, "incoming-two.txt", "two\n")
            self.commit_paths(
                repo,
                ["incoming-two.txt"],
                "Add clean-looking feature",
                body="Co-authored-by: Codebuff <noreply@codebuff.com>",
            )
            second = self.short_oid(repo)

            result = self.history_result(repo, base)
            self.assertEqual(result.returncode, 1, result.stderr)
            self.assertIn(first, result.stderr)
            self.assertIn(second, result.stderr)
            self.assertIn("FreeBuff/Codebuff author or WIP checkpoint; review provenance", result.stderr)
            self.assertIn("generated attribution", result.stderr)
            self.assertIn("private coding-session or attachment link", result.stderr)
            self.assertNotIn(private_url, result.stderr)
            self.assertNotIn(author_email, result.stderr)

    def test_only_incoming_range_counts_and_provider_mention_is_allowed(self):
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            self.initialize_repo(repo)
            self.write_file(repo, "checkpoint.txt", "checkpoint\n")
            self.commit_paths(
                repo,
                ["checkpoint.txt"],
                "WIP: Freebuff/private checkpoint",
                author_name="Freebuff",
                author_email="freebuff@example.invalid",
            )
            base = self.short_oid(repo)

            self.write_file(repo, "provider.txt", "provider\n")
            self.commit_paths(repo, ["provider.txt"], "Add Freebuff provider support")

            result = self.history_result(repo, base)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stderr, "")

    def test_unknown_base_exits_two(self):
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            self.initialize_repo(repo)
            result = self.history_result(repo, "does-not-exist")
            self.assertEqual(result.returncode, 2)
            self.assertIn("Could not inspect the requested commit range.", result.stderr)

    def test_local_override_cannot_leak_in_an_earlier_commit(self):
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            self.initialize_repo(repo)
            base = self.short_oid(repo)
            overrides = ("Sources/QuotaBar/LocalOverrides", "Tests/QuotaBarTests/LocalOverrides")
            keepers = [f"{path}/.gitignore" for path in overrides]
            for path in keepers:
                self.write_file(repo, path, "*\n!.gitignore\n")
            self.commit_paths(repo, keepers, "Keep empty override directories")
            self.assertEqual(self.history_result(repo, base).returncode, 0)

            for directory in overrides:
                path = f"{directory}/Owner.swift"
                self.write_file(repo, path, "// local source fixture\n")
                self.run_git(repo, "add", "-f", "--", path)
                self.commit_paths(repo, [], "Accidentally include owner source")
                leaked = self.short_oid(repo)
                self.run_git(repo, "rm", "--", path)
                self.commit_paths(repo, [], "Remove owner source")
                result = self.history_result(repo, base)
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertIn(f"{leaked}: local-only override path in public history", result.stderr)


if __name__ == "__main__":
    unittest.main()
