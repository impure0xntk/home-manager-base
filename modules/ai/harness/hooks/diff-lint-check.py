#!/usr/bin/env python3

"""Run structured linters on changed files and report only changed-line findings.

Generic, agent-independent runner for diff-scoped lint lanes. It knows
nothing about any agent, hook dialect or edit payload: callers pass the
repository directory explicitly and read plain text back.

Configuration comes from a registry JSON built by Nix
(harness/hooks.nix): {"lanes": {"<name>": {"extensions": [...],
"command": [...], "mode": "added"|"context"|"file", "format": "sarif",
"errorformat": "...", "env": {...}}}}. A lane's command may use
`{files}` (changed files, expanded), `{sarifOut}` (a temp file the
linter may write its diagnostics to instead of stdout; for SARIF
lanes) or `{out}` (a temp file a formatter lane may write a unified
diff to), `{repo}` (the repository root), `{config}` (the resolved
lint config: first existing `configFile` candidate in the repository,
else the bundled `config`), and `{file}` (the first changed file).

Flow per lane:

1. `git diff <base>` plus per-file `git diff --no-index /dev/null`
   snippets for untracked files produce one combined unified diff
   (staged, unstaged and untracked); the changed-file list comes from
   that diff, filtered by the lane's extensions (a suffix like
   "Dockerfile" matches the whole basename, ".java" matches by
   suffix). No matching files, no run.
2. The configured command runs on those files only (never the whole
   tree) and is expected to emit diagnostics in the lane's declared
   reviewdog format on stdout (or to `{sarifOut}` / `{out}`), or to
   stderr when the lane declares `"stream": "stderr"` (sqruff's
   github-annotation output).
3. The diagnostics go through reviewdog (nixpkgs reviewdog) with the
   lane's format (or errorformat), the lane's filter mode (`added`,
   `diff_context` with a `--context` margin, or `file`) and the
   combined diff file, so only findings on changed lines survive -
   pre-existing violations on untouched lines of the same file never
   surface. Formatter-style lanes declare format `diff` and emit a
   unified diff of their own; reviewdog keeps the hunks that touch
   added lines.
4. Survivors are printed on stdout, one report per lane.

A lane may also declare `"fileStdin": true` for tools whose stdin
lane lints a single file at a time (statix `--stdin`): the command
then runs once per changed file with the file's bytes on stdin
(`{file}` becomes the current file) and each run's output is a
separate reviewdog input, filtered against the same combined diff.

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
        description="Run structured linters on changed files, report changed-line findings via reviewdog.",
    )
    parser.add_argument("registry", help="diff-lint registry JSON (lanes map)")
    parser.add_argument(
        "--reviewdog",
        default=None,
        help="path to the reviewdog binary (default: from PATH / $REVIEWDOG)",
    )
    parser.add_argument("--repo", default=".", help="directory inside the repository")
    parser.add_argument(
        "--targets",
        nargs="+",
        default=None,
        help=(
            "file(s) the edit touched, given as extra --targets values or a "
            "comma-separated list; each target's own repository (submodules "
            "included) is linted independently. Without it, only --repo's "
            "repository is linted."
        ),
    )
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


def repo_toplevel(path: str) -> str | None:
    proc = run(
        ["git", "-C", path, "rev-parse", "--show-toplevel"],
        timeout=GIT_TIMEOUT_SECS,
    )
    if proc is None or proc.returncode != 0:
        return None
    root = proc.stdout.decode("utf-8", "replace").strip()
    return root or None


def resolve_repositories(repo_arg: str, targets: list[str] | None) -> list[str]:
    """Repositories to lint: each target's own toplevel, else --repo's.

    A file inside a submodule resolves to the submodule root, so the
    superproject's pointer-only diff never hides its findings. Targets
    outside any repository contribute nothing.
    """
    roots: list[str] = []
    seen: set[str] = set()

    def add(root: str | None) -> None:
        if root and root not in seen:
            seen.add(root)
            roots.append(root)

    if targets:
        for raw in targets:
            for target in raw.split(","):
                target = target.strip()
                if not target:
                    continue
                directory = target if os.path.isdir(target) else os.path.dirname(target) or "."
                add(repo_toplevel(directory))
        if roots:
            return roots
    add(repo_toplevel(repo_arg))
    return roots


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


def reviewdog_argv_for(
    reviewdog: str,
    lane_format: str,
    errorformat: str | list[str] | None,
    reporter: str,
    filter_mode: str,
    diff_file: Path,
) -> list[str]:
    argv = [reviewdog]
    if errorformat:
        formats = [errorformat] if isinstance(errorformat, str) else list(errorformat)
        for fmt in formats:
            argv.append(f"-efm={fmt}")
    else:
        argv.append(f"-f={lane_format}")
    argv += [
        f"-reporter={reporter}",
        f"-filter-mode={filter_mode}",
        f"-diff=cat {diff_file}",
        "-fail-level=any",
        "-log-level=error",
    ]
    return argv


def expand_command(
    command: list[str],
    current_file: str,
    bucket: list[str],
    out_path: Path,
    config_path: str,
    repo_root: str,
) -> list[str]:
    built: list[str] = []
    for token in command:
        token = str(token)
        if token == "{files}":
            built.extend(bucket)
        else:
            built.append(
                token.replace("{sarifOut}", str(out_path))
                .replace("{out}", str(out_path))
                .replace("{config}", config_path)
                .replace("{repo}", repo_root)
                .replace("{file}", current_file)
            )
    return built


def collect_findings(
    raw: bytes | None,
    reviewdog_argv: list[str],
    repo_root: str,
    env,
    lane_name: str,
    report_format: str,
    findings_all: list[dict],
    collected_findings: list[dict],
    sarif_runs: list[dict],
) -> bool:
    """Feed one diagnostics blob through reviewdog.

    Returns True when it produced findings. In sarif report mode only
    a parseable SARIF document with results counts; other modes parse
    rdjsonl back into findings (and lane-tagged copies for JSON).
    """
    if not raw:
        return False
    filtered = run(
        reviewdog_argv,
        timeout=REVIEWDOG_TIMEOUT_SECS,
        stdin_bytes=raw,
        cwd=repo_root,
        env=env,
    )
    if filtered is None:
        return False
    out_text = filtered.stdout.decode("utf-8", "replace")
    if report_format == "sarif":
        try:
            doc = json.loads(out_text)
            runs = doc.get("runs") or []
        except ValueError:
            return False
        results = [r for run_ in runs for r in (run_.get("results") or [])]
        if not results:
            return False
        sarif_runs.extend(runs)
        return True
    if filtered.returncode not in (0, 1) or not out_text.strip():
        return False
    found = parse_rdjsonl(out_text)
    if not found:
        return False
    for finding in found:
        findings_all.append({"lane": lane_name, **finding})
    collected_findings.extend(found)
    return True


def read_out_file(out_path: Path) -> bytes | None:
    if not out_path.is_file():
        return None
    try:
        return out_path.read_bytes()
    except OSError:
        return None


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

    repo_roots = resolve_repositories(args.repo, args.targets)
    if not repo_roots:
        return 0

    findings_all: list[dict] = []
    sarif_runs: list[dict] = []
    reports: list[str] = []

    for repo_root in repo_roots:
        collected = combined_diff(repo_root, args.base)
        if collected is None:
            continue
        diff_bytes, changed_files = collected
        if not changed_files:
            continue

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
                out_path = Path(tmp) / "lint.out"
                diff_file = Path(tmp) / "combined.diff"
                diff_file.write_bytes(diff_bytes)
                stream = str(lane.get("stream") or "stdout")
                lane_format = str(lane.get("format") or "sarif")
                errorformat = lane.get("errorformat")
                file_stdin = bool(lane.get("fileStdin"))
                filter_mode = FILTER_MODES.get(mode, "added")
                reporter = "rdjsonl" if args.format != "sarif" else "sarif"

                reviewdog_argv = reviewdog_argv_for(
                    reviewdog, lane_format, errorformat, reporter, filter_mode, diff_file
                )

                if file_stdin:
                    # One linter run per file, file bytes on stdin. Each
                    # run's diagnostics are filtered independently so a
                    # tool that only accepts a single stdin file (statix)
                    # still scopes findings to the file it linted.
                    for rel in files:
                        try:
                            payload = (Path(repo_root) / rel).read_bytes()
                        except OSError:
                            continue
                        lint = run(
                            expand_command(
                                command, rel, [rel], out_path, config_path, repo_root
                            ),
                            timeout=LINT_TIMEOUT_SECS,
                            stdin_bytes=payload,
                            cwd=repo_root,
                            env=env,
                        )
                        raw = read_out_file(out_path)
                        out_path.unlink(missing_ok=True)
                        if not raw and lint is not None:
                            raw = lint.stderr if stream == "stderr" else lint.stdout
                        collect_findings(
                            raw,
                            reviewdog_argv,
                            repo_root,
                            env,
                            name,
                            args.format,
                            findings_all,
                            collected_findings,
                            sarif_runs,
                        )
                else:
                    lint = run(
                        expand_command(
                            command, files[0], files, out_path, config_path, repo_root
                        ),
                        timeout=LINT_TIMEOUT_SECS,
                        cwd=repo_root,
                        env=env,
                    )
                    raw_bytes = read_out_file(out_path)
                    if not raw_bytes and lint is not None:
                        raw_bytes = lint.stderr if stream == "stderr" else lint.stdout
                    if raw_bytes:
                        collect_findings(
                            raw_bytes,
                            reviewdog_argv,
                            repo_root,
                            env,
                            name,
                            args.format,
                            findings_all,
                            collected_findings,
                            sarif_runs,
                        )
                if collected_findings:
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
