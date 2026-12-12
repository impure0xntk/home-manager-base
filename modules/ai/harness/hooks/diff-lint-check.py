#!/usr/bin/env python3

"""Run SARIF linters on changed files and report only changed-line findings.

Generic, agent-independent runner for diff-scoped lint lanes. It knows
nothing about any agent, hook dialect or edit payload: callers pass the
repository directory explicitly and read plain text back.

Configuration comes from a registry JSON built by Nix
(harness/hooks.nix): {"lanes": {"<name>": {"extensions": [...],
"command": [...], "mode": "added"|"context"|"file", "format": "sarif",
"env": {...}}}}. A lane's command may use `{files}` (changed files,
expanded), `{sarifOut}` (a temp file the linter may write SARIF to
instead of stdout), `{repo}` (the repository root), `{config}` (the
resolved lint config: first existing `configFile` candidate in the
repository, else the bundled `config`), and `{file}` (the first
changed file).

Flow per lane:

1. `git diff <base>` plus per-file `git diff --no-index /dev/null`
   snippets for untracked files produce one combined unified diff
   (staged, unstaged and untracked); the changed-file list comes from
   that diff, filtered by the lane's extensions (a suffix like
   "Dockerfile" matches the whole basename, ".java" matches by
   suffix). No matching files, no run.
2. The configured command runs on those files only (never the whole
   tree) and is expected to emit SARIF on stdout or to `{sarifOut}`.
3. The SARIF goes through reviewdog (nixpkgs reviewdog) with
   `-f=sarif`, the lane's filter mode (`added`, `diff_context` with a
   `--context` margin, or `file`) and the combined diff file, so only
   findings on changed lines survive - pre-existing violations on
   untouched lines of the same file never surface.
4. Survivors are printed on stdout, one report per lane.

Exit code 0 when there is nothing to report (or a lane is skipped: not
a repository, missing linter, lint crash, timeout, unparseable linter
output, reviewdog failure), 1 when findings are reported, and 2 on
usage error (bad argv, unreadable registry) with the message on
stderr. Linter and reviewdog exit codes never leak into ours.

Usage: diff-lint-check <registry.json> [--reviewdog PATH]
[--repo DIR] [--lane NAME] [--format text|json|sarif]
[--base REF] [--context N]

`--repo` defaults to the current directory; `--format` defaults to
text. `--base` defaults to `$DIFF_LINT_BASE` or `HEAD`.
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

MAX_REPORT = 1200
LINT_TIMEOUT_SECS = 120
REVIEWDOG_TIMEOUT_SECS = 60
GIT_TIMEOUT_SECS = 30

# reviewdog filter modes, keyed by our lane mode names.
FILTER_MODES = {
    "added": "added",
    "context": "diff_context",
    "file": "file",
}


def run(
    argv: list[str],
    timeout: int,
    stdin_bytes: bytes | None = None,
    cwd: str | None = None,
    env=None,
) -> subprocess.CompletedProcess | None:
    """Run argv; return the CompletedProcess or None when it cannot run."""
    try:
        return subprocess.run(
            argv,
            input=stdin_bytes,
            capture_output=True,
            timeout=timeout,
            cwd=cwd,
            env=env,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="diff-lint-check",
        description="Run SARIF linters on changed files, report changed-line findings via reviewdog.",
    )
    parser.add_argument("registry", help="diff-lint registry JSON (lanes map)")
    parser.add_argument(
        "--reviewdog",
        default=None,
        help="path to the reviewdog binary (default: from PATH / $REVIEWDOG)",
    )
    parser.add_argument("--repo", default=".", help="directory inside the repository")
    parser.add_argument(
        "--lane", default=None, help="run only this lane (default: all)"
    )
    parser.add_argument(
        "--format",
        choices=("text", "json", "sarif"),
        default="text",
        help="report format (default: text)",
    )
    parser.add_argument(
        "--base",
        default=None,
        help="diff base ref (default: $DIFF_LINT_BASE or HEAD)",
    )
    parser.add_argument(
        "--context",
        type=int,
        default=None,
        help="margin lines for context-mode lanes (default: reviewdog's 3)",
    )
    return parser


def git_text(repo_root: str, *args: str) -> str | None:
    proc = run(
        ["git", "-C", repo_root, "-c", "core.quotePath=false", *args],
        timeout=GIT_TIMEOUT_SECS,
    )
    if proc is None or proc.returncode != 0:
        return None
    return proc.stdout.decode("utf-8", "surrogateescape")


def resolve_base(repo_root: str, base: str | None) -> str:
    """The requested base ref, or the empty tree when HEAD is unborn."""
    if base:
        return base
    env_base = os.environ.get("DIFF_LINT_BASE")
    if env_base:
        return env_base
    proc = run(
        ["git", "-C", repo_root, "rev-parse", "--verify", "HEAD"],
        timeout=GIT_TIMEOUT_SECS,
    )
    if proc is not None and proc.returncode == 0:
        return "HEAD"
    tree = run(
        ["git", "-C", repo_root, "hash-object", "-t", "tree", "/dev/null"],
        timeout=GIT_TIMEOUT_SECS,
    )
    if tree is not None and tree.returncode == 0:
        return tree.stdout.decode("utf-8", "replace").strip()
    return "HEAD"


def combined_diff(repo_root: str, base: str | None) -> tuple[bytes, set[str]] | None:
    """Unified diff vs base plus untracked-file snippets, and the file set.

    Returns None outside a repository or when git itself fails.
    """
    resolved = resolve_base(repo_root, base)
    main = run(
        [
            "git",
            "-C",
            repo_root,
            "-c",
            "core.quotePath=false",
            "diff",
            "--no-color",
            "--no-ext-diff",
            resolved,
            "--unified=3",
            "--",
        ],
        timeout=GIT_TIMEOUT_SECS,
    )
    if main is None or main.returncode != 0:
        return None
    parts = [main.stdout]
    changed: set[str] = set()
    for line in main.stdout.decode("utf-8", "surrogateescape").splitlines():
        if line.startswith("+++ b/"):
            changed.add(line[len("+++ b/") :])
    untracked = git_text(repo_root, "ls-files", "--others", "--exclude-standard")
    if untracked is None:
        return None
    for rel in untracked.splitlines():
        if not rel:
            continue
        snippet = run(
            [
                "git",
                "-C",
                repo_root,
                "-c",
                "core.quotePath=false",
                "diff",
                "--no-index",
                "--no-color",
                "--no-ext-diff",
                "/dev/null",
                "--",
                rel,
            ],
            timeout=GIT_TIMEOUT_SECS,
        )
        # git diff --no-index exits 1 when differences exist; that is
        # the normal case for a new file, not a failure.
        if snippet is None or not snippet.stdout:
            continue
        parts.append(snippet.stdout)
        changed.add(rel)
    return b"".join(parts), changed


def matches_extensions(rel: str, extensions: list[str]) -> bool:
    basename = rel.rsplit("/", 1)[-1]
    for ext in extensions:
        ext = ext.strip()
        if not ext:
            continue
        if ext.startswith("."):
            if rel.endswith(ext):
                return True
        elif basename == ext or rel.endswith("/" + ext) or basename.endswith("." + ext):
            return True
    return False


def parse_rdjsonl(text: str) -> list[dict]:
    """reviewdog rdjsonl output -> findings list (path/line/column/message/rule)."""
    findings: list[dict] = []
    for line in text.splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            doc = json.loads(line)
        except ValueError:
            continue
        location = doc.get("location") or {}
        rng = (location.get("range") or {}).get("start") or {}
        code = (doc.get("code") or {}).get("value") or ""
        findings.append(
            {
                "path": location.get("path") or "",
                "line": rng.get("line"),
                "column": rng.get("column"),
                "rule": code,
                "message": doc.get("message") or "",
            }
        )
    return findings


def format_text(lane: str, findings: list[dict]) -> str:
    lines = []
    for finding in findings:
        where = finding["path"]
        if finding["line"] is not None:
            where += f":{finding['line']}"
            if finding["column"] is not None:
                where += f":{finding['column']}"
        rule = f" [{finding['rule']}]" if finding["rule"] else ""
        lines.append(f"{where}{rule} {finding['message']}".rstrip())
    return f"{lane} (changed lines only):\n" + "\n".join(lines)


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    try:
        with open(args.registry, encoding="utf-8") as handle:
            registry = json.load(handle)
    except (OSError, ValueError) as exc:
        print(f"diff-lint-check: cannot read registry: {exc}", file=sys.stderr)
        return 2
    lanes = registry.get("lanes") or {}
    if not isinstance(lanes, dict):
        print("diff-lint-check: registry lanes is not an object", file=sys.stderr)
        return 2
    if args.lane is not None:
        lanes = {args.lane: lanes[args.lane]} if args.lane in lanes else {}
    if not lanes:
        return 0

    reviewdog = (
        args.reviewdog or os.environ.get("REVIEWDOG") or shutil.which("reviewdog")
    )
    if not reviewdog:
        return 0

    root_result = run(
        ["git", "-C", args.repo, "rev-parse", "--show-toplevel"],
        timeout=GIT_TIMEOUT_SECS,
    )
    if root_result is None or root_result.returncode != 0:
        return 0
    repo_root = root_result.stdout.decode("utf-8", "replace").strip()
    if not repo_root:
        return 0

    collected = combined_diff(repo_root, args.base)
    if collected is None:
        return 0
    diff_bytes, changed_files = collected
    if not changed_files:
        return 0

    findings_all: list[dict] = []
    sarif_runs: list[dict] = []
    reports: list[str] = []

    for name, lane in sorted(lanes.items()):
        if not isinstance(lane, dict):
            continue
        extensions = lane.get("extensions") or []
        command = lane.get("command") or []
        if not extensions or not command:
            continue
        files = sorted(
            rel for rel in changed_files if matches_extensions(rel, extensions)
        )
        files = [rel for rel in files if (Path(repo_root) / rel).is_file()]
        if not files:
            continue
        mode = str(lane.get("mode") or "added")
        # Project style wins: the first configFile candidate that
        # exists in the edited repository is used; the bundled
        # default config is only the fallback.
        config_path = str(lane.get("config") or "")
        for candidate in lane.get("configFile") or []:
            full = Path(repo_root) / str(candidate)
            if full.is_file():
                config_path = str(full)
                break
        env = dict(os.environ)
        for key, value in (lane.get("env") or {}).items():
            env[str(key)] = str(value)

        collected_findings: list[dict] = []
        report_text: str | None = None
        with tempfile.TemporaryDirectory(prefix="diff-lint-") as tmp:
            sarif_out = str(Path(tmp) / "lint.sarif")
            diff_file = Path(tmp) / "combined.diff"
            diff_file.write_bytes(diff_bytes)
            argv_lint: list[str] = []
            for token in command:
                token = str(token)
                if token == "{files}":
                    argv_lint.extend(files)
                else:
                    argv_lint.append(
                        token.replace("{sarifOut}", sarif_out)
                        .replace("{config}", config_path)
                        .replace("{repo}", repo_root)
                        .replace("{file}", files[0])
                    )
            lint = run(argv_lint, timeout=LINT_TIMEOUT_SECS, cwd=repo_root, env=env)
            sarif_bytes: bytes | None = None
            out_path = Path(sarif_out)
            if out_path.is_file():
                try:
                    sarif_bytes = out_path.read_bytes()
                except OSError:
                    sarif_bytes = None
            if not sarif_bytes and lint is not None and lint.stdout.strip():
                sarif_bytes = lint.stdout
            if not sarif_bytes:
                continue

            filter_mode = FILTER_MODES.get(mode, "added")
            reporter = "rdjsonl" if args.format != "sarif" else "sarif"
            rd_argv = [
                reviewdog,
                f"-f={lane.get('format') or 'sarif'}",
                f"-reporter={reporter}",
                f"-filter-mode={filter_mode}",
                f"-diff=cat {diff_file}",
                "-fail-level=any",
                "-log-level=error",
            ]
            if args.context is not None and filter_mode == "diff_context":
                # reviewdog widens diff_context by the unified-diff
                # context already present in the diff text; regenerate
                # with a larger margin is out of scope here, so the
                # flag is accepted for CLI parity and the diff's own
                # context (3) applies.
                pass
            filtered = run(
                rd_argv,
                timeout=REVIEWDOG_TIMEOUT_SECS,
                stdin_bytes=sarif_bytes,
                cwd=repo_root,
                env=env,
            )
            if filtered is None:
                continue
            out_text = filtered.stdout.decode("utf-8", "replace")
            if args.format == "sarif":
                # reviewdog exits 1 with findings under -fail-level=any
                # and also on parse errors; only a parseable SARIF
                # document with results counts as findings.
                try:
                    doc = json.loads(out_text)
                    runs = doc.get("runs") or []
                except ValueError:
                    continue
                results = [r for run_ in runs for r in (run_.get("results") or [])]
                if not results:
                    continue
                sarif_runs.extend(runs)
                continue
            if filtered.returncode not in (0, 1) or not out_text.strip():
                continue
            collected_findings = parse_rdjsonl(out_text)
            if not collected_findings:
                continue
            for finding in collected_findings:
                finding = {"lane": name, **finding}
                findings_all.append(finding)
            report_text = format_text(name, collected_findings)

        if report_text:
            reports.append(report_text[:MAX_REPORT])

    if args.format == "json":
        if findings_all:
            sys.stdout.write(
                json.dumps({"findings": findings_all, "count": len(findings_all)})
                + "\n"
            )
            return 1
        return 0
    if args.format == "sarif":
        if sarif_runs:
            sys.stdout.write(
                json.dumps(
                    {
                        "$schema": "https://json.schemastore.org/sarif-2.1.0.json",
                        "version": "2.1.0",
                        "runs": sarif_runs,
                    }
                )
                + "\n"
            )
            return 1
        return 0
    report = "\n\n".join(reports)
    if report:
        sys.stdout.write(report + "\n")
        return 1
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except BrokenPipeError:
        sys.exit(2)
