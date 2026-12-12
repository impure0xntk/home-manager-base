#!/usr/bin/env python3
"""Tests for the TOML taplo diff wrapper (taplo-diff.py).

Run: python3 test_taplo_diff.py

Drives the generic diff-lint runner with a registry that names the
TOML-side wrapper, so the full lane is covered: taplo's own diff
shape (ANSI colours, absolute `a//` headers, 0-based hunks) must
reach reviewdog as ordinary repo-relative hunks, findings must land
on added lines only, and the file bytes must stay untouched
(--check). Real taplo and reviewdog are required; the suite skips
silently when either is absent.
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
WRAPPER = HERE / "taplo-diff.py"
RUNNER = HERE.parent.parent / "ai" / "harness" / "hooks" / "diff-lint-check.py"
REVIEWDOG = os.environ.get("REVIEWDOG") or shutil.which("reviewdog")
if not REVIEWDOG:
    for candidate in sorted(Path("/nix/store").glob("*-reviewdog-*/bin/reviewdog")):
        if candidate.is_file():
            REVIEWDOG = str(candidate)
            break
TAPLO = shutil.which("taplo")
if not TAPLO:
    for candidate in sorted(Path("/nix/store").glob("*-taplo-*/bin/taplo")):
        if candidate.is_file():
            TAPLO = str(candidate)
            break

FAILURES: list[str] = []


def git(cwd: Path, *args: str) -> None:
    subprocess.run(
        ["git", "-C", str(cwd), *args], capture_output=True, timeout=60, check=True
    )


def check(name: str, condition: bool, detail: str = "") -> None:
    if condition:
        print(f"ok {name}")
    else:
        FAILURES.append(name)
        print(f"FAIL {name} {detail}")


def make_repo(files: dict[str, str]) -> tuple[tempfile.TemporaryDirectory, Path]:
    tmp = tempfile.TemporaryDirectory()
    repo = Path(tmp.name)
    git(repo, "init", "-q")
    git(repo, "config", "user.email", "t@example.com")
    git(repo, "config", "user.name", "t")
    git(repo, "config", "commit.gpgsign", "false")
    for name, content in files.items():
        path = repo / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content, encoding="utf-8")
    git(repo, "add", "-A")
    git(repo, "commit", "-qm", "base")
    return tmp, repo


def main() -> int:
    if not REVIEWDOG or not TAPLO or not WRAPPER.is_file() or not RUNNER.is_file():
        print("skip taplo suite (reviewdog/taplo/wrapper/runner not found)")
        return 0
    with tempfile.TemporaryDirectory() as tmp:
        tmp_path = Path(tmp)
        # Line 2 carries a pre-existing formatting violation
        # (b=2) on an untouched line; line 4 is the added
        # violation. The wrapper must rewrite taplo's 0-based
        # absolute-path diff before reviewdog sees it, and must
        # never rewrite the file (--check).
        tmp2, repo = make_repo({"a.toml": "a = 1\nb=2\nc = 3\n"})
        try:
            registry = tmp_path / "registry.json"
            registry.write_text(
                json.dumps(
                    {
                        "lanes": {
                            "toml-0": {
                                "extensions": [".toml"],
                                "command": [
                                    sys.executable,
                                    str(WRAPPER),
                                    "--taplo",
                                    TAPLO,
                                    "--repo",
                                    "{repo}",
                                    "{files}",
                                ],
                                "format": "diff",
                                "mode": "added",
                            }
                        }
                    }
                ),
                encoding="utf-8",
            )
            (repo / "a.toml").write_text("a = 1\nb=2\nc = 3\nd=4\n", encoding="utf-8")
            before = (repo / "a.toml").read_bytes()
            proc = subprocess.run(
                [
                    sys.executable,
                    str(RUNNER),
                    str(registry),
                    "--reviewdog",
                    str(REVIEWDOG),
                    "--repo",
                    str(repo),
                ],
                capture_output=True,
                check=False,
                timeout=120,
            )
            out = proc.stdout.decode("utf-8", "replace")
            check(
                "taplo-reports-added-only",
                "a.toml:4" in out and "a.toml:2" not in out,
                out + proc.stderr.decode(),
            )
            check("taplo-exit1", proc.returncode == 1, str(proc.returncode))
            check(
                "taplo-file-unchanged",
                (repo / "a.toml").read_bytes() == before,
                "wrapper rewrote the file",
            )
        finally:
            tmp2.cleanup()
    if FAILURES:
        print(f"{len(FAILURES)} failure(s): {', '.join(FAILURES)}")
        return 1
    print("all checks passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
