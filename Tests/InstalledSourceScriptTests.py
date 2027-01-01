"""An install must not silently drop app changes that only the installed copy has."""

import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
GUARD = ROOT / "script" / "installed_source.sh"


class InstalledSourceTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.base = Path(temp.name)
        self.env = {**os.environ, "HOME": temp.name, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1",
                    **{f"GIT_{who}_{key}": value for who in ("AUTHOR", "COMMITTER")
                       for key, value in (("NAME", "Test"), ("EMAIL", "test@example.com"))}}
        self.env.pop("ALLOW_DROPPING_INSTALLED_CHANGES", None)
        self.main = self.base / "main"
        self.main.mkdir()
        self.git(self.main, "init", "-q", "-b", "main")
        self.write(self.main, "Sources/App.swift", "one\ntwo\nthree\nfour\nfive\nsix\n")
        self.write(self.main, "docs/guide.md", "guide\n")
        self.commit(self.main, "start")
        self.other = self.base / "other"
        self.git(self.main, "worktree", "add", "-q", "-b", "feature", str(self.other))

    def git(self, root, *args):
        return subprocess.run(["git", "-C", str(root), *args], env=self.env, check=True,
                              capture_output=True, text=True).stdout.strip()

    def write(self, root, path, text):
        file = root / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(text, encoding="utf-8")

    def commit(self, root, message):
        self.git(root, "add", "-A")
        self.git(root, "commit", "-q", "-m", message)

    def guard(self, command, **env):
        return subprocess.run(["bash", "-euo", "pipefail", "-c", f'source "{GUARD}"; {command}'],
                              env={**self.env, **env}, capture_output=True, text=True, timeout=30)

    def snapshot(self, root):
        result = self.guard(f'snapshot_app_source "{root}"')
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout.strip()

    def install_over(self, root, installed, **env):
        return self.guard(f'assert_installed_source_kept "{root}" "{self.snapshot(root)}" "{installed}"', **env)

    def test_snapshot_holds_uncommitted_source_and_leaves_the_checkout_alone(self):
        self.write(self.other, "Sources/New.swift", "new\n")
        self.write(self.other, "docs/draft.md", "private draft\n")
        before = self.git(self.other, "status", "--porcelain")
        commit = self.snapshot(self.other)
        self.assertEqual(self.git(self.other, "status", "--porcelain"), before)
        files = self.git(self.main, "ls-tree", "-r", "--name-only", commit).splitlines()
        self.assertIn("Sources/New.swift", files)
        self.assertNotIn("docs/draft.md", files)

    def test_refuses_to_drop_uncommitted_work_from_another_checkout(self):
        self.write(self.other, "Sources/New.swift", "new\n")
        installed = self.snapshot(self.other)
        result = self.install_over(self.main, installed)
        self.assertEqual(result.returncode, 1)
        for text in ("Sources/New.swift", "branch: feature", installed, "ALLOW_DROPPING_INSTALLED_CHANGES=1"):
            self.assertIn(text, result.stderr)
        allowed = self.install_over(self.main, installed, ALLOW_DROPPING_INSTALLED_CHANGES="1")
        self.assertEqual(allowed.returncode, 0, allowed.stderr)

    def test_allows_an_install_once_the_work_is_included(self):
        self.write(self.other, "Sources/App.swift", "ONE\ntwo\nthree\nfour\nfive\nsix\n")
        installed = self.snapshot(self.other)
        # Squashed onto a branch that moved on, so no commit is shared with the installed source.
        self.write(self.main, "Sources/App.swift", "ONE\ntwo\nthree\nfour\nfive\nSIX\n")
        self.commit(self.main, "squashed and more")
        result = self.install_over(self.main, installed)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_refuses_when_both_sides_changed_the_same_lines(self):
        self.write(self.other, "Sources/App.swift", "installed\ntwo\nthree\nfour\nfive\nsix\n")
        installed = self.snapshot(self.other)
        self.write(self.main, "Sources/App.swift", "different\ntwo\nthree\nfour\nfive\nsix\n")
        self.assertEqual(self.install_over(self.main, installed).returncode, 1)

    def test_the_same_checkout_may_undo_its_own_edit(self):
        self.write(self.other, "Sources/App.swift", "attempt\n")
        installed = self.snapshot(self.other)
        self.git(self.other, "checkout", "--", "Sources")
        result = self.install_over(self.other, installed)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.git(self.other, "checkout", "-q", "-b", "unrelated")
        self.assertEqual(self.install_over(self.other, installed).returncode, 1)

    def test_changes_outside_the_app_do_not_block(self):
        self.write(self.other, "docs/guide.md", "rewritten\n")
        self.commit(self.other, "docs only")
        result = self.install_over(self.main, self.snapshot(self.other))
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_refuses_source_this_repository_has_never_seen(self):
        result = self.install_over(self.main, "0123456789abcdef0123456789abcdef01234567")
        self.assertEqual(result.returncode, 1)
        self.assertIn("does not have", result.stderr)

    def test_a_fresh_clone_replaces_an_unchanged_install(self):
        base = self.guard(f'unchanged_source_base "{self.main}" "{self.snapshot(self.main)}"').stdout.strip()
        self.assertEqual(base, self.git(self.main, "rev-parse", "HEAD"))
        clone = self.base / "clone"
        self.git(self.base, "clone", "-q", f"file://{self.main}", str(clone))
        missing = "0123456789abcdef0123456789abcdef01234567"
        command = f'assert_installed_source_kept "{clone}" "{self.snapshot(clone)}" {missing}'
        self.assertEqual(self.guard(f"{command} {base}").returncode, 0)
        self.assertEqual(self.guard(command).returncode, 1)

    def test_changed_source_has_no_unchanged_base(self):
        self.write(self.other, "Sources/New.swift", "new\n")
        result = self.guard(f'unchanged_source_base "{self.other}" "{self.snapshot(self.other)}"')
        self.assertEqual((result.returncode, result.stdout), (0, ""))

    def test_a_downloaded_folder_is_not_recorded(self):
        self.write(self.base, "zip/Sources/App.swift", "one\n")
        self.assertEqual(self.guard(f'app_source_is_recorded "{self.main}"').returncode, 0)
        self.assertNotEqual(self.guard(f'app_source_is_recorded "{self.base}/zip"').returncode, 0)
        # An unrelated repository around the folder says nothing about the app's source.
        self.write(self.main, "nested/Sources/App.swift", "one\n")
        self.assertNotEqual(self.guard(f'app_source_is_recorded "{self.main}/nested"').returncode, 0)

    def test_the_installed_source_stays_recoverable(self):
        self.write(self.other, "Sources/New.swift", "new\n")
        commit = self.snapshot(self.other)
        self.assertEqual(self.guard(f'record_installed_source "{self.other}" {commit}').returncode, 0)
        self.assertEqual(self.git(self.main, "rev-parse", "refs/quotabar/installed"), commit)


class LocalProvidersLinkTests(unittest.TestCase):
    """The owner's provider folder is linked into a checkout that has no link yet."""

    def build(self, *, folder_is_valid=True, existing=None):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        root = Path(temp.name).resolve()
        for path in ("script", "Sources/QuotaBar", "providers", "other"):
            (root / path).mkdir(parents=True)
        for name in ("build_and_run.sh", "installed_source.sh"):
            shutil.copyfile(ROOT / "script" / name, root / "script" / name)
        if folder_is_valid:
            (root / "providers/LocalProviderOverrides.swift").write_text("", encoding="utf-8")
        link = root / "Sources/QuotaBar/LocalProviders"
        if existing:
            link.symlink_to(root / existing)
        profile = root / "build.env"
        profile.write_text(': "${QUOTABAR_LOCAL_PROVIDERS:=1}"\n'
                           f': "${{QUOTABAR_LOCAL_PROVIDERS_DIR:={root}/providers}}"\n', encoding="utf-8")
        # RELEASE=1 without a tag stops the script right after this step, before any build.
        result = subprocess.run(["bash", str(root / "script/build_and_run.sh"), "build"],
                                env={**os.environ, "HOME": str(root), "QUOTABAR_BUILD_PROFILE": str(profile),
                                     "RELEASE": "1"}, capture_output=True, text=True, timeout=30)
        self.assertNotEqual(result.returncode, 0)
        return root, link, result

    def test_links_the_folder_from_the_profile(self):
        root, link, _ = self.build()
        self.assertEqual(Path(os.readlink(link)), root / "providers")

    def test_keeps_an_existing_link(self):
        root, link, _ = self.build(existing="other")
        self.assertEqual(Path(os.readlink(link)), root / "other")

    def test_reports_a_folder_without_overrides(self):
        _, link, result = self.build(folder_is_valid=False)
        self.assertIn("has no LocalProviderOverrides.swift", result.stderr)
        self.assertFalse(link.is_symlink())


if __name__ == "__main__":
    unittest.main()
