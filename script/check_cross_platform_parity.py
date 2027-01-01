#!/usr/bin/env python3
"""Mechanical cross-platform parity guardrails for QuotaBar (#351).

The shared Rust engine is the single implementation for provider refreshes, pricing, and usage
accounting. This check fails when a retired Windows duplicate returns, when pricing math or rate
tables reappear in the Windows shell, when engine provider metadata drifts from the bridge, or
when a fixture-enabled shared provider lacks checked-in fixture coverage.

Run with --self-test to prove each failure mode is caught on synthetic trees.
"""

from __future__ import annotations

import argparse
import json
import re
import shutil
import sys
import tempfile
from pathlib import Path

SHARED_PROVIDERS = (
    "antigravity",
    "claude",
    "codex",
    "copilot",
    "cursor",
    "devin",
    "grok",
    "hermes",
    "opencode-go",
    "openrouter",
    "zai",
)

RETIRED_WINDOWS_MODULES = (
    "model_pricing.rs",
    "codex_pricing.rs",
    "pricing_tests.rs",
    "pricing_live.rs",
    "pricing_fallback.rs",
    "pricing_rates.rs",
    "claude_usage_scanner.rs",
    "codex_usage_scanner.rs",
    "antigravity_db_usage_scanner.rs",
    "antigravity_history_checkpoint.rs",
    "antigravity_proto.rs",
    "hermes_gateway.rs",
    "pi_usage_scanner.rs",
    "grok_usage_scanner.rs",
    "zcode_usage.rs",
    "devin_history.rs",
    "muse_usage.rs",
    "usage_daily/ingest.rs",
)

RETIRED_WINDOWS_PLUGINS = (
    "antigravity",
    "claude",
    "codex",
    "copilot",
    "cursor",
    "devin",
    "grok",
    "hermes",
    "opencode-go",
    "openrouter",
    "zai",
)

# These plugin directories stay intentionally: antigravity-cli is retired by discovery/filters and
# cursor-nightly remains a separate provider decision. Documented exceptions are never inferred
# from a wildcard; only the narrow retained set is listed here.
RETAINED_PLUGIN_DIRECTORIES = ("antigravity-cli", "cursor-nightly")

PRICING_SOURCE_ROOTS = (
    "windows/crates/quotabar-core/src",
    "windows/crates/quotabar-cli/src",
    "windows/src-tauri/src",
)
PRICING_MATH_PATTERNS = (
    (
        "Codex pricing multiplier helper",
        re.compile(
            r"\bfn\s+(?:codex_priority_multiplier|codex_ultrafast_multiplier|"
            r"codex_service_tier_multiplier|codex_long_context_rates|"
            r"codex_model_has_no_cache_discount)\b"
        ),
    ),
    (
        "Codex Ultrafast promotion constant",
        re.compile(r"\bGPT62_ULTRAFAST_PROMOTION_END\b"),
    ),
    (
        "hard-coded per-million rate table",
        re.compile(
            r"\b(?:input|output|cache_read|cache_write)_per_million\s*:\s*"
            r"(?:Some\(\s*)?[+-]?\d"
        ),
    ),
    (
        "hard-coded fast multiplier",
        re.compile(r"\bfast_multiplier\s*:\s*(?:Some\(\s*)?[+-]?\d"),
    ),
    (
        "hard-coded long-context threshold",
        re.compile(r"\blong_context_tokens\s*:\s*[0-9]"),
    ),
)
PROVIDER_ALIASES = {"opencode": "opencode-go", "opencode-go": "opencode-go"}
ENGINE_PRICING_FILES = (
    "Rust/quotabar-engine/src/pricing/mod.rs",
    "Rust/quotabar-engine/src/pricing/resolve.rs",
    "Rust/quotabar-engine/src/pricing/store.rs",
)
FIXTURE_HARNESS = "windows/crates/quotabar-core/tests/provider_fixture_support/runner.rs"


def canonical_provider(name: str) -> str:
    return PROVIDER_ALIASES.get(name, name)


def product_text(path: Path) -> str:
    text = path.read_text(encoding="utf-8", errors="replace")
    return text.split("#[cfg(test)]", 1)[0]


def validate_retired_paths(repo: Path, errors: list[str]) -> None:
    core_src = repo / "windows/crates/quotabar-core/src"
    for name in RETIRED_WINDOWS_MODULES:
        relative = f"windows/crates/quotabar-core/src/{name}"
        if (repo / relative).exists():
            errors.append(f"retired Windows duplicate module reappeared: {relative}")
    plugins = repo / "windows/plugins"
    if not plugins.is_dir():
        errors.append("windows/plugins directory is missing")
    else:
        for name in RETIRED_WINDOWS_PLUGINS:
            relative = f"windows/plugins/{name}"
            if (repo / relative).exists():
                errors.append(f"retired Windows provider plugin reappeared: {relative}")
        for retained in RETAINED_PLUGIN_DIRECTORIES:
            if not (plugins / retained).is_dir():
                errors.append(f"retained plugin exception is missing: windows/plugins/{retained}")
    if not core_src.is_dir():
        errors.append("windows/crates/quotabar-core/src directory is missing")


def validate_pricing(repo: Path, errors: list[str]) -> None:
    for relative in ENGINE_PRICING_FILES:
        if not (repo / relative).is_file():
            errors.append(f"shared engine pricing implementation is missing: {relative}")
    found_any = False
    for root_relative in PRICING_SOURCE_ROOTS:
        root = repo / root_relative
        if not root.is_dir():
            continue
        for path in sorted(root.rglob("*.rs")):
            if "tests" in path.parts or path.name.endswith("_tests.rs"):
                continue
            found_any = True
            text = product_text(path)
            relative = path.relative_to(repo).as_posix()
            for label, pattern in PRICING_MATH_PATTERNS:
                match = pattern.search(text)
                if match:
                    line = text.count("\n", 0, match.start()) + 1
                    errors.append(
                        f"duplicate Windows pricing math ({label}) in {relative}:{line}; "
                        "route pricing through Rust/quotabar-engine/src/pricing/"
                    )
    if not found_any:
        errors.append("no Windows production Rust sources found for pricing guardrail")


def validate_provider_metadata(repo: Path, errors: list[str]) -> None:
    bridge = repo / "windows/crates/quotabar-core/src/engine_bridge.rs"
    if not bridge.is_file():
        errors.append("engine bridge is missing: windows/crates/quotabar-core/src/engine_bridge.rs")
    else:
        match = re.search(
            r"pub\s+const\s+PROVIDERS\s*:\s*&\[&str\]\s*=\s*&\[(.*?)\];",
            bridge.read_text(encoding="utf-8"),
            re.S,
        )
        if not match:
            errors.append("engine_bridge.rs must declare pub const PROVIDERS: &[&str]")
        else:
            listed = re.findall(r'"([^"]+)"', match.group(1))
            if len(listed) != len(set(listed)):
                errors.append("engine_bridge::PROVIDERS contains duplicate provider IDs")
            if set(listed) != set(SHARED_PROVIDERS):
                missing = sorted(set(SHARED_PROVIDERS) - set(listed))
                extra = sorted(set(listed) - set(SHARED_PROVIDERS))
                errors.append(
                    "engine_bridge::PROVIDERS drifted from shared provider list"
                    + (f"; missing={missing}" if missing else "")
                    + (f"; extra={extra}" if extra else "")
                )
    embedded_list = repo / "windows/crates/quotabar-core/src/plugin_engine/engine_providers.rs"
    if not embedded_list.is_file():
        errors.append(f"embedded engine provider metadata list is missing: {embedded_list.relative_to(repo).as_posix()}")
    else:
        match = re.search(
            r"const\s+PROVIDERS\s*:[^=]+=\s*&\[(.*?)\];",
            embedded_list.read_text(encoding="utf-8"),
            re.S,
        )
        if not match:
            errors.append("engine_providers.rs must declare const PROVIDERS")
        else:
            listed = re.findall(r'\(\s*"([^"]+)"\s*,', match.group(1))
            if len(listed) != len(set(listed)):
                errors.append("engine_providers::PROVIDERS contains duplicate provider IDs")
            if set(listed) != set(SHARED_PROVIDERS):
                missing = sorted(set(SHARED_PROVIDERS) - set(listed))
                extra = sorted(set(listed) - set(SHARED_PROVIDERS))
                errors.append(
                    "embedded engine provider IDs drifted from shared provider list"
                    + (f"; missing={missing}" if missing else "")
                    + (f"; extra={extra}" if extra else "")
                )
    resources = repo / "windows/crates/quotabar-core/resources/engine_providers"
    if not resources.is_dir():
        errors.append("embedded engine provider metadata directory is missing")
    else:
        dirs = sorted(path.name for path in resources.iterdir() if path.is_dir())
        if set(dirs) != set(SHARED_PROVIDERS):
            errors.append(
                "embedded engine provider metadata must match shared providers: "
                f"found={dirs}"
            )
        for name in dirs:
            for filename in ("plugin.json", "icon.svg"):
                if not (resources / name / filename).is_file():
                    errors.append(f"embedded engine provider {name} is missing {filename}")
            manifest = resources / name / "plugin.json"
            if manifest.is_file():
                try:
                    data = json.loads(manifest.read_text(encoding="utf-8"))
                except (OSError, json.JSONDecodeError) as error:
                    errors.append(f"{manifest}: invalid provider manifest: {error}")
                    continue
                if not isinstance(data, dict) or data.get("id") != name:
                    errors.append(f"{manifest}: manifest id must match directory {name!r}")


def enabled_fixture_providers(repo: Path, errors: list[str]) -> set[str]:
    harness = repo / FIXTURE_HARNESS
    if not harness.is_file():
        errors.append(f"provider fixture harness is missing: {FIXTURE_HARNESS}")
        return set()
    match = re.search(
        r"PROVIDERS_ENV\s*,\s*\"([^\"]*)\"",
        harness.read_text(encoding="utf-8", errors="replace"),
    )
    if not match:
        errors.append(
            "provider fixture harness must activate providers with PROVIDERS_ENV"
        )
        return set()
    enabled = {canonical_provider(part.strip()) for part in match.group(1).split(",") if part.strip()}
    if not enabled:
        errors.append("provider fixture harness enables no providers")
    unknown = sorted(enabled - set(SHARED_PROVIDERS))
    if unknown:
        errors.append(f"provider fixture harness enables unknown providers: {unknown}")
    return enabled


def fixture_candidates(provider: str) -> set[str]:
    if canonical_provider(provider) == "opencode-go":
        return {"opencode-go", "opencode"}
    return {provider}


def validate_fixtures(repo: Path, errors: list[str], extra_required: set[str]) -> int:
    root = repo / "fixtures/providers"
    if not root.is_dir():
        errors.append("fixtures/providers directory is missing")
        return 0
    if not (root / "README.md").is_file():
        errors.append("fixtures/providers/README.md is missing")
    manifests = 0
    for provider_dir in sorted(path for path in root.iterdir() if path.is_dir() and not path.name.startswith(".")):
        provider_key = canonical_provider(provider_dir.name)
        if provider_key not in SHARED_PROVIDERS:
            errors.append(f"unknown shared provider fixture directory: fixtures/providers/{provider_dir.name}")
        base = provider_dir / "fixture.json"
        candidates = [base]
        cases_dir = provider_dir / "cases"
        if cases_dir.is_dir():
            candidates.extend(sorted(cases_dir.glob("*/fixture.json")))
        if not base.is_file():
            errors.append(f"fixtures/providers/{provider_dir.name}: missing base fixture.json")
        for manifest_path in candidates:
            if not manifest_path.is_file():
                continue
            manifests += 1
            try:
                manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
            except (OSError, json.JSONDecodeError) as error:
                errors.append(f"{manifest_path}: invalid fixture manifest: {error}")
                continue
            if not isinstance(manifest, dict) or manifest.get("schemaVersion") != 1:
                errors.append(f"{manifest_path}: expected schemaVersion 1 fixture object")
                continue
            provider = manifest.get("provider")
            if not isinstance(provider, str) or not provider.strip():
                errors.append(f"{manifest_path}: missing provider")
            elif canonical_provider(provider) != provider_key:
                errors.append(
                    f"{manifest_path}: provider {provider!r} does not match fixture directory {provider_dir.name!r}"
                )
            expected = manifest.get("expected")
            if not isinstance(expected, str) or not expected.strip():
                errors.append(f"{manifest_path}: missing expected golden path")
            elif not (manifest_path.parent / expected).is_file():
                errors.append(f"{manifest_path}: missing expected golden {expected}")
    # Every shared provider must keep at least its base fixture so CI fails when coverage is lost.
    required = (
        set(SHARED_PROVIDERS)
        | enabled_fixture_providers(repo, errors)
        | {canonical_provider(p) for p in extra_required}
    )
    for provider in sorted(required):
        present = any(
            (root / candidate / "fixture.json").is_file()
            for candidate in fixture_candidates(provider)
        )
        if not present:
            errors.append(
                f"missing required fixture coverage for shared provider {provider!r} "
                "under fixtures/providers/<provider>/fixture.json"
            )
    return manifests


def validate_repo(repo: Path, extra_required: set[str] | None = None) -> tuple[list[str], dict[str, int]]:
    errors: list[str] = []
    if not repo.is_dir():
        return [f"repository root does not exist: {repo}"], {"fixtures": 0}
    validate_retired_paths(repo, errors)
    validate_pricing(repo, errors)
    validate_provider_metadata(repo, errors)
    fixtures = validate_fixtures(repo, errors, extra_required or set())
    return errors, {"fixtures": fixtures}


def write_fixture(root: Path, provider: str) -> None:
    directory = root / "fixtures/providers" / provider
    directory.mkdir(parents=True, exist_ok=True)
    manifest = {
        "schemaVersion": 1,
        "provider": provider,
        "displayName": provider,
        "description": "Synthetic self-test fixture.",
        "categories": ["happy-path"],
        "now": 1784115000,
        "homeEnv": "SELFTEST_HOME",
        "inputs": [],
        "expected": "expected.json",
    }
    (directory / "fixture.json").write_text(json.dumps(manifest), encoding="utf-8")
    (directory / "expected.json").write_text('{"lines":[]}', encoding="utf-8")


def write_valid_repo(root: Path, enabled: tuple[str, ...] = SHARED_PROVIDERS) -> None:
    bridge = root / "windows/crates/quotabar-core/src/engine_bridge.rs"
    bridge.parent.mkdir(parents=True, exist_ok=True)
    providers = ",\n".join(f'    "{provider}"' for provider in SHARED_PROVIDERS)
    bridge.write_text(
        f"pub const PROVIDERS: &[&str] = &[\n{providers},\n];\n",
        encoding="utf-8",
    )
    (root / "windows/crates/quotabar-core/src/lib.rs").write_text("", encoding="utf-8")
    embedded_list = root / "windows/crates/quotabar-core/src/plugin_engine/engine_providers.rs"
    embedded_list.parent.mkdir(parents=True, exist_ok=True)
    tuples = ",\n".join(
        f'    ("{provider}", include_str!("plugin.json"), include_bytes!("icon.svg"))'
        for provider in SHARED_PROVIDERS
    )
    embedded_list.write_text(
        f"const PROVIDERS: &[(&str, &str, &[u8])] = &[\n{tuples},\n];\n",
        encoding="utf-8",
    )
    (root / "windows/crates/quotabar-cli/src").mkdir(parents=True, exist_ok=True)
    (root / "windows/crates/quotabar-cli/src/main.rs").write_text("", encoding="utf-8")
    (root / "windows/src-tauri/src").mkdir(parents=True, exist_ok=True)
    (root / "windows/src-tauri/src/lib.rs").write_text("", encoding="utf-8")
    plugins = root / "windows/plugins"
    plugins.mkdir(parents=True, exist_ok=True)
    for retained in RETAINED_PLUGIN_DIRECTORIES:
        (plugins / retained).mkdir(parents=True, exist_ok=True)
        (plugins / retained / "plugin.js").write_text("// retained\n", encoding="utf-8")
    for provider in SHARED_PROVIDERS:
        metadata = root / "windows/crates/quotabar-core/resources/engine_providers" / provider
        metadata.mkdir(parents=True, exist_ok=True)
        (metadata / "plugin.json").write_text(json.dumps({"id": provider}), encoding="utf-8")
        (metadata / "icon.svg").write_text("<svg/>", encoding="utf-8")
        write_fixture(root, provider)
    (root / "fixtures/providers/README.md").write_text("# fixtures\n", encoding="utf-8")
    harness = root / FIXTURE_HARNESS
    harness.parent.mkdir(parents=True, exist_ok=True)
    harness.write_text(
        f'unsafe {{ std::env::set_var(engine_bridge::PROVIDERS_ENV, "{",".join(enabled)}") }}\n',
        encoding="utf-8",
    )
    for relative in ENGINE_PRICING_FILES:
        path = root / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("", encoding="utf-8")


def self_test() -> None:
    passed = 0

    def expect(name: str, mutate, needle: str, setup=None) -> None:
        nonlocal passed
        with tempfile.TemporaryDirectory(prefix="parity-selftest-") as temp:
            repo = Path(temp) / "repo"
            repo.mkdir()
            (setup or write_valid_repo)(repo)
            mutate(repo)
            errors, _ = validate_repo(repo)
            if not any(needle in error for error in errors):
                raise AssertionError(f"{name}: expected error containing {needle!r}, got {errors}")
            passed += 1

    with tempfile.TemporaryDirectory(prefix="parity-selftest-") as temp:
        repo = Path(temp) / "repo"
        repo.mkdir()
        write_valid_repo(repo)
        errors, stats = validate_repo(repo)
        if errors:
            raise AssertionError(f"clean synthetic repository failed: {errors}")
        if stats["fixtures"] != len(SHARED_PROVIDERS):
            raise AssertionError(f"expected {len(SHARED_PROVIDERS)} fixtures, got {stats['fixtures']}")
        passed += 1

        retained = repo / "windows/plugins/cursor-nightly/plugin.js"
        if not retained.is_file():
            raise AssertionError("retained cursor-nightly plugin must not be rejected")
        passed += 1

    expect(
        "retired module",
        lambda repo: (repo / "windows/crates/quotabar-core/src/codex_pricing.rs").write_text("", encoding="utf-8"),
        "retired Windows duplicate module",
    )
    expect(
        "retired plugin",
        lambda repo: (repo / "windows/plugins/claude").mkdir(),
        "retired Windows provider plugin",
    )
    expect(
        "missing fixture",
        lambda repo: (repo / "fixtures/providers/codex/fixture.json").unlink(),
        "missing required fixture coverage for shared provider 'codex'",
    )
    expect(
        "missing fixture golden",
        lambda repo: (repo / "fixtures/providers/hermes/expected.json").unlink(),
        "missing expected golden",
    )
    expect(
        "duplicate rate table",
        lambda repo: (repo / "windows/crates/quotabar-core/src/lib.rs").write_text(
            "let rates = ModelRates { input_per_million: 3.0 };\n", encoding="utf-8"
        ),
        "duplicate Windows pricing math",
    )
    expect(
        "duplicate multiplier",
        lambda repo: (repo / "windows/crates/quotabar-core/src/lib.rs").write_text(
            "fn codex_priority_multiplier() {}\n", encoding="utf-8"
        ),
        "duplicate Windows pricing math",
    )
    expect(
        "provider metadata drift",
        lambda repo: (repo / "windows/crates/quotabar-core/resources/engine_providers/zai/icon.svg").unlink(),
        "missing icon.svg",
    )
    expect(
        "embedded provider tuple drift",
        lambda repo: (repo / "windows/crates/quotabar-core/src/plugin_engine/engine_providers.rs").write_text(
            'const PROVIDERS: &[(&str, &str, &[u8])] = &[\n    ("hermes", include_str!("plugin.json"), include_bytes!("icon.svg")),\n];\n',
            encoding="utf-8",
        ),
        "embedded engine provider IDs drifted from shared provider list",
    )
    expect(
        "bridge provider drift",
        lambda repo: (repo / "windows/crates/quotabar-core/src/engine_bridge.rs").write_text(
            'pub const PROVIDERS: &[&str] = &["hermes"];\n', encoding="utf-8"
        ),
        "drifted from shared provider list",
    )
    expect(
        "harness provider without fixture",
        lambda repo: (repo / "fixtures/providers/grok/fixture.json").unlink(),
        "missing required fixture coverage for shared provider 'grok'",
    )
    expect(
        "unknown fixture provider",
        lambda repo: write_fixture(repo, "not-a-provider"),
        "unknown shared provider fixture directory",
    )
    print(f"Cross-platform parity guardrail self-test passed ({passed} cases)")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--repo-root",
        type=Path,
        default=Path(__file__).resolve().parents[1],
        help="repository root to inspect (defaults to this script's repository)",
    )
    parser.add_argument("--self-test", action="store_true", help="prove bad synthetic trees fail")
    parser.add_argument(
        "--require-provider",
        action="append",
        default=[],
        help="additional provider ID that must have fixture coverage (repeatable)",
    )
    parser.add_argument(
        "--require-all-providers",
        action="store_true",
        help="kept for compatibility; all shared providers are always required",
    )
    args = parser.parse_args()
    if args.self_test:
        self_test()
        return 0
    required = set(args.require_provider)
    if args.require_all_providers:
        required.update(SHARED_PROVIDERS)
    errors, stats = validate_repo(args.repo_root.resolve(), required)
    if errors:
        for error in errors:
            print(f"Cross-platform parity guardrail failed: {error}", file=sys.stderr)
        return 1
    print(
        "Cross-platform parity guardrails passed "
        f"({len(RETIRED_WINDOWS_MODULES)} retired modules absent, "
        f"{len(SHARED_PROVIDERS)} shared providers aligned, {stats['fixtures']} fixture manifests)"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
