import base64
import importlib.util
import json
import os
import plistlib
import subprocess
import tempfile
import zipfile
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


class InstallerTransactionTests(unittest.TestCase):
    """Exercise the actual installer control flow with synthetic macOS tools.

    OpenSSL verifies the signed fixture, but app launch, code signing checks
    and macOS utilities are simulated; the native tests below are still needed.
    No real app is installed and no network request is made.
    """
    def setUp(self):
        holder = tempfile.TemporaryDirectory()
        self.addCleanup(holder.cleanup)
        self.folder = Path(holder.name)
        self.apps = self.folder / "Applications"
        self.dest = self.apps / "QuotaBar.app"
        for name in ("Applications", "bin", "fixture", "tmp"):
            (self.folder / name).mkdir()
        self.key, public = make_key(self.folder)
        source = (ROOT / "script/install.sh").read_text()
        source = source.replace('PUBLIC_KEY=""', f'PUBLIC_KEY="{public}"', 1)

        def tool(name, contents, absolute=True):
            nonlocal source
            path = self.folder / "bin" / name
            path.write_text(contents)
            path.chmod(0o755)
            if absolute:
                source = source.replace("/usr/bin/" + name + " ", str(path) + " ")

        tool("uname", "#!/bin/bash\necho Darwin\n", absolute=False)
        tool("curl", FAKE_CURL, absolute=False)
        tool("plutil", """#!/usr/bin/env python3
import json, plistlib, sys
try:
    raw = open(sys.argv[-1], 'rb').read()
    try:
        info = plistlib.loads(raw)
    except Exception:
        info = json.loads(raw)
    print(info[sys.argv[2]])
except Exception:
    sys.exit(1)
""")
        tool("sw_vers", "#!/bin/bash\necho 26.0\n")
        tool("base64", """#!/usr/bin/env python3
import base64, sys
sys.stdout.buffer.write(base64.b64decode(sys.stdin.buffer.read()))
""")
        tool("ditto", """#!/usr/bin/env python3
import sys, zipfile
with zipfile.ZipFile(sys.argv[-2]) as archive:
    archive.extractall(sys.argv[-1])
""")
        tool("codesign", "#!/bin/bash\nexit 0\n")
        tool("pgrep", "#!/bin/bash\nexit 1\n")
        tool("open", """#!/bin/bash
case "${OPEN_RESULT:-success}" in
  terminate) kill -TERM "$PPID"; exit 1 ;;
  kill) kill -KILL "$PPID"; exit 1 ;;
  failure) exit 1 ;;
esac
""")
        tool("trash", "#!/bin/bash\nrm -rf -- \"$1\"\n")
        tool("mv", """#!/bin/bash
case "$1" in
  */prepared.app) [[ "${FAIL_REPLACEMENT:-0}" == 1 ]] && exit 1 ;;
  */previous.app) [[ "${FAIL_RECOVERY:-0}" == 1 ]] && exit 1 ;;
esac
exec /bin/mv "$@"
""", absolute=False)
        self.script = self.folder / "install.sh"
        self.script.write_text(source)

    @staticmethod
    def info(version):
        return {"CFBundleIdentifier": "com.tverma101.quotabar",
                "CFBundleShortVersionString": version, "QuotaBarUpdatePublicKey": "key"}

    def installed(self, version):
        (self.dest / "Contents").mkdir(parents=True)
        (self.dest / "Contents/Info.plist").write_bytes(plistlib.dumps(self.info(version)))

    def offer(self, version):
        archive = self.folder / "fixture/app.zip"
        with zipfile.ZipFile(archive, "w") as output:
            output.writestr("QuotaBar.app/Contents/Info.plist", plistlib.dumps(self.info(version)))
        macos_update.sign(archive, self.key)
        feed = macos_update.build_feed(version, Path(f"{archive}.sig").read_text().strip(),
                                        "a" * 40, "b" * 40, "2026-01-01T00:00:00Z")
        (self.folder / "fixture/latest.json").write_text(json.dumps(feed))

    def install(self, **env):
        return subprocess.run(["/bin/bash", str(self.script)], capture_output=True, text=True, env={
            "PATH": f"{self.folder}/bin:/usr/bin:/bin:/usr/sbin:/sbin", "HOME": os.environ["HOME"],
            "TMPDIR": str(self.folder / "tmp"), "FIXTURE": str(self.folder / "fixture"),
            "QUOTABAR_INSTALL_DIR": str(self.apps), **env}, timeout=10)

    def version(self, path):
        plist = path / "Contents/Info.plist"
        return plistlib.loads(plist.read_bytes())["CFBundleShortVersionString"] if plist.exists() else None

    def previous_copies(self):
        return list(self.apps.glob(".quotabar-install.*/previous.app"))

    def test_refuses_matching_signed_older_feed_for_public_install(self):
        self.installed("1.1.0")
        for offered in ("1.0.0", "1.1.0-beta.10"):
            self.offer(offered)
            result = self.install()
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("older than the installed version", result.stderr)
            self.assertEqual(self.version(self.dest), "1.1.0")
        self.offer("1.1.0")
        self.assertEqual(self.install().returncode, 0, "same-version repair remains allowed")

    def test_beta_order_and_successful_update(self):
        self.installed("1.0.0-beta.9")
        self.offer("1.0.0-beta.10")
        self.assertEqual(self.install().returncode, 0)
        self.assertEqual(self.version(self.dest), "1.0.0-beta.10")
        self.assertEqual(self.previous_copies(), [])
        self.assertFalse((self.apps / ".quotabar-install.lock").exists())

    def test_open_failure_restores_previous_app(self):
        self.installed("1.0.0")
        self.offer("1.1.0")
        result = self.install(OPEN_RESULT="failure")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("previous copy was restored", result.stderr)
        self.assertEqual(self.version(self.dest), "1.0.0")

    def test_termination_restores_previous_app(self):
        self.installed("1.0.0")
        self.offer("1.1.0")
        result = self.install(OPEN_RESULT="terminate")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.version(self.dest), "1.0.0")

    def test_failed_replacement_restores_previous_app(self):
        self.installed("1.0.0")
        self.offer("1.1.0")
        result = self.install(FAIL_REPLACEMENT="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.version(self.dest), "1.0.0")

    def test_unrecoverable_failure_keeps_previous_bundle(self):
        self.installed("1.0.0")
        self.offer("1.1.0")
        result = self.install(OPEN_RESULT="failure", FAIL_RECOVERY="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("previous copy is in", result.stderr)
        prior = self.previous_copies()
        self.assertEqual(len(prior), 1)
        self.assertEqual(self.version(prior[0]), "1.0.0")

    def test_uncatchable_kill_keeps_previous_bundle_and_blocks_another_install(self):
        self.installed("1.0.0")
        self.offer("1.1.0")
        self.assertNotEqual(self.install(OPEN_RESULT="kill").returncode, 0)
        prior = self.previous_copies()
        self.assertEqual(len(prior), 1)
        self.assertEqual(self.version(prior[0]), "1.0.0")
        self.assertIn("another install", self.install().stderr)
        self.assertEqual(self.version(prior[0]), "1.0.0")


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

    def test_older_public_archive_and_failed_open_keep_installed_version(self):
        self.make_app(self.apps / "QuotaBar.app", "1.1.0")
        self.offer("1.0.0")
        self.assertIn("older than the installed version", self.install().stderr)
        self.assertEqual(self.installed_version(), "1.1.0")
        self.offer("1.2.0")
        # Use real macOS archive/signature tools, but never launch an app.
        self.script.write_text(self.script.read_text().replace("/usr/bin/open -g ", "/usr/bin/false "))
        result = self.install(QUOTABAR_NO_OPEN="0")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("previous copy was restored", result.stderr)
        self.assertEqual(self.installed_version(), "1.1.0")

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
