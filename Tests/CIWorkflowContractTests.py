"""Regression tests for CI workflow, routing, and public-history guards (Python stdlib only)."""

import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "script" / "test_ci_workflow.sh"
WORKFLOW = ROOT / ".github" / "workflows" / "ci.yml"
WINDOWS_WORKFLOW = ROOT / ".github" / "workflows" / "windows-ci.yml"
LINUX_DESKTOP_WORKFLOW = ROOT / ".github" / "workflows" / "linux-desktop-ci.yml"
MACOS_UPDATE_WORKFLOW = ROOT / ".github" / "workflows" / "macos-update.yml"
CLASSIFIER = ROOT / "script" / "ci_needs_macos.sh"
WINDOWS_CLASSIFIER = ROOT / "script" / "ci_needs_windows.sh"
LINUX_CLASSIFIER = ROOT / "script" / "ci_needs_linux.sh"
LINUX_DESKTOP_CLASSIFIER = ROOT / "script" / "ci_needs_linux_desktop.sh"
HISTORY = ROOT / "script" / "check_public_history.py"


class CIWorkflowContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.workflow = WORKFLOW.read_text(encoding="utf-8")

    def run_contract(self, text, windows_text=None, linux_desktop_text=None):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "ci.yml"
            path.write_text(text, encoding="utf-8")
            windows_path = Path(directory) / "windows-ci.yml"
            windows_path.write_text(
                WINDOWS_WORKFLOW.read_text(encoding="utf-8") if windows_text is None else windows_text,
                encoding="utf-8",
            )
            linux_desktop_path = Path(directory) / "linux-desktop-ci.yml"
            linux_desktop_path.write_text(
                LINUX_DESKTOP_WORKFLOW.read_text(encoding="utf-8") if linux_desktop_text is None else linux_desktop_text,
                encoding="utf-8",
            )
            return subprocess.run(
                ["bash", str(SCRIPT), str(path), str(windows_path), str(linux_desktop_path)],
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
            "run: bash script/verify_rust_port.sh --without-public-suite",
            "run: bash script/verify_rust_port.sh",
        )
        result = self.run_contract(altered)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("without running the public suite again", result.stderr)

    def test_rejects_script_checks_that_can_be_skipped(self):
        for before, after in (
            ("run: bash script/test_suites.sh --scripts", "run: echo skipped"),
            ("    name: Check Scripts and Workflows\n", "    name: Check Scripts and Workflows\n    needs: route\n"),
        ):
            with self.subTest(after):
                result = self.run_contract(self.substitute(before, after))
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("must run on Linux for every change", result.stderr)

    def test_rejects_unscanned_public_artifacts(self):
        altered = self.substitute("run: bash script/verify_rust_port.sh --public-artifacts", "run: echo skipped")
        result = self.run_contract(altered)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("must scan the public artifacts", result.stderr)

    def test_rejects_rust_port_job_with_other_routing(self):
        altered = self.workflow.replace("  rust:\n", "  rust-legacy:\n", 1)
        self.assertNotEqual(altered, self.workflow)
        result = self.run_contract(altered)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Rust port job must run beside", result.stderr)

    def test_rejects_performance_dispatch_enabled_by_default(self):
        altered = self.substitute("        default: false", "        default: true")
        result = self.run_contract(altered)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("must be opt-in on manual dispatch", result.stderr)

    def test_rejects_fast_profile_for_windows_release(self):
        windows_text = WINDOWS_WORKFLOW.read_text(encoding="utf-8")
        needle = "&& 'thin' || 'off'"
        self.assertIn(needle, windows_text)
        result = self.run_contract(self.workflow, windows_text.replace(needle, "&& 'off' || 'off'", 1))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("must use the distribution Rust profile", result.stderr)

    def test_rejects_sequential_rust_port_ladder(self):
        altered = self.substitute(
            "      QUOTABAR_VERIFY_PARALLEL: '1'",
            "      QUOTABAR_VERIFY_PARALLEL: '0'",
        )
        result = self.run_contract(altered)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("independent Rust port stages in parallel", result.stderr)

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

    def test_rejects_credentials_persisted_in_any_job(self):
        for name in ("route", "check", "rust"):
            with self.subTest(job=name):
                before, job = self.workflow.split(f"  {name}:\n", 1)
                self.assertIn("persist-credentials: false", job)
                altered = before + f"  {name}:\n" + job.replace(
                    "persist-credentials: false", "persist-credentials: true", 1
                )
                result = self.run_contract(altered)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(f"{name} checkout must disable", result.stderr)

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

    def test_rejects_weakened_linux_desktop_workflow(self):
        linux_text = LINUX_DESKTOP_WORKFLOW.read_text(encoding="utf-8")
        trigger = "  pull_request:\n    branches: [main]\n"
        for before, after, message in (
            ("windows/scripts/linux-tray-smoke.py", "--version", "the tray smoke test"),
            ("cargo test --locked --release -p quotabar\n", "echo skipped\n", "the native app tests"),
            (trigger, trigger + "    paths: [windows/**]\n", "Linux desktop pull_request must classify the complete diff"),
            ("needs.route.outputs.desktop != 'false'", "needs.route.outputs.desktop == 'true'", "unless routing explicitly selects false"),
        ):
            with self.subTest(message):
                self.assertIn(before, linux_text, "fixture no longer matches Linux desktop CI; update this test")
                result = self.run_contract(self.workflow, linux_desktop_text=linux_text.replace(before, after, 1))
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(message, result.stderr)

    def test_rejects_path_filtered_windows_pull_request(self):
        windows_text = WINDOWS_WORKFLOW.read_text(encoding="utf-8")
        trigger = "  pull_request:\n    branches: [main]\n"
        self.assertIn(trigger, windows_text)
        altered = windows_text.replace(trigger, trigger + "    paths: [windows/**]\n", 1)
        result = self.run_contract(self.workflow, altered)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Windows pull_request must classify the complete diff", result.stderr)

    def test_rejects_missing_parallel_windows_frontend_job(self):
        windows_text = WINDOWS_WORKFLOW.read_text(encoding="utf-8")
        needle = "  frontend:\n"
        self.assertIn(needle, windows_text, "fixture no longer matches Windows CI; update this test")
        altered = windows_text.replace(needle, "  frontend-legacy:\n", 1)
        result = self.run_contract(self.workflow, altered)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Windows frontend tests must run in a bounded parallel job", result.stderr)

    def test_rejects_missing_windows_frontend_tests(self):
        windows_text = WINDOWS_WORKFLOW.read_text(encoding="utf-8")
        needle = "        run: bun run test\n"
        self.assertIn(needle, windows_text, "fixture no longer matches Windows CI; update this test")
        altered = windows_text.replace(needle, "        run: echo skipped\n", 1)
        result = self.run_contract(self.workflow, altered)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Windows frontend job must run the frontend and provider tests", result.stderr)

    def test_rejects_publisher_without_windows_frontend_tests(self):
        windows_text = WINDOWS_WORKFLOW.read_text(encoding="utf-8")
        needle = "    needs: [route, installer, frontend, native, upload]\n"
        self.assertIn(needle, windows_text, "fixture no longer matches Windows CI; update this test")
        altered = windows_text.replace(needle, "    needs: [route, installer, native, upload]\n", 1)
        result = self.run_contract(self.workflow, altered)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("publisher must require successful frontend tests", result.stderr)

    def test_rejects_windows_upload_without_every_test_gate(self):
        windows_text = WINDOWS_WORKFLOW.read_text(encoding="utf-8")
        for needle in ("needs.frontend.result == 'success' && ", "needs.native.result == 'success' && "):
            with self.subTest(needle):
                self.assertIn(needle, windows_text, "fixture no longer matches Windows CI; update this test")
                result = self.run_contract(self.workflow, windows_text.replace(needle, "", 1))
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("Windows QA installer upload must wait for successful frontend tests", result.stderr)

    def test_rejects_missing_windows_native_tests(self):
        windows_text = WINDOWS_WORKFLOW.read_text(encoding="utf-8")
        needle = "        run: cargo test --locked --release -p quotabar-core -p quotabar-cli\n"
        self.assertIn(needle, windows_text, "fixture no longer matches Windows CI; update this test")
        result = self.run_contract(self.workflow, windows_text.replace(needle, "        run: echo skipped\n", 1))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("must run beside the installer build", result.stderr)

    def test_macos_update_workflow_pins_actions_and_disables_credential_persistence(self):
        text = MACOS_UPDATE_WORKFLOW.read_text(encoding="utf-8")
        uses = re.findall(r"uses:\s*([^\s#]+)", text)
        self.assertTrue(uses, "macOS update workflow must use its actions")
        for reference in uses:
            self.assertRegex(
                reference,
                r"^[^@]+@[0-9a-f]{40}$",
                f"macOS update workflow action must be pinned to a commit SHA: {reference}",
            )
        checkouts = [reference for reference in uses if reference.startswith("actions/checkout@")]
        self.assertEqual(len(checkouts), 3)
        self.assertEqual(text.count("persist-credentials: false"), len(checkouts))
        publish = text.split("  publish:\n", 1)[1]
        self.assertIn("GH_TOKEN: ${{ github.token }}", publish)
        self.assertIn("git -C update-feed remote set-url origin", publish)

    def test_rejects_installer_uploading_qa_artifact_directly(self):
        windows_text = WINDOWS_WORKFLOW.read_text(encoding="utf-8")
        needle = "          name: quotabar-windows-x64-staging\n"
        self.assertIn(needle, windows_text, "fixture no longer matches Windows CI; update this test")
        altered = windows_text.replace(needle, "          name: quotabar-windows-x64-qa\n", 1)
        result = self.run_contract(self.workflow, altered)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("installer must upload only a bounded staging artifact", result.stderr)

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
        env = {
            key: value
            for key, value in os.environ.items()
            if not key.startswith(("GIT_AUTHOR_", "GIT_COMMITTER_"))
        }
        env.update(
            {
                "GIT_AUTHOR_NAME": author_name,
                "GIT_AUTHOR_EMAIL": author_email,
                "GIT_COMMITTER_NAME": author_name,
                "GIT_COMMITTER_EMAIL": author_email,
            }
        )
        message = subject + (f"\n\n{body}" if body is not None else "") + "\n"
        tree = self.run_git(repo, "write-tree").stdout.strip()
        command = ["git", "commit-tree", tree]
        parent = subprocess.run(
            ["git", "rev-parse", "--verify", "HEAD"],
            cwd=repo,
            capture_output=True,
            text=True,
            check=False,
        )
        if parent.returncode == 0:
            command.extend(["-p", parent.stdout.strip()])
        commit = subprocess.run(
            command,
            cwd=repo,
            input=message,
            capture_output=True,
            text=True,
            check=True,
            env=env,
        ).stdout.strip()
        self.run_git(repo, "update-ref", "HEAD", commit)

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


class CINeedsWindowsClassifierTests(TemporaryGitRepoMixin, unittest.TestCase):
    def classify(self, repo, base):
        return subprocess.run(
            ["bash", str(WINDOWS_CLASSIFIER), base],
            cwd=repo, capture_output=True, text=True, check=True,
        ).stdout.strip()

    def test_routes_each_windows_build_input(self):
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            self.initialize_repo(repo)
            for path in (
                "windows/app.txt",
                "Rust/quotabar-engine/Cargo.lock",
                "fixtures/customization/cases/01-merge-dormant-order.json",
                "Sources/QuotaBar/Resources/portable_layout.json",
                "Sources/QuotaBar/Resources/pricing_litellm_snapshot.json",
                "Sources/QuotaBar/Resources/pricing_models_dev_snapshot.json",
                "Sources/QuotaBar/Resources/pricing_supplement.json",
                "Sources/QuotaBar/Resources/freebuff_model_catalog.json",
                ".github/workflows/windows-ci.yml",
                ".github/workflows/update-feed.yml",
                "script/ci_needs_windows.sh",
            ):
                with self.subTest(path=path):
                    base = self.short_oid(repo)
                    self.write_file(repo, path, "change\n")
                    self.commit_paths(repo, [path], "change Windows input")
                    self.assertEqual(self.classify(repo, base), "true")

    def test_skips_macos_changes_and_falls_back_when_base_is_missing(self):
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            self.initialize_repo(repo)
            base = self.short_oid(repo)
            self.write_file(repo, "Sources/App.swift", "struct NewApp {}\n")
            self.commit_paths(repo, ["Sources/App.swift"], "change macOS app")
            self.assertEqual(self.classify(repo, base), "false")
            self.assertEqual(self.classify(repo, ""), "true")
            self.assertEqual(self.classify(repo, "missing-base"), "true")

    def test_skips_markdown_and_docs_only_changes(self):
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            self.initialize_repo(repo)
            for path in ("windows/README.md", "windows/docs/guide.md", "windows/plugins/mock/README.md"):
                with self.subTest(path=path):
                    base = self.short_oid(repo)
                    self.write_file(repo, path, "docs\n")
                    self.commit_paths(repo, [path], "change Windows docs")
                    self.assertEqual(self.classify(repo, base), "false")

    def test_runs_when_windows_code_changes_with_docs(self):
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            self.initialize_repo(repo)
            base = self.short_oid(repo)
            self.write_file(repo, "windows/docs/guide.md", "docs\n")
            self.write_file(repo, "windows/src/app.tsx", "code\n")
            self.commit_paths(repo, ["windows/docs/guide.md", "windows/src/app.tsx"], "change code and docs")
            self.assertEqual(self.classify(repo, base), "true")


class CINeedsLinuxDesktopClassifierTests(TemporaryGitRepoMixin, unittest.TestCase):
    def test_routes_app_inputs_and_skips_macos_changes(self):
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            self.initialize_repo(repo)
            for path, expected in (
                ("windows/app.txt", "true"),
                ("Rust/quotabar-engine/Cargo.lock", "true"),
                ("Sources/QuotaBar/Resources/pricing_litellm_snapshot.json", "true"),
                ("Sources/QuotaBar/Resources/pricing_models_dev_snapshot.json", "true"),
                ("Sources/QuotaBar/Resources/pricing_supplement.json", "true"),
                ("Sources/QuotaBar/Resources/freebuff_model_catalog.json", "true"),
                (".github/workflows/linux-desktop-ci.yml", "true"),
                ("script/ci_needs_linux_desktop.sh", "true"),
                ("Sources/App.swift", "false"),
            ):
                with self.subTest(path=path):
                    base = self.short_oid(repo)
                    self.write_file(repo, path, "change\n")
                    self.commit_paths(repo, [path], "change input")
                    self.assertEqual(self.classify(repo, base), expected)
            self.assertEqual(self.classify(repo, "missing-base"), "true")

    def test_skips_markdown_and_docs_only_changes(self):
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            self.initialize_repo(repo)
            for path in ("windows/README.md", "windows/docs/guide.md", "windows/plugins/mock/README.md"):
                with self.subTest(path=path):
                    base = self.short_oid(repo)
                    self.write_file(repo, path, "docs\n")
                    self.commit_paths(repo, [path], "change Windows docs")
                    self.assertEqual(self.classify(repo, base), "false")

    def classify(self, repo, base):
        return subprocess.run(
            ["bash", str(LINUX_DESKTOP_CLASSIFIER), base],
            cwd=repo, capture_output=True, text=True, check=True,
        ).stdout.strip()


class CINeedsLinuxClassifierTests(TemporaryGitRepoMixin, unittest.TestCase):
    def classify(self, repo, base):
        return subprocess.run(
            ["bash", str(LINUX_CLASSIFIER), base],
            cwd=repo, capture_output=True, text=True, check=True,
        ).stdout.strip()

    def test_routes_portable_crates_and_skips_macos_changes(self):
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            self.initialize_repo(repo)
            for path, expected in (
                ("windows/crates/quotabar-cli/src/main.rs", "true"),
                ("windows/Cargo.toml", "true"),
                ("windows/Cargo.lock", "true"),
                ("windows/plugins/mock/plugin.js", "true"),
                ("Rust/quotabar-engine/src/lib.rs", "true"),
                ("Rust/quotabar-core/src/lib.rs", "true"),
                ("Sources/QuotaBar/Resources/pricing_supplement.json", "true"),
                (".github/workflows/linux-ci.yml", "true"),
                ("script/ci_needs_linux.sh", "true"),
                ("Sources/App.swift", "false"),
            ):
                with self.subTest(path=path):
                    base = self.short_oid(repo)
                    self.write_file(repo, path, "change\n")
                    self.commit_paths(repo, [path], "change input")
                    self.assertEqual(self.classify(repo, base), expected)
            self.assertEqual(self.classify(repo, ""), "true")
            self.assertEqual(self.classify(repo, "missing-base"), "true")

    def test_skips_markdown_only_crate_and_plugin_changes(self):
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            self.initialize_repo(repo)
            for path in ("windows/plugins/antigravity-cli/README.md", "windows/crates/quotabar-cli/README.md"):
                with self.subTest(path=path):
                    base = self.short_oid(repo)
                    self.write_file(repo, path, "docs\n")
                    self.commit_paths(repo, [path], "change Markdown")
                    self.assertEqual(self.classify(repo, base), "false")

    def test_runs_when_plugin_code_changes_with_markdown(self):
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            self.initialize_repo(repo)
            base = self.short_oid(repo)
            self.write_file(repo, "windows/plugins/mock/README.md", "docs\n")
            self.write_file(repo, "windows/plugins/mock/plugin.js", "code\n")
            self.commit_paths(repo, ["windows/plugins/mock/README.md", "windows/plugins/mock/plugin.js"], "change code and docs")
            self.assertEqual(self.classify(repo, base), "true")


class CINeedsRegularMarkdownClassifierTests(TemporaryGitRepoMixin, unittest.TestCase):
    def assert_platform_classifiers(self, repo, base, expected):
        for classifier in (WINDOWS_CLASSIFIER, LINUX_DESKTOP_CLASSIFIER, LINUX_CLASSIFIER):
            with self.subTest(classifier=classifier.name):
                result = subprocess.run(
                    ["bash", str(classifier), base],
                    cwd=repo, capture_output=True, text=True, check=True,
                )
                self.assertEqual(result.stdout, expected + "\n")

    def test_markdown_named_symlink_addition_change_and_deletion_run_platform_checks(self):
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            self.initialize_repo(repo)
            self.write_file(repo, "windows/plugins/foo.md/plugin.js", "runtime\n")
            self.write_file(repo, "windows/plugins/other/plugin.js", "other runtime\n")
            self.commit_paths(repo, ["windows/plugins/foo.md/plugin.js", "windows/plugins/other/plugin.js"], "plugins")
            path = repo / "windows/plugins/sneaky.md"
            base = self.short_oid(repo)
            path.symlink_to("foo.md", target_is_directory=True)
            self.commit_paths(repo, [path], "add Markdown-named symlink")
            self.assert_platform_classifiers(repo, base, "true")

            base = self.short_oid(repo)
            path.unlink()
            path.symlink_to("other", target_is_directory=True)
            self.commit_paths(repo, [path], "retarget symlink")
            self.assert_platform_classifiers(repo, base, "true")

            base = self.short_oid(repo)
            path.unlink()
            self.commit_paths(repo, [path], "remove symlink")
            self.assert_platform_classifiers(repo, base, "true")

    def test_markdown_type_mode_and_code_rename_changes_run_platform_checks(self):
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            self.initialize_repo(repo)
            relative = "windows/plugins/mock/README.md"
            self.write_file(repo, relative, "docs\n")
            self.commit_paths(repo, [relative], "add Markdown")
            path = repo / relative

            base = self.short_oid(repo)
            # Change Git's file mode even on a filesystem with unusual chmod behavior.
            self.run_git(repo, "update-index", "--chmod=+x", relative)
            self.commit_paths(repo, [], "executable Markdown")
            self.assert_platform_classifiers(repo, base, "true")

            base = self.short_oid(repo)
            path.unlink()
            path.symlink_to("plugin.js")
            self.commit_paths(repo, [relative], "replace Markdown file with symlink")
            self.assert_platform_classifiers(repo, base, "true")

            base = self.short_oid(repo)
            path.unlink()
            path.write_text("docs again\n", encoding="utf-8")
            self.commit_paths(repo, [relative], "replace symlink with Markdown file")
            self.assert_platform_classifiers(repo, base, "true")

            code = "windows/plugins/mock/plugin.js"
            self.write_file(repo, code, "runtime\n")
            self.commit_paths(repo, [code], "add plugin code")
            base = self.short_oid(repo)
            renamed = "windows/plugins/mock/plugin.md"
            self.run_git(repo, "mv", code, renamed)
            self.commit_paths(repo, [], "rename code to Markdown")
            self.assert_platform_classifiers(repo, base, "true")

    def test_regular_markdown_addition_change_and_deletion_skip_even_with_special_path(self):
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            self.initialize_repo(repo)
            relative = "windows/plugins/mock/a space\tline\nname.md"
            for contents in ("docs\n", "edited\n", None):
                base = self.short_oid(repo)
                if contents is None:
                    (repo / relative).unlink()
                else:
                    self.write_file(repo, relative, contents)
                self.commit_paths(repo, [relative], "edit ordinary Markdown")
                self.assert_platform_classifiers(repo, base, "false")

    def test_markdown_aliased_by_existing_runtime_symlink_runs_platform_checks(self):
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            self.initialize_repo(repo)
            markdown = "windows/plugins/mock/README.md"
            self.write_file(repo, markdown, "runtime through alias\n")
            alias = repo / "windows/plugins/mock/plugin.js"
            alias.symlink_to("README.md")
            self.commit_paths(repo, [markdown, alias], "add runtime alias")
            base = self.short_oid(repo)
            self.write_file(repo, markdown, "changed runtime\n")
            self.commit_paths(repo, [markdown], "edit aliased Markdown")
            self.assert_platform_classifiers(repo, base, "true")

    def test_non_markdown_windows_docs_runs_desktop_checks(self):
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            self.initialize_repo(repo)
            base = self.short_oid(repo)
            path = "windows/docs/config.json"
            self.write_file(repo, path, "{}\n")
            self.commit_paths(repo, [path], "add non-Markdown Windows docs file")
            for classifier in (WINDOWS_CLASSIFIER, LINUX_DESKTOP_CLASSIFIER):
                with self.subTest(classifier=classifier.name):
                    result = subprocess.run(
                        ["bash", str(classifier), base],
                        cwd=repo, capture_output=True, text=True, check=True,
                    )
                    self.assertEqual(result.stdout, "true\n")

    def test_shared_classifier_helper_changes_run_platform_checks(self):
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            self.initialize_repo(repo)
            base = self.short_oid(repo)
            path = "script/ci_regular_markdown_only.sh"
            self.write_file(repo, path, "# shared routing helper\n")
            self.commit_paths(repo, [path], "add shared routing helper")
            self.assert_platform_classifiers(repo, base, "true")


class CILinuxPackageInstallerRoutingTests(TemporaryGitRepoMixin, unittest.TestCase):
    def assert_routes(self, repo, base, linux, macos):
        for script, expected in (
            (LINUX_CLASSIFIER, linux),
            (LINUX_DESKTOP_CLASSIFIER, linux),
            (CLASSIFIER, macos),
        ):
            with self.subTest(classifier=script.name, base=base):
                result = subprocess.run(
                    ["bash", str(script), base],
                    cwd=repo, capture_output=True, text=True, check=True,
                )
                self.assertEqual(result.stdout.strip(), expected)

    def test_installer_add_edit_and_delete_run_both_linux_jobs(self):
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            self.initialize_repo(repo)
            helper = "script/ci_apt_install.sh"
            for contents in ("new helper", "updated helper", None):
                with self.subTest(contents=contents):
                    base = self.short_oid(repo)
                    if contents is None:
                        (repo / helper).unlink()
                    else:
                        self.write_file(repo, helper, contents)
                    self.commit_paths(repo, [helper], "change Linux package installer")
                    self.assert_routes(repo, base, "true", "false")

    def test_installer_with_documentation_and_macos_source_changes(self):
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            self.initialize_repo(repo)
            base = self.short_oid(repo)
            helper = "script/ci_apt_install.sh"
            self.write_file(repo, helper, "new helper")
            self.write_file(repo, "docs/guide.md", "changed guide")
            self.commit_paths(repo, [helper, "docs/guide.md"], "installer and docs")
            self.assert_routes(repo, base, "true", "false")

            self.write_file(repo, "Sources/App.swift", "struct NewApp {}")
            self.commit_paths(repo, ["Sources/App.swift"], "macOS source change")
            self.assert_routes(repo, base, "true", "true")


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

    def test_script_and_other_platform_ci_changes_skip_macos(self):
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            self.initialize_repo(repo)
            for path, expected in (
                (".github/workflows/linux-desktop-ci.yml", "false"),
                (".github/workflows/update-feed.yml", "false"),
                (".github/workflows/stale.yml", "false"),
                ("script/ci_needs_linux.sh", "false"),
                ("script/test_ci_workflow.sh", "false"),
                ("Tests/CIWorkflowContractTests.py", "false"),
                (".github/workflows/ci.yml", "true"),
                ("script/ci_needs_macos.sh", "true"),
                ("script/test_suites.sh", "true"),
                ("Tests/QuotaBarTests/AppTests.swift", "true"),
            ):
                with self.subTest(path=path):
                    self.write_file(repo, path, "change\n")
                    self.commit_paths(repo, [path], "change")
                    self.assert_classifier(repo, "HEAD^1", expected)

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


if __name__ == "__main__":
    unittest.main()
