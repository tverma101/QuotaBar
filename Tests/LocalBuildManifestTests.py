"""Check the SwiftPM boundary without real owner source or credentials."""

import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]


class LocalBuildManifestTests(unittest.TestCase):
    def dump_package(self, root, local="0", release="0"):
        return subprocess.run(
            ["swift", "package", "--package-path", str(root), "dump-package"],
            env={**os.environ, "QUOTABAR_LOCAL_FREEBUFF": local, "RELEASE": release},
            capture_output=True,
            text=True,
            check=False,
        )

    def assert_override_settings(self, result, enabled):
        self.assertEqual(result.returncode, 0, result.stderr)
        targets = {target["name"]: target for target in json.loads(result.stdout)["targets"]}
        for name in ("QuotaBar", "QuotaBarTests"):
            with self.subTest(target=name):
                self.assertEqual("LocalOverrides" in targets[name]["exclude"], not enabled)
                self.assertEqual("QUOTABAR_LOCAL_FREEBUFF" in json.dumps(targets[name]["settings"]), enabled)

    def test_local_source_is_opt_in_and_release_refuses_it(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "Package.swift").write_bytes((ROOT / "Package.swift").read_bytes())
            source = root / "Sources/QuotaBar/LocalOverrides/FreebuffLocalSessionTransport.swift"
            source.parent.mkdir(parents=True)

            missing = self.dump_package(root, local="1")
            self.assertNotEqual(missing.returncode, 0)
            self.assertIn("Missing local Freebuff source", missing.stderr)

            source.write_text("// local source fixture\n", encoding="utf-8")
            self.assert_override_settings(self.dump_package(root), enabled=False)
            self.assert_override_settings(self.dump_package(root, local="1"), enabled=True)
            self.assert_override_settings(self.dump_package(root, release="1"), enabled=False)

            refused = self.dump_package(root, local="1", release="1")
            self.assertNotEqual(refused.returncode, 0)
            self.assertIn("cannot be combined with RELEASE=1", refused.stderr)
