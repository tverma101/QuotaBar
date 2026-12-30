"""Actual public packaging-policy checks using only synthetic temporary inputs."""
import json
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
MESSAGE = "Private Google access is unavailable in this public repository."
SHELL_SCRIPTS = (
    "build-cli-tarball.sh", "build-cli-zip-windows-gnu.sh",
    "build-gui-portable-linux-tarball.sh", "build-gui-portable-macos-tarball.sh",
    "build-gui-portable-zip-windows-gnu.sh", "build-gui-portable-onefile-windows-gnu.sh",
)
PS_SCRIPTS = ("build-cli-windows.ps1", "build-gui-portable-windows.ps1")


class PublicGoogleBuildGateTests(unittest.TestCase):
    def test_real_build_entrypoints_reject_legacy_flag_before_building(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            scripts = root / "script"
            scripts.mkdir()
            for name in ("build_and_run.sh", "build_rust_core.sh"):
                shutil.copyfile(ROOT / "script" / name, scripts / name)
            for release in ("0", "1"):
                for script in scripts.iterdir():
                    with self.subTest(release=release, script=script.name):
                        result = subprocess.run(
                            ["bash", str(script), "build"],
                            env={**os.environ, "HOME": directory,
                                 "QUOTABAR_BUILD_PROFILE": str(root / "missing.env"),
                                 "RELEASE": release, "QUOTABAR_GOOGLE_PRIVATE_ACCESS": "1"},
                            capture_output=True, text=True, timeout=10,
                        )
                        self.assertNotEqual(result.returncode, 0)
                        self.assertIn(MESSAGE, result.stderr)
                        self.assertFalse((root / "dist").exists())

    def test_profile_cannot_reenable_private_access(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            scripts = root / "script"
            scripts.mkdir()
            script = scripts / "build_and_run.sh"
            shutil.copyfile(ROOT / "script" / script.name, script)
            profile = root / "build.env"
            profile.write_text("QUOTABAR_GOOGLE_PRIVATE_ACCESS=1\n", encoding="utf-8")
            env = {**os.environ, "HOME": directory, "QUOTABAR_BUILD_PROFILE": str(profile), "RELEASE": "0"}
            env.pop("QUOTABAR_GOOGLE_PRIVATE_ACCESS", None)
            result = subprocess.run(["bash", str(script), "build"], env=env,
                                    capture_output=True, text=True, timeout=10)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(MESSAGE, result.stderr)
            self.assertFalse((root / "dist").exists())

    @unittest.skipUnless(shutil.which("node"), "Node.js required")
    def test_bundler_excludes_restricted_resources_even_with_legacy_flag(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            shutil.copyfile(ROOT / "windows/copy-bundled.cjs", root / "copy-bundled.cjs")
            for name in ("mock", "cursor", "cursor-nightly", "antigravity", "antigravity-cli", "antigravity-ide", "gemini-apps"):
                folder = root / "plugins" / name
                folder.mkdir(parents=True)
                (folder / "plugin.js").write_text("// fixture\n", encoding="utf-8")
            bundle = root / "src-tauri/resources/bundled_plugins"
            (bundle / "gemini-apps").mkdir(parents=True)
            for flag in ("0", "1"):
                result = subprocess.run(
                    ["node", str(root / "copy-bundled.cjs")],
                    env={**os.environ, "QUOTABAR_GOOGLE_PRIVATE_ACCESS": flag},
                    capture_output=True, text=True, timeout=10)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual({p.name for p in bundle.iterdir()},
                                 {"cursor", "cursor-nightly", "antigravity", "antigravity-cli"})


@unittest.skipUnless(shutil.which("node"), "Node.js required")
class PublicPortableBundleTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.scripts = self.root / "scripts"
        self.scripts.mkdir()
        for script in SHELL_SCRIPTS + PS_SCRIPTS + ("check-public-plugin-bundle.cjs",):
            shutil.copyfile(ROOT / "windows/scripts" / script, self.scripts / script)
        (self.root / "package.json").write_text('{"version":"0.1.0"}', encoding="utf-8")
        self.resources = self.root / "src-tauri/resources"
        self.bundle = self.resources / "bundled_plugins"
        self.app = self.root / "target/release/bundle/macos/QuotaBar.app"
        self.app_bundle = self.app / "Contents/Resources/resources/bundled_plugins"
        for bundle in (self.bundle, self.app_bundle, self.root / "plugins"):
            self.plugin(bundle, "antigravity", "antigravity")
            self.plugin(bundle, "antigravity-cli", "antigravity-cli")
        for bundle in (self.bundle, self.app_bundle):
            self.plugin(bundle, "gemini-apps", "gemini-apps")
        (self.root / "plugins/antigravity/README.md").write_text("source-only documentation", encoding="utf-8")
        (self.resources / "WINDOWS-PORTABLE.txt").write_text("fixture", encoding="utf-8")
        (self.root / "src-tauri/icons").mkdir(parents=True)
        for target in ("target/release", "target/x86_64-pc-windows-gnu/release"):
            (self.root / target).mkdir(parents=True, exist_ok=True)
            for name in ("quotabar", "quotabar-cli", "quotabar.exe", "quotabar-cli.exe",
                         "quotabar-win-launcher.exe", "WebView2Loader.dll"):
                f = self.root / target / name
                f.write_text("synthetic binary; never executed", encoding="utf-8")
                f.chmod(0o700)
        bin_dir = self.root / "fake-bin"
        bin_dir.mkdir()
        for name, body in {
            "rustc": "printf 'host: x86_64-unknown-linux-gnu\\n'\n",
            "rustup": "printf 'x86_64-pc-windows-gnu\\n'\n",
            "x86_64-w64-mingw32-gcc": "exit 0\n",
            "cargo": "exit 0\n", "bun": "exit 0\n",
            "uname": 'case "$1" in -s) echo Darwin;; -m) echo x86_64;; esac\n',
        }.items():
            f = bin_dir / name
            f.write_text("#!/bin/sh\n"+body, encoding="utf-8")
            f.chmod(0o755)
        self.env = {**os.environ, "PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}",
                    "PROCESSOR_ARCHITECTURE": "AMD64", "QUOTABAR_SKIP_TAURI_BUILD": "1",
                    "HOME": str(self.root), "TEMP": str(self.root), "TMPDIR": str(self.root)}

    @staticmethod
    def plugin(bundle, name, plugin_id):
        directory = bundle / name
        directory.mkdir(parents=True, exist_ok=True)
        (directory / "plugin.json").write_text(json.dumps({"id": plugin_id}), encoding="utf-8")
        (directory / "plugin.js").write_text("// fixture\n", encoding="utf-8")

    def assert_rejected(self, command):
        result = subprocess.run(command, env=self.env, cwd=self.root, capture_output=True, text=True, timeout=15)
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("Public plugin bundle check failed", result.stdout + result.stderr)
        self.assertTrue((self.bundle / "gemini-apps/plugin.json").exists())
        self.assertTrue((self.app_bundle / "gemini-apps/plugin.json").exists())
        self.assertEqual(list(self.root.glob("*.tar.gz"))+list(self.root.glob("*.zip")), [])

    def test_shell_staging_paths_reject_stale_resources(self):
        for script in SHELL_SCRIPTS:
            with self.subTest(script=script):
                self.assert_rejected(["bash", str(self.scripts / script)])

    def test_powershell_staging_calls_shared_guard_before_copy(self):
        for script in PS_SCRIPTS:
            text = (self.scripts / script).read_text(encoding="utf-8")
            self.assertLess(text.index("check-public-plugin-bundle.cjs"), text.index("Copy-Item"))
            self.assertIn("if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }", text)

    @unittest.skipUnless(shutil.which("pwsh"), "PowerShell needed")
    def test_actual_powershell_staging_rejects_resources(self):
        for script in PS_SCRIPTS:
            with self.subTest(script=script):
                self.assert_rejected(["pwsh", "-NoProfile", "-File", str(self.scripts / script)])

    @unittest.skipUnless(shutil.which("rustc"), "Rust compiler needed")
    def test_direct_onefile_payload_writer_rejects_resources(self):
        helper = self.root / "payload-writer"
        result = subprocess.run(
            [shutil.which("rustc"), "--edition", "2021",
             str(ROOT / "windows/crates/quotabar-win-launcher/build.rs"), "-o", str(helper)],
            capture_output=True, text=True, timeout=60)
        self.assertEqual(result.returncode, 0, result.stderr)
        manifest = self.root / "crates/quotabar-win-launcher"
        manifest.mkdir(parents=True)
        out = self.root / "out"
        out.mkdir()
        env = {**self.env, "CARGO_MANIFEST_DIR": str(manifest), "TARGET": "x86_64-pc-windows-gnu",
               "PROFILE": "release", "OUT_DIR": str(out), "QUOTABAR_ONEFILE": "1"}
        failed = subprocess.run([str(helper)], env=env, capture_output=True, text=True, timeout=10)
        self.assertNotEqual(failed.returncode, 0)
        self.assertIn("Public plugin bundle check failed", failed.stderr)
        self.assertFalse((out / "payload.bin").exists())
        self.assertTrue((self.bundle / "gemini-apps/plugin.json").exists())
        shutil.rmtree(self.bundle / "gemini-apps")
        succeeded = subprocess.run([str(helper)], env=env, capture_output=True, text=True, timeout=10)
        self.assertEqual(succeeded.returncode, 0, succeeded.stderr)
        data = (out / "payload.bin").read_bytes()
        self.assertIn(b"resources/bundled_plugins/antigravity/plugin.json", data)
        self.assertNotIn(b"gemini-apps", data)

    def test_staged_allowed_google_plugins_must_match_this_checkout(self):
        shutil.rmtree(self.bundle / "gemini-apps")
        shutil.rmtree(self.app_bundle / "gemini-apps")
        command = ["node", str(self.scripts/"check-public-plugin-bundle.cjs"), str(self.bundle)]
        for name in ("antigravity", "antigravity-cli"):
            f = self.bundle / name / "plugin.js"
            original = f.read_bytes()
            f.write_text("// stale fixture, not current source", encoding="utf-8")
            failed = subprocess.run(command, env=self.env, capture_output=True, text=True, timeout=10)
            self.assertNotEqual(failed.returncode, 0)
            self.assertIn("Stale allowed Google plugin resources", failed.stderr)
            self.assertEqual(f.read_text(encoding="utf-8"), "// stale fixture, not current source")
            f.write_bytes(original)
        succeeded = subprocess.run(command, env=self.env, capture_output=True, text=True, timeout=10)
        self.assertEqual(succeeded.returncode, 0, succeeded.stderr)
        f = self.app_bundle / "antigravity/plugin.js"
        f.write_text("// stale app fixture", encoding="utf-8")
        failed = subprocess.run(
            ["node", str(self.scripts/"check-public-plugin-bundle.cjs"), "--app", str(self.app)],
            env=self.env, capture_output=True, text=True, timeout=10)
        self.assertNotEqual(failed.returncode, 0)
        self.assertIn("Stale allowed Google plugin resources", failed.stderr)

    def test_validator_accepts_public_bundle_and_rejects_renamed_manifest(self):
        shutil.rmtree(self.bundle / "gemini-apps")
        command = ["node", str(self.scripts/"check-public-plugin-bundle.cjs"), str(self.bundle)]
        result = subprocess.run(command, env=self.env, capture_output=True, text=True, timeout=10)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.plugin(self.bundle, "renamed", "gemini-apps")
        result = subprocess.run(command, env=self.env, capture_output=True, text=True, timeout=10)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("restricted plugin manifest", result.stderr)
