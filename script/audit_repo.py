#!/usr/bin/env python3
"""Fast stdlib-only repository audit for QuotaBar.

Checks Python and shell syntax, JSON validity, whitespace and final newlines in
code, private session links and personal paths, relative Markdown links, and
repository skill front matter. Runs on Linux and macOS without a Swift or Rust
toolchain; CI runs it on every change through script/test_suites.sh --scripts.
"""

import argparse
import json
import re
import shutil
import subprocess
import sys
import urllib.parse
from pathlib import Path


CODE_EXTENSIONS = (
    ".swift", ".rs", ".ts", ".tsx", ".js", ".mjs", ".cjs", ".py", ".sh",
    ".yml", ".yaml", ".toml", ".json", ".css", ".html", ".sql",
)
NEWLINE_EXTENSIONS = (
    ".swift", ".rs", ".ts", ".tsx", ".js", ".mjs", ".cjs", ".py", ".sh",
    ".md", ".yml", ".yaml", ".toml", ".css", ".html",
)
SKIP_DIRS = {".git", ".build", "node_modules", "target", "dist", ".capy", ".claude"}
BINARY_EXTENSIONS = (
    ".png", ".jpg", ".jpeg", ".gif", ".webp", ".icns", ".ico", ".dll", ".so",
    ".dylib", ".a", ".bin", ".zip", ".gz", ".pdf", ".ttf", ".woff", ".woff2",
)
LOCKFILES = {"bun.lock", "Cargo.lock", "Package.resolved", "bun.lockb"}

PRIVATE_SESSION = re.compile(
    r"\b(?:(?:t3-thread|devin|cursor)://|"
    r"https?://(?:(?:app|preview)\.devin\.ai/(?:desktop/)?sessions?/|"
    r"[\w.]+\.devin\.ai/api/presigned_proxy\?|"
    r"(?:app\.)?cursor\.com/(?:agents[/?]|background-agent\?[^\s]*\bbcId=)|"
    r"chatgpt\.com/codex/tasks/|claude\.ai/(?:chat|code/session)/))",
    re.IGNORECASE,
)
PERSONAL_PATH = re.compile(r"(?:/Users/tejas(?:/|\b)|C:\\Users\\tejas(?:\\|\b))")
MARKDOWN_LINK = re.compile(r"!?\[[^\]]*\]\(([^)\s]+)(?:\s+[\"'][^\"']*[\"'])?\)")
SKIP_PRIVATE_PATHS = {"script/check_public_history.py", "script/audit_repo.py"}


def repository_files(root):
    try:
        output = subprocess.check_output(
            ["git", "-C", str(root), "ls-files", "-z"], stderr=subprocess.DEVNULL
        )
        files = [name for name in output.decode("utf-8", errors="replace").split("\0") if name]
        if files:
            return files
    except (OSError, subprocess.CalledProcessError):
        pass
    files = []
    for path in sorted(root.rglob("*")):
        if not path.is_file():
            continue
        relative = path.relative_to(root)
        if any(part in SKIP_DIRS for part in relative.parts):
            continue
        files.append(relative.as_posix())
    return files


def read_text(path):
    try:
        return path.read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError):
        return None


def line_of(text, offset):
    return text.count("\n", 0, offset) + 1


def check_python(root, files, errors):
    for name in files:
        if not name.endswith(".py"):
            continue
        text = read_text(root / name)
        if text is None:
            continue
        try:
            compile(text, name, "exec")
        except SyntaxError as error:
            errors.append((name, error.lineno or 0, f"Python syntax error: {error.msg}"))


def check_shell(root, files, errors):
    if not shutil.which("bash"):
        return
    for name in files:
        if not name.endswith(".sh"):
            continue
        result = subprocess.run(
            ["bash", "-n", str(root / name)], capture_output=True, text=True, check=False
        )
        if result.returncode != 0:
            detail = (result.stderr.strip().splitlines() or ["bash -n failed"])[0]
            errors.append((name, 0, f"shell syntax error: {detail}"))


def check_json(root, files, errors):
    for name in files:
        base = Path(name).name
        if not name.endswith(".json") or base.startswith(("tsconfig", "jsconfig")):
            continue
        text = read_text(root / name)
        if text is None:
            continue
        try:
            json.loads(text)
        except json.JSONDecodeError as error:
            errors.append((name, error.lineno, f"invalid JSON: {error.msg}"))


def check_whitespace(root, files, errors):
    for name in files:
        base = Path(name).name
        if base in LOCKFILES or name.endswith(BINARY_EXTENSIONS):
            continue
        text = read_text(root / name)
        if text is None:
            continue
        if name.endswith(CODE_EXTENSIONS):
            for number, line in enumerate(text.splitlines(), 1):
                if line != line.rstrip(" \t"):
                    errors.append((name, number, "trailing whitespace"))
        if name.endswith(NEWLINE_EXTENSIONS) and text and not text.endswith("\n"):
            errors.append((name, 0, "missing final newline"))


def check_private_content(root, files, errors):
    for name in files:
        if name.startswith("Tests/") or name in SKIP_PRIVATE_PATHS:
            continue
        if name.endswith(BINARY_EXTENSIONS):
            continue
        text = read_text(root / name)
        if text is None:
            continue
        for pattern, message in (
            (PRIVATE_SESSION, "private coding-session or attachment link"),
            (PERSONAL_PATH, "personal home path"),
        ):
            for match in pattern.finditer(text):
                errors.append((name, line_of(text, match.start()), message))


def check_markdown_links(root, files, errors):
    for name in files:
        if not name.endswith(".md"):
            continue
        text = read_text(root / name)
        if text is None:
            continue
        for match in MARKDOWN_LINK.finditer(text):
            url = match.group(1)
            if url.startswith(("http://", "https://", "mailto:", "#", "app://", "file:", "data:")):
                continue
            target = urllib.parse.unquote(url.split("#")[0].split("?")[0])
            if not target or target.startswith("/"):
                continue
            if not (root / name).parent.joinpath(target).resolve().exists():
                errors.append((name, line_of(text, match.start()), f"broken link: {url}"))


def check_skills(root, files, errors):
    names = {}
    for name in files:
        parts = Path(name).parts
        if len(parts) != 4 or parts[0] != ".agents" or parts[1] != "skills" or parts[3] != "SKILL.md":
            continue
        text = read_text(root / name)
        if text is None:
            errors.append((name, 0, "unreadable skill"))
            continue
        lines = text.splitlines()
        if not lines or lines[0] != "---":
            errors.append((name, 1, "skill front matter must start with ---"))
            continue
        try:
            end = lines.index("---", 1)
        except ValueError:
            errors.append((name, 1, "skill front matter is missing its closing ---"))
            continue
        front = lines[1:end]
        keys = {line.split(":", 1)[0].strip() for line in front if ":" in line}
        for required in ("name", "description"):
            if required not in keys:
                errors.append((name, 1, f"skill front matter is missing {required}"))
        skill_name = next(
            (line.split(":", 1)[1].strip() for line in front if line.startswith("name:")), ""
        )
        if skill_name:
            if skill_name in names:
                errors.append((name, 1, f"duplicate skill name {skill_name} (also in {names[skill_name]})"))
            names[skill_name] = name


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", default=str(Path(__file__).resolve().parents[1]))
    args = parser.parse_args()
    root = Path(args.root).resolve()
    files = repository_files(root)
    errors = []
    check_python(root, files, errors)
    check_shell(root, files, errors)
    check_json(root, files, errors)
    check_whitespace(root, files, errors)
    check_private_content(root, files, errors)
    check_markdown_links(root, files, errors)
    check_skills(root, files, errors)
    for name, line, message in sorted(errors):
        location = f"{name}:{line}" if line else name
        print(f"{location}: {message}", file=sys.stderr)
    print(f"audit_repo.py: {len(errors)} errors, 0 warnings")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
