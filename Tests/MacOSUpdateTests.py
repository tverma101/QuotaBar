import base64
import importlib.util
import json
import os
import plistlib
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location("macos_update", ROOT / "script/macos_update.py")
macos_update = importlib.util.module_from_spec(spec)
spec.loader.exec_module(macos_update)

FAKE_CURL = """#!/bin/bash
while [ $# -gt 0 ]; do
  case "$1" in -o) out="$2"; shift ;; https://*) url="$1" ;; esac
  shift
done
case "$url" in *latest.json) cp "$FIXTURE/latest.json" "$out" ;; *) cp "$FIXTURE/app.zip" "$out" ;; esac
"""


def run(*args, **kwargs):
    return subprocess.run([str(arg) for arg in args], check=True, capture_output=True, text=True, **kwargs)


def make_key(folder):
    key = Path(folder, "key.pem")
    run("openssl", "ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", key)
    der = subprocess.run(["openssl", "ec", "-in", key, "-pubout", "-outform", "DER"], check=True, capture_output=True)
    return key, base64.b64encode(der.stdout).decode()


class VersionTests(unittest.TestCase):
    def test_only_newer_versions_are_offered(self):
        with tempfile.TemporaryDirectory() as folder:
            feed = Path(folder, "latest.json")
            macos_update.check_version("0.7.10-beta.7", feed)
            feed.write_text(json.dumps({"version": "0.7.10-beta.7"}))
            for newer in ("0.7.10-beta.10", "0.7.10", "0.8.0-beta.1"):
                macos_update.check_version(newer, feed)
            for refused in ("0.7.10-beta.7", "0.7.9", "0.7.10-beta.07", "v0.7.11", "0.7.11-rc.1"):
                with self.assertRaises(macos_update.UpdateError):
                    macos_update.check_version(refused, feed)


class PublishTests(unittest.TestCase):
    def test_pushes_a_verified_archive_and_the_feed_together(self):
        with tempfile.TemporaryDirectory() as folder:
            key, public = make_key(folder)
            origin, checkout = Path(folder, "origin.git"), Path(folder, "feed")
            run("git", "init", "-q", "--bare", origin)
            run("git", "init", "-q", "-b", "update-feed", checkout)
            run("git", "-C", checkout, "remote", "add", "origin", origin)
            archive = Path(folder, "app.zip")
            archive.write_bytes(b"signed app")
            macos_update.sign(archive, key)
            macos_update.publish("1.0.0-beta.1", archive, checkout, "a" * 40, public)
            feed = json.loads(run("git", "-C", origin, "show", "update-feed:macos/latest.json").stdout)
            commit = feed["url"].split("/")[5]
            stored = run("git", "-C", origin, "show", f"{commit}:{macos_update.ARCHIVE_PATH}").stdout
            self.assertEqual(stored, "signed app")
            before = run("git", "-C", origin, "rev-parse", "update-feed").stdout
            archive.write_bytes(b"changed app")
            with self.assertRaises(macos_update.UpdateError):
                macos_update.publish("1.0.0-beta.2", archive, checkout, "a" * 40, public)
            self.assertEqual(run("git", "-C", origin, "rev-parse", "update-feed").stdout, before)


@unittest.skipUnless(os.uname().sysname == "Darwin", "the installer needs macOS tools")
class InstallerTests(unittest.TestCase):
    def setUp(self):
        holder = tempfile.TemporaryDirectory()
        self.addCleanup(holder.cleanup)
        self.folder = Path(holder.name)
        self.apps = self.folder / "Applications"
        for name in ("Applications", "bin", "fixture", "tmp"):
            (self.folder / name).mkdir()
        curl = self.folder / "bin/curl"
        curl.write_text(FAKE_CURL)
        curl.chmod(0o755)
        self.key, public = make_key(self.folder)
        source = (ROOT / "script/install.sh").read_text()
        line = next(line for line in source.splitlines() if line.startswith("PUBLIC_KEY="))
        self.script = self.folder / "install.sh"
        self.script.write_text(source.replace(line, f'PUBLIC_KEY="{public}"', 1))

    def make_app(self, path, version, public=True):
        binary = path / "Contents/MacOS/QuotaBar"
        binary.parent.mkdir(parents=True)
        binary.write_text("#!/bin/sh\n")
        binary.chmod(0o755)
        info = {"CFBundleIdentifier": "com.tverma101.quotabar", "CFBundleShortVersionString": version,
                "CFBundleExecutable": "QuotaBar", "CFBundlePackageType": "APPL"}
        if public:
            info["QuotaBarUpdatePublicKey"] = "key"
        (path / "Contents/Info.plist").write_bytes(plistlib.dumps(info))
        run("codesign", "--force", "--sign", "-", path)

    def offer(self, version, packaged=None, **changes):
        app = self.folder / f"build-{version}/QuotaBar.app"
        self.make_app(app, packaged or version)
        archive = self.folder / "fixture/app.zip"
        run("ditto", "-c", "-k", "--keepParent", app, archive)
        macos_update.sign(archive, self.key)
        signature = Path(f"{archive}.sig").read_text().strip()
        feed = macos_update.build_feed(version, signature, "a" * 40, "b" * 40, "2026-01-01T00:00:00Z")
        (self.folder / "fixture/latest.json").write_text(json.dumps(feed | changes))

    def install(self, **env):
        return subprocess.run(["/bin/bash", str(self.script)], capture_output=True, text=True, env={
            "PATH": f"{self.folder}/bin:/usr/bin:/bin:/usr/sbin:/sbin", "HOME": os.environ["HOME"],
            "TMPDIR": str(self.folder / "tmp"), "FIXTURE": str(self.folder / "fixture"),
            "QUOTABAR_INSTALL_DIR": str(self.apps), "QUOTABAR_NO_OPEN": "1", **env})

    def installed_version(self):
        plist = self.apps / "QuotaBar.app/Contents/Info.plist"
        return plistlib.loads(plist.read_bytes())["CFBundleShortVersionString"] if plist.exists() else None

    def test_installs_and_then_updates(self):
        for version in ("1.0.0", "1.1.0"):
            self.offer(version)
            result = self.install()
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(self.installed_version(), version)
        self.assertEqual(list((self.folder / "tmp").iterdir()), [], "nothing is left behind")

    def test_refuses_downloads_it_cannot_trust(self):
        self.offer("1.0.0")
        with open(self.folder / "fixture/app.zip", "ab") as archive:
            archive.write(b"x")
        self.assertIn("signature is not valid", self.install().stderr)
        self.offer("1.0.1", url="https://example.com/app.zip")
        self.assertIn("not QuotaBar's", self.install().stderr)
        self.offer("1.0.2", packaged="0.9.0")
        self.assertIn("different version", self.install().stderr)
        self.offer("1.0.3", minimum_system_version="99.0")
        self.assertIn("needs macOS 99.0", self.install().stderr)
        self.assertIsNone(self.installed_version())

    def test_keeps_a_source_build_unless_told_otherwise(self):
        self.make_app(self.apps / "QuotaBar.app", "0.7.0", public=False)
        self.offer("1.0.0")
        self.assertIn("built from source", self.install().stderr)
        self.assertEqual(self.installed_version(), "0.7.0")
        self.assertEqual(self.install(QUOTABAR_REPLACE_SOURCE_BUILD="1").returncode, 0)
        self.assertEqual(self.installed_version(), "1.0.0")


if __name__ == "__main__":
    unittest.main()
