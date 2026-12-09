#!/usr/bin/env python3
"""Check incoming commits before publishing to the public repository."""

import argparse
import re
import subprocess
import sys


AGENT_IDENTITY = re.compile(r"\b(?:freebuff|codebuff)\b", re.IGNORECASE)
GENERATED_TRAILER = re.compile(
    r"^(?:Generated with (?:Freebuff|Codebuff)\b|"
    r"Co-authored-by:\s*(?:(?:Freebuff|Codebuff)(?:\[bot\])?\s*<|.*<noreply@codebuff\.com>))",
    re.IGNORECASE | re.MULTILINE,
)
PRIVATE_SESSION = re.compile(
    r"\b(?:(?:t3-thread|devin|cursor)://|"
    r"https?://(?:(?:app|preview)\.devin\.ai/(?:desktop/)?sessions?/|"
    r"[\w.]+\.devin\.ai/api/presigned_proxy\?|"
    r"(?:app\.)?cursor\.com/(?:agents[/?]|background-agent\?[^\s]*\bbcId=)|"
    r"chatgpt\.com/codex/tasks/|claude\.ai/(?:chat|code/session)/))",
    re.IGNORECASE,
)
WIP = re.compile(r"^WIP:\s*(?:freebuff|codebuff)/", re.IGNORECASE)
LOCAL_OVERRIDE_PATHS = (
    "Sources/QuotaBar/LocalOverrides",
    "Tests/QuotaBarTests/LocalOverrides",
    ":(exclude)Sources/QuotaBar/LocalOverrides/.gitignore",
    ":(exclude)Tests/QuotaBarTests/LocalOverrides/.gitignore",
)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("base", help="destination ref, e.g. origin/main")
    parser.add_argument("head", nargs="?", default="HEAD", help="incoming ref (default: HEAD)")
    args = parser.parse_args()

    def resolve(ref):
        return subprocess.check_output(
            ["git", "rev-parse", "--verify", "--end-of-options", ref + "^{commit}"], text=True
        ).strip()

    try:
        revisions = resolve(args.base) + ".." + resolve(args.head)
        raw = subprocess.check_output(
            ["git", "log", "-z", "--format=%h%x00%an%x00%ae%x00%s%x00%b", revisions, "--"]
        ).decode("utf-8", errors="replace")
        local_commits = subprocess.check_output(
            ["git", "log", "--full-history", "--diff-merges=first-parent", "--format=%h", revisions,
             "--", *LOCAL_OVERRIDE_PATHS],
            text=True,
        ).splitlines()
    except subprocess.CalledProcessError:
        print("Could not inspect the requested commit range.", file=sys.stderr)
        return 2

    fields = iter(raw.split("\0")[:-1])
    failed = bool(local_commits)
    for oid in local_commits:
        print(f"{oid}: local-only override path in public history", file=sys.stderr)
    for oid, author, email, subject, body in zip(fields, fields, fields, fields, fields):
        labels = []
        if WIP.search(subject) or AGENT_IDENTITY.search(author + " " + email):
            labels.append("FreeBuff/Codebuff author or WIP checkpoint; review provenance")
        if GENERATED_TRAILER.search(body):
            labels.append("generated attribution")
        if PRIVATE_SESSION.search(subject + "\n" + body):
            labels.append("private coding-session or attachment link")
        if labels:
            failed = True
            print(f"{oid}: {'; '.join(labels)}", file=sys.stderr)
    return int(failed)


if __name__ == "__main__":
    sys.exit(main())
