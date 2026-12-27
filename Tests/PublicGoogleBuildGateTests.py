"""Actual public packaging-policy checks using only synthetic temporary inputs."""
import json
import os
import shutil
import subprocess
import tarfile
import tempfile
import unittest
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
MESSAGE = "Private Google access is unavailable in this public repository."
SHELL_SCRIPTS = (
    "build-cli-tarball.sh", "build-cli-zip-windows-gnu.sh",
    "build-gui-portable-linux-tarball.sh", "build-gui-portable-macos-tarball.sh",
    "build-gui-portable-zip-windows-gnu.sh", "build-gui-portable-onefile-windows-gnu.sh",
)
PS_SCRIPTS = ("build-cli-windows.ps1", "build-gui-portable-windows.ps1")


def write_plugin(directory, plugin_id):
    directory.mkdir(parents=True, exist_ok=True)
    (directory / "plugin.json").write_text(
        json.dumps({"id": plugin_id, "entry": "plugin.js", "icon": "icon.svg"}), encoding="utf-8"
    )
    (directory / "plugin.js").write_text("// fixture\n", encoding="utf-8")
    (directory / "icon.svg").write_text("<svg/>\n", encoding="utf-8")


def write_public_plugin_fixture(root, public_ids):
    scripts = root / "scripts"
    scripts.mkdir(exist_ok=True)
    shutil.copyfile(ROOT / "windows/scripts/public-plugin-resources.cjs",
                    scripts / "public-plugin-resources.cjs")
    (scripts / "public-plugins.json").write_text(json.dumps(public_ids), encoding="utf-8")
    for plugin_id in public_ids:
        write_plugin(root / "plugins" / plugin_id, plugin_id)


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
    def test_bundler_includes_only_public_resources_and_reuses_current_bundle(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            shutil.copyfile(ROOT / "windows/copy-bundled.cjs", root / "copy-bundled.cjs")
            public_ids = ("cursor", "cursor-nightly", "antigravity", "antigravity-cli")
            write_public_plugin_fixture(root, public_ids)
            for name in ("mock", "antigravity-ide", "gemini-apps", "local-fixture"):
                write_plugin(root / "plugins" / name, name)
            (root / "plugins/cursor/local-settings.json").write_text("{}", encoding="utf-8")
            (root / "plugins/cursor-nightly/plugin.js").write_text("// nightly source\n", encoding="utf-8")
            nightly_source = (root / "plugins/cursor-nightly/plugin.js").read_bytes()
            bundle = root / "src-tauri/resources/bundled_plugins"
            (bundle / "gemini-apps").mkdir(parents=True)
            (bundle / "local-fixture").mkdir()
            for flag in ("0", "1"):
                result = subprocess.run(
                    ["node", str(root / "copy-bundled.cjs")],
                    env={**os.environ, "QUOTABAR_GOOGLE_PRIVATE_ACCESS": flag},
                    capture_output=True, text=True, timeout=10)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual({p.name for p in bundle.iterdir()}, set(public_ids))
                self.assertEqual({p.name for p in (bundle / "cursor").iterdir()},
                                 {"plugin.json", "plugin.js", "icon.svg"})
                self.assertEqual((root / "plugins/cursor-nightly/plugin.js").read_bytes(), nightly_source)
                self.assertIn(b'__OPENUSAGE_PLUGIN_REGISTRATION_ID__ = "cursor-nightly"',
                              (bundle / "cursor-nightly/plugin.js").read_bytes())
                bundled_entry = bundle / "cursor/plugin.js"
                if flag == "0":
                    os.utime(bundled_entry, (1000000000, 1000000000))
                else:
                    self.assertEqual(bundled_entry.stat().st_mtime, 1000000000)
            (root / "scripts/public-plugins.json").write_text(json.dumps([*public_ids, "gemini-apps"]),
                                                            encoding="utf-8")
            result = subprocess.run(["node", str(root / "copy-bundled.cjs")],
                                    capture_output=True, text=True, timeout=10)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("Invalid public plugin ID: gemini-apps", result.stderr)
            self.assertEqual({p.name for p in bundle.iterdir()}, set(public_ids))


@unittest.skipUnless(shutil.which("node"), "Node.js required")
class PublicPortableBundleTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.scripts = self.root / "scripts"
        self.scripts.mkdir()
        for script in SHELL_SCRIPTS + PS_SCRIPTS + ("check-public-plugin-bundle.cjs", "portable-archive.ps1"):
            shutil.copyfile(ROOT / "windows/scripts" / script, self.scripts / script)
        write_public_plugin_fixture(self.root, ("antigravity", "antigravity-cli", "codex"))
        (self.root / "package.json").write_text('{"version":"0.1.0"}', encoding="utf-8")
        self.resources = self.root / "src-tauri/resources"
        self.bundle = self.resources / "bundled_plugins"
        self.app = self.root / "target/release/bundle/macos/QuotaBar.app"
        self.app_bundle = self.app / "Contents/Resources/resources/bundled_plugins"
        for bundle in (self.bundle, self.app_bundle):
            shutil.copytree(self.root / "plugins", bundle)
            write_plugin(bundle / "gemini-apps", "gemini-apps")
        (self.root / "plugins/antigravity/README.md").write_text("source-only documentation", encoding="utf-8")
        (self.resources / "WINDOWS-PORTABLE.txt").write_text("fixture", encoding="utf-8")
        (self.resources / "local-fixture.json").write_text("{}", encoding="utf-8")
        icons = self.root / "src-tauri/icons"
        icons.mkdir(parents=True)
        (icons / "tray-icon.png").write_bytes(b"fixture icon")
        (icons / "local-fixture.png").write_bytes(b"local icon")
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
        (bin_dir / "cargo.cmd").write_text("@exit /b 0\n", encoding="utf-8")
        self.env = {**os.environ, "PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}",
                    "PROCESSOR_ARCHITECTURE": "AMD64", "QUOTABAR_SKIP_TAURI_BUILD": "1",
                    "HOME": str(self.root), "TEMP": str(self.root), "TMPDIR": str(self.root)}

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

    def test_portable_gui_archives_include_only_runtime_resources(self):
        shutil.rmtree(self.bundle / "gemini-apps")
        for script, archive, reader in (
            ("build-gui-portable-linux-tarball.sh", "quotabar_0.1.0_linux_amd64.tar.gz", tarfile.open),
            ("build-gui-portable-zip-windows-gnu.sh", "quotabar_0.1.0_windows_amd64.zip", zipfile.ZipFile),
        ):
            with self.subTest(script=script):
                result = subprocess.run(["bash", str(self.scripts / script)], env=self.env,
                                        cwd=self.root, capture_output=True, text=True, timeout=15)
                self.assertEqual(result.returncode, 0, result.stderr)
                with reader(self.root / archive) as packaged:
                    members = packaged.getnames() if isinstance(packaged, tarfile.TarFile) else packaged.namelist()
                    names = {name.removeprefix("./") for name in members}
                self.assertIn("resources/bundled_plugins/codex/plugin.js", names)
                self.assertIn("icons/tray-icon.png", names)
                self.assertFalse(any("local-fixture" in name for name in names))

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

    def powershell_bundle(self, script, *, compression_failure=False):
        path = self.scripts / script
        env = {**self.env, "QUOTABAR_TEST_PACKAGER": str(path)}
        command = ["pwsh", "-NoProfile", "-NonInteractive"]
        if compression_failure:
            command += ["-Command", """
                function Compress-Archive {
                    param($LiteralPath, $DestinationPath)
                    [IO.File]::WriteAllText($DestinationPath, 'partial zip')
                    throw 'synthetic compression failure'
                }
                & $env:QUOTABAR_TEST_PACKAGER
            """]
        else:
            command += ["-File", str(path)]
        return subprocess.run(command, env=env, cwd=self.root, capture_output=True, text=True, timeout=25)

    @unittest.skipUnless(shutil.which("pwsh"), "PowerShell needed")
    def test_powershell_archives_include_only_runtime_resources(self):
        shutil.rmtree(self.bundle / "gemini-apps")
        for script, archive, required_path in (
            (PS_SCRIPTS[0], "quotabar-cli_0.1.0_windows_amd64.zip", "quotabar-cli.exe"),
            (PS_SCRIPTS[1], "quotabar_0.1.0_windows_amd64.zip", "icons/tray-icon.png"),
        ):
            with self.subTest(script=script):
                output = self.root / archive
                output.write_bytes(b"previous package")
                result = self.powershell_bundle(script)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                with zipfile.ZipFile(output) as packaged:
                    names = {name.replace("\\", "/") for name in packaged.namelist()}
                self.assertIn("resources/bundled_plugins/codex/plugin.js", names)
                self.assertIn(required_path, names)
                self.assertFalse(any("local-fixture" in name for name in names))
                self.assertEqual(list(self.root.glob("quotabar-*-portable-*")), [])
                self.assertEqual(list(self.root.glob("quotabar-cli-stage-*")), [])

    @unittest.skipUnless(shutil.which("pwsh"), "PowerShell needed")
    def test_powershell_gui_aborts_when_launcher_build_fails(self):
        shutil.rmtree(self.bundle / "gemini-apps")
        cargo = self.root / "fake-bin/cargo"
        cargo.write_text("#!/bin/sh\nexit 7\n", encoding="utf-8")
        cargo.with_suffix(".cmd").write_text("@exit /b 7\n", encoding="utf-8")
        result = self.powershell_bundle(PS_SCRIPTS[1])
        self.assertEqual(result.returncode, 7, result.stdout + result.stderr)
        self.assertFalse((self.root / "quotabar_0.1.0_windows_amd64.zip").exists())
        self.assertEqual(list(self.root.glob("quotabar-gui-portable-*")), [])

    @unittest.skipUnless(shutil.which("pwsh"), "PowerShell needed")
    def test_powershell_packagers_keep_existing_archive_on_compression_failure(self):
        shutil.rmtree(self.bundle / "gemini-apps")
        for script, archive, stage in (
            (PS_SCRIPTS[0], "quotabar-cli_0.1.0_windows_amd64.zip", "quotabar-cli-stage-*"),
            (PS_SCRIPTS[1], "quotabar_0.1.0_windows_amd64.zip", "quotabar-gui-portable-*"),
        ):
            with self.subTest(script=script):
                output = self.root / archive
                output.write_bytes(b"previous package")
                result = self.powershell_bundle(script, compression_failure=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("synthetic compression failure", result.stderr)
                self.assertEqual(output.read_bytes(), b"previous package")
                self.assertEqual(list(self.root.glob(stage)), [])
                self.assertEqual(list(self.root.glob(f".{archive}.*")), [])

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
        self.assertIn(b"icons/tray-icon.png", data)
        self.assertNotIn(b"gemini-apps", data)
        self.assertNotIn(b"local-fixture", data)

    def test_staged_plugins_must_match_this_checkout(self):
        shutil.rmtree(self.bundle / "gemini-apps")
        shutil.rmtree(self.app_bundle / "gemini-apps")
        command = ["node", str(self.scripts/"check-public-plugin-bundle.cjs"), str(self.bundle)]
        for name in ("antigravity", "antigravity-cli", "codex"):
            f = self.bundle / name / "plugin.js"
            original = f.read_bytes()
            f.write_text("// stale fixture, not current source", encoding="utf-8")
            failed = subprocess.run(command, env=self.env, capture_output=True, text=True, timeout=10)
            self.assertNotEqual(failed.returncode, 0)
            self.assertIn("Stale public plugin resource", failed.stderr)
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
        self.assertIn("Stale public plugin resource", failed.stderr)

    def test_validator_rejects_unlisted_plugins_and_loose_files(self):
        shutil.rmtree(self.bundle / "gemini-apps")
        command = ["node", str(self.scripts/"check-public-plugin-bundle.cjs"), str(self.bundle)]
        result = subprocess.run(command, env=self.env, capture_output=True, text=True, timeout=10)
        self.assertEqual(result.returncode, 0, result.stderr)
        for name, plugin_id in (("renamed", "gemini-apps"), ("local-fixture", "local-fixture")):
            with self.subTest(name=name):
                write_plugin(self.bundle / name, plugin_id)
                result = subprocess.run(command, env=self.env, capture_output=True, text=True, timeout=10)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("Unexpected bundled plugin resource", result.stderr)
                shutil.rmtree(self.bundle / name)
        (self.bundle / "codex/local-settings.json").write_text("{}", encoding="utf-8")
        result = subprocess.run(command, env=self.env, capture_output=True, text=True, timeout=10)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Unexpected bundled plugin resource", result.stderr)
