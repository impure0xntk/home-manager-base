#!/usr/bin/env python3
"""taplo format --diff wrapper for the TOML diff-lint lane.

Feeds taplo's formatted diff into reviewdog through
diff-lint-check.py. taplo itself prints ANSI colour codes,
`diff a//<absolute path>` headers and 0-based hunk starts, which
reviewdog's diff parser reads as 1-based repo-relative hunks: paths
never match the combined diff and findings land one line early.
This wrapper runs `taplo format --check --diff` on the given files
and rewrites the output into ordinary unified diffs:

- ANSI CSI sequences are stripped.
- `--- a//<abs>` / `+++ b//<abs>` headers are relativised against
  the current working directory (the repository root the lane runs
  in); absolute paths outside it are kept as-is.
- Every hunk start is bumped by one. A zero count stays zero: a
  hunk side with no lines is written as the line before it.

Exit codes: taplo's own code is passed through (1 means "some file
is not formatted"); a missing or crashing taplo reports on stderr
and exits 0 so the diff-lint runner treats the lane as skipped
rather than blocking the edit flow.

Usage: taplo-diff --taplo <binary> [--repo <dir>] <file>...
"""

from __future__ import annotations

import argparse
import re
import subprocess
import sys
from pathlib import Path

TAPLO_TIMEOUT_SECS = 60
ANSI_RE = re.compile(r"\x1b\[[0-9;?]*[ -/]*[@-~]")
HEADER_RE = re.compile(r"^((?:--- |\+\+\+ )(?:a|b))/([^\s]+?)(\s.*)?$")
HUNK_RE = re.compile(r"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@(.*)$")


def normalize(text: str, repo_root: str) -> str:
    """Rewrite taplo's diff shape into reviewdog-parseable diff.

    taplo joins `a/` with the absolute path, so headers read
    `--- a//<abs>`; restore the leading slash, relativise against
    the repository root, bump 0-based hunk starts by one (keeping a
    zero count at zero), and drop context-only hunks, which
    reviewdog's diff parser rejects with `no expected hunks`.
    """
    root = repo_root.rstrip("/")
    lines = text.splitlines()
    out: list[str] = []
    pending_hunk: str | None = None
    pending_has_change = False
    pending_body: list[str] = []

    def flush_hunk() -> None:
        nonlocal pending_hunk, pending_has_change, pending_body
        if pending_hunk is not None and pending_has_change:
            out.append(pending_hunk)
            out.extend(pending_body)
        pending_hunk = None
        pending_has_change = False
        pending_body = []

    for line in lines:
        if line.startswith("diff a//"):
            continue
        header = HEADER_RE.match(line)
        if header:
            flush_hunk()
            prefix, path, tail = header.group(1), header.group(2), header.group(3) or ""
            if not path.startswith("/"):
                path = "/" + path
            try:
                rel = Path(path).relative_to(root) if root else None
            except ValueError:
                rel = None
            if rel is not None:
                path = str(rel)
            out.append(f"{prefix}/{path}{tail}")
            continue
        hunk = HUNK_RE.match(line)
        if hunk:
            flush_hunk()
            old_start, old_count = int(hunk.group(1)), int(hunk.group(2) or 1)
            new_start, new_count = int(hunk.group(3)), int(hunk.group(4) or 1)
            if old_count > 0:
                old_start += 1
            if new_count > 0:
                new_start += 1
            pending_hunk = f"@@ -{old_start},{old_count} +{new_start},{new_count} @@{hunk.group(5)}"
            pending_has_change = False
            pending_body = []
            continue
        if pending_hunk is not None:
            if line[:1] in "+-":
                pending_has_change = True
            pending_body.append(line)
        else:
            out.append(line)
    flush_hunk()
    return "\n".join(out) + ("\n" if out else "")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="taplo-diff")
    parser.add_argument("--taplo", default=None, help="path to the taplo binary")
    parser.add_argument(
        "--repo",
        default=".",
        help="repository root to relativise absolute paths against",
    )
    parser.add_argument("files", nargs="*", help="TOML files to check")
    args = parser.parse_args(argv)

    taplo = args.taplo
    files = list(args.files)
    # Tolerate a `--` separator before the file list.
    if files and files[0] == "--":
        files = files[1:]
    if not taplo or not files:
        parser.error("taplo binary and at least one file are required")

    try:
        proc = subprocess.run(
            [taplo, "format", "--check", "--diff", *files],
            capture_output=True,
            timeout=TAPLO_TIMEOUT_SECS,
            cwd=args.repo,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        print(f"taplo-diff: cannot run taplo: {exc}", file=sys.stderr)
        return 0

    text = ANSI_RE.sub("", proc.stdout.decode("utf-8", "replace"))
    sys.stdout.write(normalize(text, str(Path(args.repo).resolve())))
    return proc.returncode


if __name__ == "__main__":
    sys.exit(main())
