#!/usr/bin/env python3
"""Validate the shared provider fixture tree and its checked-in goldens.

Checks:
- every provider directory has a base fixture.json; extra cases live in cases/<name>/
- manifests use schemaVersion 1, known fields/categories, safe relative paths, and existing inputs
- goldens parse as JSON objects and legacy oracles have a checked difference report
- Hermes covers the required adversarial categories
- fixture files contain no personal paths or likely credentials

Run with --self-test to prove bad fixtures fail for the right reason.
"""

from __future__ import annotations

import argparse
import json
import re
import sys
import tempfile
from pathlib import Path

ALLOWED_CATEGORIES = {
    "happy-path",
    "missing",
    "corrupt",
    "truncated",
    "malformed",
    "timestamp-boundary",
    "rotation",
    "empty",
}
HERMES_REQUIRED_CATEGORIES = {
    "happy-path",
    "missing",
    "corrupt",
    "truncated",
    "malformed",
    "timestamp-boundary",
    "rotation",
    "empty",
}
MANIFEST_FIELDS = {
    "schemaVersion",
    "provider",
    "displayName",
    "description",
    "categories",
    "now",
    "homeEnv",
    "inputs",
    "expected",
    "legacyExpected",
    "legacyDifferences",
}
INPUT_FIELDS = {
    "sqlite-sql": {"kind", "target", "sql", "source"},
    "write-text": {"kind", "target", "text"},
    "truncate": {"kind", "target", "bytes"},
    "remove": {"kind", "target"},
}
ENV_NAME = re.compile(r"^[A-Z_][A-Z0-9_]*$")
LEAK_PATTERNS = [
    ("personal home path", re.compile(r"/Users/[^\s\"']+")),
    ("personal home path", re.compile(r"/home/[^\s\"']+")),
    ("personal Windows path", re.compile(r"[A-Za-z]:\\Users\\", re.IGNORECASE)),
    ("API key", re.compile(r"sk-[A-Za-z0-9_-]{16,}")),
    ("GitHub token", re.compile(r"ghp_[A-Za-z0-9]{16,}")),
    ("bearer token", re.compile(r"Bearer\s+[A-Za-z0-9._-]{16,}", re.IGNORECASE)),
]


def is_number(value: object) -> bool:
    return isinstance(value, (int, float)) and not isinstance(value, bool)


def safe_relative(value: object, what: str, errors: list[str], where: str) -> Path | None:
    if not isinstance(value, str) or not value.strip():
        errors.append(f"{where}: {what} must be a non-empty relative path")
        return None
    if "\\" in value or ":" in value or value.startswith("/"):
        errors.append(f"{where}: {what} must be a relative forward-slash path: {value!r}")
        return None
    path = Path(value)
    if path.is_absolute() or ".." in path.parts:
        errors.append(f"{where}: {what} escapes its directory: {value!r}")
        return None
    return path


def load_json(path: Path, label: str, errors: list[str]) -> object | None:
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError:
        errors.append(f"{path}: missing {label}")
    except (OSError, UnicodeDecodeError, json.JSONDecodeError) as error:
        errors.append(f"{path}: invalid {label}: {error}")
    return None


def validate_legacy_report(
    manifest_dir: Path, manifest: dict, legacy: object, errors: list[str], where: str
) -> None:
    relative = manifest.get("legacyDifferences")
    if relative is None:
        errors.append(f"{where}: legacyExpected requires legacyDifferences")
        return
    safe = safe_relative(relative, "legacyDifferences", errors, where)
    if safe is None:
        return
    report = load_json(manifest_dir / safe, "legacyDifferences JSON", errors)
    if not isinstance(report, dict):
        if report is not None:
            errors.append(f"{where}: legacyDifferences must be a JSON object")
        return
    if report.get("schemaVersion") != 1:
        errors.append(f"{where}: legacyDifferences has an unsupported schemaVersion")
    if report.get("provider") != manifest["provider"]:
        errors.append(f"{where}: legacyDifferences names a different provider")
    if report.get("semanticEqual") is not True:
        errors.append(f"{where}: legacyDifferences must record semanticEqual: true")
    differences = report.get("differences")
    if not isinstance(differences, list) or not differences:
        errors.append(f"{where}: legacyDifferences needs a non-empty differences list")
        return
    for index, entry in enumerate(differences):
        if not isinstance(entry, dict):
            errors.append(f"{where}: legacyDifferences[{index}] must be an object")
            continue
        for key in ("area", "engine", "legacy", "reason"):
            if not isinstance(entry.get(key), str) or not entry[key].strip():
                errors.append(f"{where}: legacyDifferences[{index}] is missing {key}")
        if entry.get("right") not in {"engine", "legacy"}:
            errors.append(f"{where}: legacyDifferences[{index}] must say which side is right")
    if isinstance(legacy, dict) and legacy.get("providerId") != manifest["provider"]:
        errors.append(f"{where}: legacyExpected names a different provider")


def validate_manifest(
    manifest_dir: Path, provider_dir: str, errors: list[str]
) -> dict | None:
    where = str(manifest_dir)
    manifest_path = manifest_dir / "fixture.json"
    manifest = load_json(manifest_path, "fixture.json", errors)
    if manifest is None:
        return None
    if not isinstance(manifest, dict):
        errors.append(f"{where}: fixture.json must be a JSON object")
        return None
    extra = set(manifest) - MANIFEST_FIELDS
    if extra:
        errors.append(f"{where}: unknown field(s): {', '.join(sorted(extra))}")
    if manifest.get("schemaVersion") != 1:
        errors.append(f"{where}: unsupported schemaVersion {manifest.get('schemaVersion')!r} (expected 1)")
    if manifest.get("provider") != provider_dir:
        errors.append(
            f"{where}: provider {manifest.get('provider')!r} does not match directory {provider_dir!r}"
        )
    for field in ("displayName", "description"):
        if not isinstance(manifest.get(field), str) or not manifest[field].strip():
            errors.append(f"{where}: {field} must not be empty")
    if not is_number(manifest.get("now")) or float(manifest["now"]) <= 0:
        errors.append(f"{where}: now must be a positive Unix timestamp")
    if not isinstance(manifest.get("homeEnv"), str) or not ENV_NAME.match(manifest["homeEnv"]):
        errors.append(f"{where}: homeEnv must be an uppercase environment variable name")

    categories = manifest.get("categories")
    if not isinstance(categories, list) or not categories:
        errors.append(f"{where}: categories must list at least one category")
    else:
        seen = set()
        for category in categories:
            if category not in ALLOWED_CATEGORIES:
                errors.append(f"{where}: unknown category {category!r}")
            elif category in seen:
                errors.append(f"{where}: duplicate category {category!r}")
            else:
                seen.add(category)

    inputs = manifest.get("inputs")
    if not isinstance(inputs, list):
        errors.append(f"{where}: inputs must be a list")
        inputs = []
    for index, input_spec in enumerate(inputs):
        prefix = f"{where}: inputs[{index}]"
        if not isinstance(input_spec, dict):
            errors.append(f"{prefix} must be an object")
            continue
        kind = input_spec.get("kind")
        if kind not in INPUT_FIELDS:
            errors.append(f"{prefix} has unknown kind {kind!r}")
            continue
        extra = set(input_spec) - INPUT_FIELDS[kind]
        if extra:
            errors.append(f"{prefix} has unknown field(s): {', '.join(sorted(extra))}")
        safe_relative(input_spec.get("target"), "target", errors, prefix)
        if kind == "sqlite-sql":
            has_sql = "sql" in input_spec
            has_source = "source" in input_spec
            if has_sql == has_source:
                errors.append(f"{prefix} needs exactly one of sql or source")
            if has_source:
                source = safe_relative(input_spec.get("source"), "source", errors, prefix)
                if source is not None and not (manifest_dir / source).is_file():
                    errors.append(f"{prefix}: source does not exist: {source}")
            if has_sql and not isinstance(input_spec.get("sql"), str):
                errors.append(f"{prefix}: sql must be a string")
        elif kind == "write-text":
            if not isinstance(input_spec.get("text"), str):
                errors.append(f"{prefix}: text must be a string")
        elif kind == "truncate":
            if not isinstance(input_spec.get("bytes"), int) or isinstance(input_spec.get("bytes"), bool) or input_spec["bytes"] <= 0:
                errors.append(f"{prefix}: bytes must be a positive integer")

    expected = safe_relative(manifest.get("expected"), "expected", errors, where)
    if expected is not None:
        golden = load_json(manifest_dir / expected, "expected golden", errors)
        if golden is not None and not isinstance(golden, dict):
            errors.append(f"{where}: expected golden must be a JSON object")

    if "legacyExpected" in manifest:
        legacy_path = safe_relative(manifest.get("legacyExpected"), "legacyExpected", errors, where)
        if legacy_path is not None:
            legacy = load_json(manifest_dir / legacy_path, "legacy golden", errors)
            validate_legacy_report(manifest_dir, manifest, legacy, errors, where)
    elif "legacyDifferences" in manifest:
        errors.append(f"{where}: legacyDifferences requires legacyExpected")
    return manifest


def scan_leaks(root: Path, files: list[Path], errors: list[str]) -> None:
    for path in files:
        if path.name == "README.md":
            continue
        try:
            text = path.read_text(encoding="utf-8")
        except (OSError, UnicodeDecodeError):
            continue
        for label, pattern in LEAK_PATTERNS:
            match = pattern.search(text)
            if match:
                errors.append(f"{path}: possible {label}: {match.group(0)!r}")


def validate_fixtures(root: Path) -> tuple[list[str], int, dict[str, set[str]]]:
    errors: list[str] = []
    if not root.is_dir():
        return [f"{root}: fixture root does not exist"], 0, {}
    if not (root / "README.md").is_file():
        errors.append(f"{root}: missing README.md describing the fixture contract")
    manifests: list[tuple[Path, str]] = []
    provider_dirs = sorted(path for path in root.iterdir() if path.is_dir() and not path.name.startswith("."))
    for provider_dir in provider_dirs:
        if not (provider_dir / "fixture.json").is_file():
            errors.append(f"{provider_dir}: missing base fixture.json")
            continue
        manifests.append((provider_dir, provider_dir.name))
        cases_dir = provider_dir / "cases"
        if cases_dir.is_dir():
            for case_dir in sorted(path for path in cases_dir.iterdir() if path.is_dir()):
                if not (case_dir / "fixture.json").is_file():
                    errors.append(f"{case_dir}: missing fixture.json")
                else:
                    manifests.append((case_dir, provider_dir.name))
        known_fixture_paths = {provider_dir / "fixture.json"} | {
            case_dir / "fixture.json"
            for case_dir in (cases_dir.iterdir() if cases_dir.is_dir() else [])
            if case_dir.is_dir()
        }
        for nested in provider_dir.rglob("fixture.json"):
            if nested not in known_fixture_paths:
                errors.append(f"{nested}: fixture.json must be at the provider root or cases/<name>/")

    coverage: dict[str, set[str]] = {}
    for manifest_dir, provider_name in manifests:
        manifest = validate_manifest(manifest_dir, provider_name, errors)
        if manifest and isinstance(manifest.get("categories"), list):
            coverage.setdefault(provider_name, set()).update(manifest["categories"])
    if "hermes" not in coverage:
        errors.append("Hermes fixture coverage missing: no fixtures/providers/hermes/fixture.json")
    else:
        missing = sorted(HERMES_REQUIRED_CATEGORIES - coverage["hermes"])
        if missing:
            errors.append(f"Hermes fixture coverage is missing: {', '.join(missing)}")
    all_files = sorted(path for path in root.rglob("*") if path.is_file())
    scan_leaks(root, all_files, errors)
    return errors, len(manifests), coverage


def write_fixture(base: Path, provider: str, manifest: dict, expected: dict | None = None) -> Path:
    case_dir = base / provider
    case_dir.mkdir(parents=True, exist_ok=True)
    (case_dir / "fixture.json").write_text(json.dumps(manifest), encoding="utf-8")
    (case_dir / "expected.json").write_text(json.dumps(expected or {"lines": []}), encoding="utf-8")
    return case_dir


def base_manifest(provider: str = "example") -> dict:
    return {
        "schemaVersion": 1,
        "provider": provider,
        "displayName": provider.title(),
        "description": "Synthetic self-test case.",
        "categories": ["happy-path"],
        "now": 1784115000,
        "homeEnv": "EXAMPLE_HOME",
        "inputs": [],
        "expected": "expected.json",
    }


def self_test() -> None:
    def run(name: str, setup, expected_error: str) -> None:
        with tempfile.TemporaryDirectory(prefix="provider-fixtures-selftest-") as temp:
            root = Path(temp) / "providers"
            root.mkdir()
            (root / "README.md").write_text("# test\n", encoding="utf-8")
            setup(root)
            errors, _, _ = validate_fixtures(root)
            if not any(expected_error in error for error in errors):
                raise AssertionError(f"{name}: expected error containing {expected_error!r}, got {errors}")

    def valid(root: Path) -> None:
        write_fixture(root, "example", base_manifest())
        write_fixture(
            root,
            "hermes",
            {**base_manifest("hermes"), "categories": sorted(HERMES_REQUIRED_CATEGORIES)},
        )

    with tempfile.TemporaryDirectory(prefix="provider-fixtures-selftest-") as temp:
        root = Path(temp) / "providers"
        root.mkdir()
        (root / "README.md").write_text("# test\n", encoding="utf-8")
        valid(root)
        errors, count, _ = validate_fixtures(root)
        if errors:
            raise AssertionError(f"valid fixture failed validation: {errors}")
        if count != 2:
            raise AssertionError(f"expected 2 manifests, got {count}")

    run("future schema", lambda root: write_fixture(root, "example", {**base_manifest(), "schemaVersion": 2}), "schemaVersion")
    run("missing golden", lambda root: write_fixture(root, "example", {**base_manifest(), "expected": "missing.json"}), "missing expected golden")
    run("provider mismatch", lambda root: write_fixture(root, "example", {**base_manifest(), "provider": "other"}), "does not match directory")
    run("unsafe target", lambda root: write_fixture(root, "example", {**base_manifest(), "inputs": [{"kind": "write-text", "target": "../escape", "text": "x"}]}), "escapes")
    run("unknown category", lambda root: write_fixture(root, "example", {**base_manifest(), "categories": ["made-up"]}), "unknown category")
    run("unknown field", lambda root: write_fixture(root, "example", {**base_manifest(), "extra": True}), "unknown field")
    run("future Hermes schema", lambda root: write_fixture(root, "hermes", {**base_manifest("hermes"), "schemaVersion": 9}), "schemaVersion")
    run("Hermes missing categories", lambda root: write_fixture(root, "hermes", base_manifest("hermes")), "Hermes fixture coverage is missing")
    run("credential leak", lambda root: write_fixture(root, "example", {**base_manifest(), "inputs": [{"kind": "write-text", "target": "state.db", "text": "sk-0123456789abcdef0123456789"}]}), "API key")
    run("personal path", lambda root: write_fixture(root, "example", {**base_manifest(), "description": "Read /Users/alice/.config/key."}), "personal home path")

    def invalid_json(root: Path) -> None:
        case_dir = write_fixture(root, "example", base_manifest())
        (case_dir / "fixture.json").write_text("{not json", encoding="utf-8")

    run("invalid JSON", invalid_json, "invalid fixture.json")
    print("provider fixture checker self-tests passed")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--fixtures-root", type=Path, help="override fixtures/providers (for tests)")
    parser.add_argument("--self-test", action="store_true", help="run negative fixture self-tests")
    args = parser.parse_args()
    if args.self_test:
        self_test()
        if args.fixtures_root is None:
            return 0
    repo_root = Path(__file__).resolve().parent.parent
    root = args.fixtures_root or repo_root / "fixtures" / "providers"
    errors, count, coverage = validate_fixtures(root)
    if errors:
        for error in errors:
            print(f"error: {error}", file=sys.stderr)
        return 1
    categories = sum(len(values) for values in coverage.values())
    print(f"provider fixtures OK: {count} cases, {len(coverage)} provider(s), {categories} category tags")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
