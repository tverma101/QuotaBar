#!/usr/bin/env python3
"""Signs and publishes QuotaBar's macOS update feed.

  check-version VERSION --current latest.json     refuse a version that is not newer
  sign ARCHIVE --key-file KEY.pem                 write ARCHIVE.sig (base64 ECDSA P-256 over SHA-256)
  publish VERSION --archive ZIP --feed-dir DIR --source-commit SHA
                                                  verify, then push the archive and feed together
"""

import argparse
import base64
import json
import re
import subprocess
import tempfile
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
REPOSITORY = "tverma101/QuotaBar"
ARCHIVE_PATH = "macos/quick-update/QuotaBar-macos.zip"
FEED_PATH = "macos/latest.json"
MINIMUM_SYSTEM_VERSION = "15.0"
MAX_ARCHIVE_BYTES = 100 * 1024 * 1024
VERSION = re.compile(r"(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:-beta\.([1-9]\d*))?")


class UpdateError(Exception):
    pass


def version_key(text):
    match = VERSION.fullmatch(text)
    if not match:
        raise UpdateError(f"Not a QuotaBar version: {text}")
    major, minor, patch, beta = match.groups()
    # A release outranks its betas.
    return int(major), int(minor), int(patch), float("inf") if beta is None else int(beta)


def check_version(version, feed_file):
    key = version_key(version)
    if not feed_file.exists():
        return  # The first macOS update creates the feed.
    current = json.loads(feed_file.read_text())["version"]
    if key <= version_key(current):
        raise UpdateError(f"{version} must be newer than the offered version {current}")


def installer_public_key():
    match = re.search(r'^PUBLIC_KEY="([A-Za-z0-9+/]+=*)"$', (ROOT / "script/install.sh").read_text(), re.M)
    if not match:
        raise UpdateError("script/install.sh has no update key")
    return match.group(1)


def sign(archive, key_file):
    signature = subprocess.run(
        ["openssl", "dgst", "-sha256", "-sign", str(key_file), str(archive)], check=True, capture_output=True
    ).stdout
    Path(f"{archive}.sig").write_text(base64.b64encode(signature).decode() + "\n")


def verify(archive, signature, public_key):
    with tempfile.TemporaryDirectory() as folder:
        key = Path(folder, "key.pem")
        key.write_text(f"-----BEGIN PUBLIC KEY-----\n{public_key}\n-----END PUBLIC KEY-----\n")
        raw = Path(folder, "signature")
        raw.write_bytes(base64.b64decode(signature, validate=True))
        result = subprocess.run(
            ["openssl", "dgst", "-sha256", "-verify", str(key), "-signature", str(raw), str(archive)],
            capture_output=True,
        )
    if result.returncode != 0:
        raise UpdateError("The archive signature does not match the key in script/install.sh")


def build_feed(version, signature, archive_commit, source_commit, published):
    for commit in (archive_commit, source_commit):
        if not re.fullmatch(r"[0-9a-f]{40}", commit):
            raise UpdateError("Full commit IDs are required")
    return {
        "version": version,
        "notes": f"QuotaBar {version}. Source: https://github.com/{REPOSITORY}/commit/{source_commit}",
        "pub_date": published,
        "minimum_system_version": MINIMUM_SYSTEM_VERSION,
        "url": f"https://raw.githubusercontent.com/{REPOSITORY}/{archive_commit}/{ARCHIVE_PATH}",
        "signature": signature,
    }


def publish(version, archive, feed_dir, source_commit, public_key=None):
    feed_file = feed_dir / FEED_PATH
    check_version(version, feed_file)
    if archive.stat().st_size > MAX_ARCHIVE_BYTES:
        raise UpdateError("The archive exceeds GitHub's 100 MiB file limit")
    signature = Path(f"{archive}.sig").read_text().strip()
    verify(archive, signature, public_key or installer_public_key())

    def git(*args):
        identity = ["-c", "user.name=github-actions[bot]",
                    "-c", "user.email=41898282+github-actions[bot]@users.noreply.github.com"]
        return subprocess.run(["git", "-C", str(feed_dir), *identity, *args],
                              check=True, capture_output=True, text=True).stdout.strip()

    target = feed_dir / ARCHIVE_PATH
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_bytes(archive.read_bytes())
    git("add", "--", ARCHIVE_PATH)
    git("commit", "-m", f"Store macOS app for {version}", "-m", f"Built from {source_commit}")
    published = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    feed = build_feed(version, signature, git("rev-parse", "HEAD"), source_commit, published)
    feed_file.write_text(json.dumps(feed, indent=2) + "\n")
    git("add", "--", FEED_PATH)
    git("commit", "-m", f"Offer {version} to macOS updates")
    # One fast-forward push publishes both commits, so the feed never names a missing archive.
    git("push", "origin", "HEAD:refs/heads/update-feed")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    checking = commands.add_parser("check-version")
    checking.add_argument("version")
    checking.add_argument("--current", type=Path, required=True)
    signing = commands.add_parser("sign")
    signing.add_argument("archive", type=Path)
    signing.add_argument("--key-file", type=Path, required=True)
    publishing = commands.add_parser("publish")
    publishing.add_argument("version")
    publishing.add_argument("--archive", type=Path, required=True)
    publishing.add_argument("--feed-dir", type=Path, required=True)
    publishing.add_argument("--source-commit", required=True)
    args = parser.parse_args()
    try:
        if args.command == "check-version":
            check_version(args.version, args.current)
        elif args.command == "sign":
            sign(args.archive, args.key_file)
            verify(args.archive, Path(f"{args.archive}.sig").read_text().strip(), installer_public_key())
        else:
            publish(args.version, args.archive, args.feed_dir, args.source_commit)
    except UpdateError as error:
        raise SystemExit(f"error: {error}")


if __name__ == "__main__":
    main()
