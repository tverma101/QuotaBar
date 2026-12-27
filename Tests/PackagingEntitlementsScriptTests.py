"""Synthetic plist/shell fixtures; never reads real profiles, keys or signing identities."""
import datetime
import os
import plistlib
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from copy import deepcopy

ROOT = Path(__file__).resolve().parents[1]
TEAM = "TESTTEAM01"
PREFIX = "TESTPREFIX"
BUNDLE = "com.example.fixture"
CONTAINER = f"iCloud.{BUNDLE}"

# Run the exact shell renderer with only the macOS-specific tools substituted in
# its temporary copy. Mock PlistBuddy's typed XML and plain text Print semantics.
MOCK = r'''#!/usr/bin/env python3
import datetime, pathlib, plistlib, re, shlex, sys
import xml.etree.ElementTree as ET
tool = pathlib.Path(sys.argv[0]).name
args = sys.argv[1:]
if tool == "security":
    sys.stdout.buffer.write(pathlib.Path(args[-1]).read_bytes())
elif tool == "plutil":
    obj = plistlib.loads(pathlib.Path(args[-1]).read_bytes())
    if args[0] == "-extract":
        print(obj["ExpirationDate"].strftime("%Y-%m-%dT%H:%M:%SZ"))
elif tool == "date":
    if "-j" in args:
        print(int(datetime.datetime.strptime(args[-2], "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=datetime.timezone.utc).timestamp()))
    else:
        print(1700000000)
elif tool == "xmllint":
    assert args[:2] == ["--nonet", "--xpath"]
    expr = args[2]
    value = ET.fromstring(sys.stdin.buffer.read())[0]
    if expr == "name(/plist/*[1])":
        print(value.tag)
    else:
        scalar = re.fullmatch(r"boolean\(/plist/string\[\.='([A-Za-z0-9.*-]+)'\]\)", expr)
        array = re.fullmatch(r"boolean\(/plist/array\[not\(\*\[not\(self::string\)\]\)\]/string\[\.='([A-Za-z0-9.*-]+)'\]\)", expr)
        if scalar:
            result = value.tag == "string" and value.text == scalar[1]
        elif array:
            result = (value.tag == "array" and all(child.tag == "string" for child in value)
                      and any(child.text == array[1] for child in value))
        else:
            sys.exit(1)
        print("true" if result else "false")
elif tool == "PlistBuddy":
    xml = args[0] == "-x"
    if xml: args = args[1:]
    file = pathlib.Path(args[-1])
    obj = plistlib.loads(file.read_bytes())
    for command in args[1:-1:2]:
        operation, path, *parts = shlex.split(command)
        keys = path.lstrip(":").split(":")
        cur = obj
        try:
            for key in keys[:-1]:
                cur = cur[int(key)] if isinstance(cur, list) else cur[key]
            key = int(keys[-1]) if isinstance(cur, list) else keys[-1]
            if operation == "Print":
                value = cur[key]
                if xml: sys.stdout.buffer.write(plistlib.dumps(value))
                else: print(str(value).lower() if isinstance(value, bool) else value)
            elif operation == "Set":
                if isinstance(cur, dict) and key not in cur: sys.exit(1)
                cur[key] = parts[0]
            elif operation == "Add":
                value = [] if parts[0] == "array" else parts[1]
                if isinstance(cur, list):
                    if key != len(cur): sys.exit(1)
                    cur.append(value)
                else:
                    if key in cur: sys.exit(1)
                    cur[key] = value
            else:
                sys.exit(1)
        except (KeyError, IndexError):
            sys.exit(1)
    file.write_bytes(plistlib.dumps(obj))
else:
    sys.exit(1)
'''


class PackagingEntitlementsScriptTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.dir = Path(self.temp.name)
        script = (ROOT / "script/render_icloud_entitlements.sh").read_text()
        for system in ("/usr/bin/security", "/usr/libexec/PlistBuddy", "/usr/bin/plutil", "/bin/date", "/usr/bin/xmllint"):
            replacement = self.dir / Path(system).name
            replacement.write_text(MOCK)
            replacement.chmod(0o700)
            script = script.replace(system, str(replacement))
        self.renderer = self.dir / "render.sh"
        self.renderer.write_text(script)
        self.profile = self.dir / "fixture.plist"
        self.out = self.dir / "out.plist"
        self.fixture = {
            "TeamIdentifier": [TEAM],
            "ExpirationDate": datetime.datetime(2035, 1, 1),
            "Entitlements": {
                "com.apple.application-identifier": f"{PREFIX}.{BUNDLE}",
                "com.apple.developer.team-identifier": TEAM,
                "keychain-access-groups": [f"{PREFIX}.*"],
                "com.apple.developer.icloud-container-identifiers": [CONTAINER],
                "com.apple.developer.ubiquity-container-identifiers": [f"{TEAM}.{CONTAINER}"],
                "com.apple.developer.icloud-services": ["CloudDocuments"],
                "com.apple.developer.icloud-container-environment": ["Production"],
            },
        }

    def render(self, *, release=True, team=None):
        self.profile.write_bytes(plistlib.dumps(self.fixture))
        template = ROOT / f"script/QuotaBar.{'release' if release else 'dev'}.entitlements.plist"
        env = os.environ.copy()
        env.pop("DEVELOPMENT_TEAM", None)
        if team is not None: env["DEVELOPMENT_TEAM"] = team
        return subprocess.run(
            ["/bin/bash", str(self.renderer), str(template), str(self.profile),
             str(self.out), CONTAINER, BUNDLE, "1" if release else "0"],
            env=env, capture_output=True, check=False)

    def assert_rejected(self, *, release=True, team=None):
        self.out.unlink(missing_ok=True)
        result = self.render(release=release, team=team)
        self.assertNotEqual(result.returncode, 0, result.stderr.decode())
        self.assertFalse(self.out.exists())

    def dev_profile(self):
        self.fixture["ProvisionedDevices"] = ["fixture-device"]
        entitlements = self.fixture["Entitlements"]
        entitlements["com.apple.security.get-task-allow"] = True
        entitlements["com.apple.developer.icloud-container-environment"] = ["Development"]
        entitlements["com.apple.developer.icloud-container-development-container-identifiers"] = [CONTAINER]

    def test_release_exact_profile_group_and_container_without_debug_permission(self):
        result = self.render()
        self.assertEqual(result.returncode, 0, result.stderr.decode())
        output = plistlib.loads(self.out.read_bytes())
        self.assertEqual(output["com.apple.developer.team-identifier"], TEAM)
        self.assertEqual(output["com.apple.application-identifier"], f"{PREFIX}.{BUNDLE}")
        self.assertEqual(output["keychain-access-groups"], [f"{PREFIX}.{BUNDLE}"])
        self.assertEqual(output["com.apple.developer.icloud-container-identifiers"], [CONTAINER])
        self.assertEqual(output["com.apple.developer.icloud-container-environment"], "Production")
        self.assertNotIn("com.apple.security.get-task-allow", output)

    def test_local_dev_profile_keeps_debug_permission(self):
        self.dev_profile()
        result = self.render(release=False)
        self.assertEqual(result.returncode, 0, result.stderr.decode())
        output = plistlib.loads(self.out.read_bytes())
        self.assertIs(output["com.apple.security.get-task-allow"], True)
        self.assertEqual(output["com.apple.developer.icloud-container-environment"], "Development")
        self.assertEqual(output["com.apple.developer.icloud-container-development-container-identifiers"], [CONTAINER])

    def test_scalar_production_environment_and_exact_keychain_group(self):
        self.fixture["Entitlements"]["com.apple.developer.icloud-container-environment"] = "Production"
        self.fixture["Entitlements"]["keychain-access-groups"] = [f"{PREFIX}.{BUNDLE}"]
        result = self.render()
        self.assertEqual(result.returncode, 0, result.stderr.decode())

    def test_rejects_profile_mismatches_and_malformed_types(self):
        old = deepcopy(self.fixture)
        cases = [
            ("com.apple.application-identifier", f"{PREFIX}.com.example.other"),
            ("com.apple.developer.team-identifier", "OTHERTEAM1"),
            ("keychain-access-groups", []),
            ("keychain-access-groups", ["OTHER.*"]),
            ("keychain-access-groups", f"{PREFIX}.*"),
            ("com.apple.developer.icloud-container-identifiers", [CONTAINER+".other"]),
            ("com.apple.developer.icloud-services", ["CloudKit"]),
            ("com.apple.developer.icloud-services", "CloudDocuments"),
            ("com.apple.developer.icloud-services", ["CloudDocuments", True]),
            ("com.apple.developer.icloud-container-environment", ["Development"]),
            ("com.apple.developer.icloud-container-environment", ["Production", True]),
            ("com.apple.security.get-task-allow", "false"),
            ("com.apple.security.get-task-allow", True),
        ]
        for key, value in cases:
            with self.subTest(key=key, value=value):
                self.fixture = deepcopy(old)
                self.fixture["Entitlements"][key] = value
                self.assert_rejected()

    def test_rejects_missing_capabilities(self):
        old = deepcopy(self.fixture)
        for key in ("com.apple.developer.icloud-services", "com.apple.developer.icloud-container-environment"):
            self.fixture = deepcopy(old)
            del self.fixture["Entitlements"][key]
            self.assert_rejected()

    def test_rejects_expired_profile_and_wrong_requested_team(self):
        self.assert_rejected(team="OTHERTEAM1")
        self.fixture["ExpirationDate"] = datetime.datetime(2020, 1, 1)
        self.assert_rejected()

    def test_release_rejects_device_limited_or_malformed_profile(self):
        self.fixture["ProvisionedDevices"] = ["fixture-device"]
        self.assert_rejected()
        self.fixture["ProvisionedDevices"] = "fixture-device"
        self.assert_rejected()

    def test_dev_requires_exact_development_container_and_boolean_debug(self):
        self.dev_profile()
        old = deepcopy(self.fixture)
        cases = [
            ("com.apple.developer.icloud-container-development-container-identifiers", [CONTAINER+".other"]),
            ("com.apple.developer.icloud-container-development-container-identifiers", CONTAINER),
            ("com.apple.security.get-task-allow", "true"),
            ("com.apple.security.get-task-allow", False),
        ]
        for key, value in cases:
            with self.subTest(key=key, value=value):
                self.fixture = deepcopy(old)
                self.fixture["Entitlements"][key] = value
                self.assert_rejected(release=False)

    def test_exact_xml_values_reject_trailing_newline_and_injected_xpath(self):
        old = deepcopy(self.fixture)
        cases = [
            ("com.apple.developer.icloud-services", ["CloudDocuments\n"]),
            ("com.apple.developer.icloud-container-environment", "Production\n"),
            ("com.apple.developer.icloud-container-environment", ["Production\n"]),
            ("com.apple.developer.icloud-container-identifiers", [CONTAINER+"\n"]),
            ("keychain-access-groups", [f"{PREFIX}.*\n"]),
            ("com.apple.application-identifier", f"{PREFIX}.{BUNDLE}\n"),
            ("com.apple.application-identifier", f"{PREFIX}.{BUNDLE}' or 'a'='a"),
            ("com.apple.developer.team-identifier", TEAM+"\n"),
        ]
        for key, value in cases:
            with self.subTest(key=key):
                self.fixture = deepcopy(old)
                self.fixture["Entitlements"][key] = value
                self.assert_rejected()
        self.fixture = deepcopy(old)
        self.fixture["TeamIdentifier"] = [TEAM+"\n"]
        self.assert_rejected()

    def test_release_and_dev_no_profile_choose_expected_entitlements(self):
        source = (ROOT / "script/build_and_run.sh").read_text()
        start = source.index('if [ "$RELEASE" = "1" ]; then\n  ENTITLEMENTS=')
        end = source.index('\nINSTALL_DEST=', start)
        choose = source[start:end]
        start = source.index('ENTITLEMENT_ARGS=()')
        end = source.index('\nif [ -n "$CODESIGN_IDENTITY" ]', start)
        args = source[start:end]
        for release, expected in (("0", ["--entitlements", str(ROOT / "script/QuotaBar.local.entitlements.plist")]), ("1", [])):
            result = subprocess.run(
                ["/bin/bash", "-eu", "-c", choose+"\n"+args+'\nfor arg in ${ENTITLEMENT_ARGS[@]+"${ENTITLEMENT_ARGS[@]}"}; do printf "%s\\n" "$arg"; done'],
                env={**os.environ, "RELEASE": release, "ROOT_DIR": str(ROOT)},
                text=True, capture_output=True, check=True,
            )
            self.assertEqual(result.stdout.splitlines(), expected)

    @unittest.skipUnless(sys.platform == "darwin", "native macOS plist tools required")
    def test_native_plist_tools_render_profile_authorized_group(self):
        renderer = (ROOT / "script/render_icloud_entitlements.sh").read_text()
        self.renderer.write_text(renderer.replace("/usr/bin/security", str(self.dir / "security")))
        result = self.render()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(plistlib.loads(self.out.read_bytes())["keychain-access-groups"], [f"{PREFIX}.{BUNDLE}"])


class PublicReleaseProfileTests(unittest.TestCase):
    def test_release_preflight_normalizes_flavor_and_skips_implicit_owner_profile(self):
        source = (ROOT / "script/build_and_run.sh").read_text()
        preflight = source[:source.index("\nSWIFT_BUILD_FLAGS=()")]
        preflight += '\nprintf "release=%s local=%s profile=%s\\n" "$RELEASE" "$QUOTABAR_LOCAL_PROVIDERS" "${AUDIT_PROFILE:-none}"\n'
        with tempfile.TemporaryDirectory() as temp_dir:
            directory = Path(temp_dir)
            profile = directory / ".config/quotabar/build.env"
            profile.parent.mkdir(parents=True)
            profile.write_text("RELEASE=0\nQUOTABAR_LOCAL_PROVIDERS=1\nAUDIT_PROFILE=loaded\n")
            script = directory / "build-preflight.sh"
            script.write_text(preflight)
            env = {**os.environ, "HOME": str(directory), "QUOTABAR_GOOGLE_PRIVATE_ACCESS": "0",
                   "QUOTABAR_LOCAL_PROVIDERS": "1"}
            env.pop("QUOTABAR_BUILD_PROFILE", None)
            env.pop("AUDIT_PROFILE", None)
            cases = (
                ({"RELEASE": "1"}, "release=1 local=0 profile=none"),
                ({"RELEASE": "1", "QUOTABAR_BUILD_PROFILE": str(profile)}, "release=1 local=0 profile=loaded"),
                ({"RELEASE": "0"}, "release=0 local=1 profile=loaded"),
            )
            for overrides, expected in cases:
                with self.subTest(overrides=overrides):
                    result = subprocess.run(
                        ["/bin/bash", str(script), "build"], env={**env, **overrides},
                        text=True, capture_output=True, check=True, timeout=10,
                    )
                    self.assertEqual(result.stdout.splitlines()[-1], expected)


if __name__ == "__main__":
    unittest.main()
