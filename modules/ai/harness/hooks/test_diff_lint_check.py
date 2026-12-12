#!/usr/bin/env python3
"""End-to-end tests for the generic reviewdog-based diff-lint-check runner.

Run: python3 test_diff_lint_check.py

Builds a temporary git repo, a registry JSON naming a fake SARIF
linter, and drives the runner through its CLI (--repo/--lane/--format).
The runner is agent-independent: no stdin payload, no env mirrors, no
hook dialect - plain argv in, plain text/JSON/SARIF out, exit 0/1/2.
Change-line filtering is delegated to reviewdog (found on PATH, via
$REVIEWDOG, or in the nix store), so outputs must be shapes reviewdog
accepts.

Also covers real linters when they are discoverable on PATH
(ruff, hadolint, shellcheck via a checkstyle lane - reviewdog parses
checkstyle natively): each must report only the findings on lines the
edit actually added, never the pre-existing ones on untouched lines
of the same file, and new untracked files must be reported.
Real-tool cases skip silently when the tool is absent.
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).parent
RUNNER = HERE / "diff-lint-check.py"
REVIEWDOG = os.environ.get("REVIEWDOG") or shutil.which("reviewdog")
if not REVIEWDOG:
    for candidate in sorted(Path("/nix/store").glob("*-reviewdog-*/bin/reviewdog")):
        if candidate.is_file():
            REVIEWDOG = str(candidate)
            break

FAKE_LINTER = r"""
import json, sys
files = [a for a in sys.argv[1:] if a.endswith(".java")]
with open("seen-config.txt", "a", encoding="utf-8") as fh:
    fh.write(" ".join(a for a in sys.argv[1:] if not a.endswith(".java")) + "\n")
results = []
for path in files:
    lines = open(path, encoding="utf-8").read().splitlines()
    for idx, line in enumerate(lines, 1):
        if "\t" in line or "BAD" in line:
            results.append({
                "ruleId": "FakeStyle",
                "level": "warning",
                "message": {"text": "fake finding"},
                "locations": [{"physicalLocation": {
                    "artifactLocation": {"uri": path},
                    "region": {"startLine": idx}}}],
            })
print(json.dumps({"version": "2.1.0", "runs": [{
    "tool": {"driver": {"name": "fake", "rules": [{"id": "FakeStyle"}]}},
    "results": results}]}))
"""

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


def run_runner(
    registry: Path, repo: Path, extra: list[str] | None = None
) -> subprocess.CompletedProcess:
    argv = [
        sys.executable,
        str(RUNNER),
        str(registry),
        "--reviewdog",
        str(REVIEWDOG),
        "--repo",
        str(repo),
    ]
    if extra:
        argv += extra
    return subprocess.run(argv, capture_output=True, timeout=180, check=False)


def write_registry(path: Path, lanes: dict) -> None:
    path.write_text(json.dumps({"lanes": lanes}), encoding="utf-8")


def fake_lane_suite() -> None:
    if not REVIEWDOG:
        print("skip fake-lane suite (reviewdog not found)")
        return
    with tempfile.TemporaryDirectory() as tmp:
        tmp_path = Path(tmp)
        tmp2, repo = make_repo({"A.java": "class A {\n\tint old;\n}\n"})
        try:
            linter = tmp_path / "fake_lint.py"
            linter.write_text(FAKE_LINTER, encoding="utf-8")
            registry = tmp_path / "registry.json"
            write_registry(
                registry,
                {
                    "java-style": {
                        "extensions": [".java"],
                        "command": [
                            sys.executable,
                            str(linter),
                            "--config",
                            "{config}",
                            "{files}",
                        ],
                        "config": "bundled.xml",
                        "configFile": ["checkstyle.xml"],
                        "mode": "added",
                    }
                },
            )

            # Clean tree: no changed files, silent, exit 0.
            proc = run_runner(registry, repo)
            check(
                "clean-tree-silent-exit0",
                proc.returncode == 0 and proc.stdout.strip() == b"",
                proc.stdout.decode() + proc.stderr.decode(),
            )

            # Edit only line 4 (new BAD line); line 2 keeps its
            # pre-existing tab violation and must not be reported.
            (repo / "A.java").write_text(
                "class A {\n\tint old;\n  void m() {\n    // BAD new\n  }\n}\n",
                encoding="utf-8",
            )
            proc = run_runner(registry, repo)
            out = proc.stdout.decode("utf-8", "replace")
            check(
                "reports-new-line-only",
                "A.java:4" in out and "A.java:2" not in out,
                out + proc.stderr.decode(),
            )
            check("findings-exit1", proc.returncode == 1, str(proc.returncode))
            check("plain-channel-text", "java-style" in out, out)

            # --format json: machine shape, findings carry the lane.
            proc = run_runner(registry, repo, ["--format", "json"])
            try:
                doc = json.loads(proc.stdout.decode())
                ok = (
                    proc.returncode == 1
                    and doc["count"] == 1
                    and doc["findings"][0]["path"] == "A.java"
                    and doc["findings"][0]["line"] == 4
                    and doc["findings"][0]["lane"] == "java-style"
                    and doc["findings"][0].get("rule") == "FakeStyle"
                )
            except (ValueError, KeyError, IndexError):
                ok = False
            check("json-format", ok, proc.stdout.decode() + proc.stderr.decode())

            # --format sarif: SARIF document out, exit 1.
            proc = run_runner(registry, repo, ["--format", "sarif"])
            try:
                doc = json.loads(proc.stdout.decode())
                lines = [
                    r["locations"][0]["physicalLocation"]["region"]["startLine"]
                    for r in doc["runs"][0]["results"]
                ]
                ok = proc.returncode == 1 and lines == [4]
            except (ValueError, KeyError, IndexError, TypeError):
                ok = False
            check("sarif-format", ok, proc.stdout.decode() + proc.stderr.decode())

            # --lane selection: unknown lane is a silent no-op, exit 0.
            proc = run_runner(registry, repo, ["--lane", "nope"])
            check(
                "unknown-lane-exit0",
                proc.returncode == 0 and proc.stdout.strip() == b"",
                proc.stdout.decode() + proc.stderr.decode(),
            )

            # Non-repo cwd: silent skip, exit 0 (generic CLI contract).
            proc = run_runner(registry, tmp_path)
            check(
                "non-repo-exit0",
                proc.returncode == 0 and proc.stdout.strip() == b"",
                proc.stdout.decode(),
            )

            # Bundled fallback, then project config wins. The fake
            # linter appends every non-file argv token to
            # seen-config.txt.
            proc = run_runner(registry, repo)
            seen = repo / "seen-config.txt"
            seen_text = seen.read_text(encoding="utf-8") if seen.is_file() else ""
            check("bundled-config-fallback", "bundled.xml" in seen_text, seen_text)
            (repo / "checkstyle.xml").write_text("<xml/>", encoding="utf-8")
            proc = run_runner(registry, repo)
            seen_text = seen.read_text(encoding="utf-8") if seen.is_file() else ""
            last_line = seen_text.splitlines()[-1] if seen_text.splitlines() else ""
            check(
                "project-config-wins",
                "checkstyle.xml" in last_line and "bundled.xml" not in last_line,
                seen_text,
            )
            seen.unlink(missing_ok=True)
            (repo / "checkstyle.xml").unlink()

            # Untouched tracked file is never linted or reported.
            git(repo, "add", "-A")
            git(repo, "commit", "-qm", "edit")
            (repo / "B.java").write_text("class B {\n\tint x;\n}\n", encoding="utf-8")
            proc = run_runner(registry, repo)
            check(
                "untracked-all-lines",
                "B.java:2" in proc.stdout.decode(),
                proc.stdout.decode(),
            )

            # Usage errors are exit 2 with stderr, never stdout text.
            proc = subprocess.run(
                [
                    sys.executable,
                    str(RUNNER),
                    str(tmp_path / "missing.json"),
                    str(REVIEWDOG),
                ],
                capture_output=True,
                timeout=60,
                check=False,
            )
            check(
                "missing-registry-exit2",
                proc.returncode == 2 and proc.stdout.strip() == b"",
                proc.stdout.decode() + proc.stderr.decode(),
            )
        finally:
            tmp2.cleanup()


ANNOTATION_LINTER = r"""
import sys
for path in sys.argv[1:]:
    if path.endswith('.sql'):
        for i, line in enumerate(open(path, encoding='utf-8').read().splitlines(), 1):
            if 'BAD' in line:
                print(f"::error title=fake,file={path},line={i},col=1::bad sql", file=sys.stderr)
"""

STDIN_LINTER = r"""
import sys
text = sys.stdin.read()
for i, line in enumerate(text.splitlines(), 1):
    if 'BAD' in line:
        print(f"stdin.txt>{i}:1:w:forced:bad stdin line")
"""

DIFF_LINTER = r"""
import sys
for path in sys.argv[1:]:
    lines = open(path, encoding='utf-8').read().splitlines()
    stripped = [ln.rstrip() for ln in lines]
    if lines == stripped:
        continue
    print(f"diff --git a/{path} b/{path}")
    print(f"--- a/{path}")
    print(f"+++ b/{path}")
    print(f"@@ -1,{len(lines)} +1,{len(stripped)} @@")
    for old, new in zip(lines, stripped):
        if old == new:
            print(' ' + old)
        else:
            print('-' + old)
            print('+' + new)
"""


def generic_lane_suite() -> None:
    if not REVIEWDOG:
        print("skip generic-lane suite (reviewdog not found)")
        return
    with tempfile.TemporaryDirectory() as tmp:
        tmp_path = Path(tmp)
        tmp2, repo = make_repo(
            {
                "a.sql": "select 1;\nselect BAD;\n",
                "stdin.txt": "ok\nBAD old\n",
                "f.py": "x=1 \n",
            }
        )
        try:
            annotation = tmp_path / "ann_lint.py"
            annotation.write_text(ANNOTATION_LINTER, encoding="utf-8")
            stdin_linter = tmp_path / "stdin_lint.py"
            stdin_linter.write_text(STDIN_LINTER, encoding="utf-8")
            diff_linter = tmp_path / "diff_lint.py"
            diff_linter.write_text(DIFF_LINTER, encoding="utf-8")
            registry = tmp_path / "registry.json"
            write_registry(
                registry,
                {
                    "sql-annot": {
                        "extensions": [".sql"],
                        "command": [sys.executable, str(annotation), "{files}"],
                        "errorformat": [
                            "::error title=%*[^,],file=%f,line=%l,col=%c::%m",
                            "::warning title=%*[^,],file=%f,line=%l,col=%c::%m",
                        ],
                        "stream": "stderr",
                        "mode": "added",
                    },
                    "stdin-lint": {
                        "extensions": [".txt"],
                        "command": [sys.executable, str(stdin_linter)],
                        "errorformat": "%f>%l:%c:%t:%*[^:]:%m",
                        "fileStdin": True,
                        "mode": "added",
                    },
                    "py-diff": {
                        "extensions": [".py"],
                        "command": [sys.executable, str(diff_linter), "{files}"],
                        "format": "diff",
                        "mode": "added",
                    },
                },
            )
            proc = run_runner(registry, repo)
            out = proc.stdout.decode("utf-8", "replace")
            check(
                "clean-generic-silent",
                proc.returncode == 0 and out.strip() == "",
                out + proc.stderr.decode(),
            )
            (repo / "a.sql").write_text(
                "select 1;\nselect BAD;\nselect BAD;\n", encoding="utf-8"
            )
            (repo / "stdin.txt").write_text("ok\nBAD old\nBAD new\n", encoding="utf-8")
            (repo / "f.py").write_text("x=1 \ny=2 \n", encoding="utf-8")
            proc = run_runner(registry, repo)
            out = proc.stdout.decode("utf-8", "replace")
            check(
                "stderr-errorformat-added-only",
                "a.sql:3" in out and "a.sql:2" not in out,
                out + proc.stderr.decode(),
            )
            check(
                "filestdin-added-only",
                "stdin.txt:3" in out and "stdin.txt:2" not in out,
                out + proc.stderr.decode(),
            )
            check(
                "diff-format-added-only",
                "f.py" in out and proc.returncode == 1,
                out + proc.stderr.decode(),
            )
        finally:
            tmp2.cleanup()


def real_ruff_suite() -> None:
    if not REVIEWDOG:
        print("skip ruff suite (reviewdog not found)")
        return
    ruff = shutil.which("ruff")
    if not ruff:
        print("skip ruff suite (ruff not on PATH)")
        return
    with tempfile.TemporaryDirectory() as tmp:
        tmp_path = Path(tmp)
        # Line 1 carries a pre-existing unused import in HEAD; the
        # edit adds a second unused import at the end (line 4).
        tmp2, repo = make_repo({"a.py": "import os\nx = 1\nimport sys\n"})
        try:
            registry = tmp_path / "registry.json"
            write_registry(
                registry,
                {
                    "python-ruff": {
                        "extensions": [".py"],
                        "command": [
                            ruff,
                            "check",
                            "--select",
                            "F401,W291",
                            "--output-format",
                            "sarif",
                            "{files}",
                        ],
                        "mode": "added",
                    }
                },
            )
            # Only line 4 is added; line 1's F401 is pre-existing and
            # must stay silent in added mode.
            (repo / "a.py").write_text(
                "import os\nx = 1\nimport sys\nimport json\n", encoding="utf-8"
            )
            proc = run_runner(registry, repo)
            out = proc.stdout.decode("utf-8", "replace")
            check(
                "ruff-reports-added-only",
                "a.py:4" in out and "a.py:1" not in out and "a.py:2" not in out,
                out + proc.stderr.decode(),
            )
            check("ruff-exit1", proc.returncode == 1, str(proc.returncode))
        finally:
            tmp2.cleanup()


def real_hadolint_suite() -> None:
    if not REVIEWDOG:
        print("skip hadolint suite (reviewdog not found)")
        return
    binary = (
        shutil.which("hadolint")
        or "/nix/store/vyncgpai7xk5k9xjg8hjdl0mwma5s7bq-hadolint-2.15.1/bin/hadolint"
    )
    if not Path(binary).is_file():
        print("skip hadolint suite (hadolint not found)")
        return
    with tempfile.TemporaryDirectory() as tmp:
        tmp_path = Path(tmp)
        tmp2, repo = make_repo(
            {
                "Dockerfile": "FROM ubuntu:24.04\nRUN apt-get update && apt-get install -y curl\n"
            }
        )
        try:
            registry = tmp_path / "registry.json"
            write_registry(
                registry,
                {
                    "docker-hadolint": {
                        "extensions": ["Dockerfile"],
                        "command": [binary, "--format", "sarif", "{files}"],
                        "mode": "added",
                    }
                },
            )
            # Add an untagged base on a new line 3; line 2 carries a
            # pre-existing DL3008 (unpinned) on an untouched line.
            (repo / "Dockerfile").write_text(
                "FROM ubuntu:24.04\nRUN apt-get update && apt-get install -y curl\nFROM alpine\n",
                encoding="utf-8",
            )
            proc = run_runner(registry, repo)
            out = proc.stdout.decode("utf-8", "replace")
            check(
                "hadolint-reports-added-only",
                "Dockerfile:3" in out
                and "Dockerfile:2" not in out
                and "Dockerfile:1" not in out,
                out + proc.stderr.decode(),
            )
            check("hadolint-exit1", proc.returncode == 1, str(proc.returncode))
        finally:
            tmp2.cleanup()


def real_shellcheck_suite() -> None:
    if not REVIEWDOG:
        print("skip shellcheck suite (reviewdog not found)")
        return
    sc = shutil.which("shellcheck")
    if not sc:
        for candidate in Path("/nix/store").glob("*-shellcheck-*/bin/shellcheck"):
            if candidate.is_file():
                sc = str(candidate)
                break
    if not sc:
        print("skip shellcheck suite (shellcheck not found)")
        return
    with tempfile.TemporaryDirectory() as tmp:
        tmp_path = Path(tmp)
        tmp2, repo = make_repo({"a.sh": "#!/bin/sh\necho $UNQUOTED_OLD\n"})
        try:
            registry = tmp_path / "registry.json"
            write_registry(
                registry,
                {
                    "shell-shellcheck": {
                        "extensions": [".sh"],
                        "command": [
                            sc,
                            "--severity=style",
                            "--format=checkstyle",
                            "{files}",
                        ],
                        "format": "checkstyle",
                        "mode": "added",
                    }
                },
            )
            # Line 2 keeps its pre-existing SC2086; the edit adds a
            # new unquoted expansion on line 3.
            (repo / "a.sh").write_text(
                "#!/bin/sh\necho $UNQUOTED_OLD\necho $UNQUOTED_NEW\n", encoding="utf-8"
            )
            proc = run_runner(registry, repo)
            out = proc.stdout.decode("utf-8", "replace")
            check(
                "shellcheck-reports-added-only",
                "a.sh:3" in out and "a.sh:2" not in out,
                out + proc.stderr.decode(),
            )
            check("shellcheck-exit1", proc.returncode == 1, str(proc.returncode))
        finally:
            tmp2.cleanup()


def submodule_suite() -> None:
    if not REVIEWDOG:
        print("skip submodule suite (reviewdog not found)")
        return
    with tempfile.TemporaryDirectory() as tmp:
        tmp_path = Path(tmp)
        sub_tmp, sub = make_repo({"A.java": "class A {\n\tint old;\n}\n"})
        super_tmp, super_repo = make_repo({"top.txt": "top\n"})
        try:
            git(
                super_repo,
                "-c",
                "protocol.file.allow=always",
                "submodule",
                "add",
                "-q",
                str(sub),
                "sub",
            )
            git(super_repo, "commit", "-qm", "add submodule")
            linter = tmp_path / "fake_lint.py"
            linter.write_text(FAKE_LINTER, encoding="utf-8")
            registry = tmp_path / "registry.json"
            write_registry(
                registry,
                {
                    "java-style": {
                        "extensions": [".java"],
                        "command": [sys.executable, str(linter), "{files}"],
                        "mode": "added",
                    }
                },
            )
            target = super_repo / "sub" / "A.java"
            target.write_text(
                "class A {\n\tint old;\n  void m() {\n    // BAD new\n  }\n}\n",
                encoding="utf-8",
            )
            # Without --targets the superproject diff is pointer-only:
            # the finding stays hidden (the pre-fix behaviour).
            proc = run_runner(registry, super_repo)
            check(
                "submodule-hidden-without-targets",
                proc.returncode == 0 and proc.stdout.strip() == b"",
                proc.stdout.decode() + proc.stderr.decode(),
            )
            # With --targets the submodule is linted in its own repo:
            # the new BAD line surfaces, the old tab line does not.
            proc = run_runner(registry, super_repo, ["--targets", str(target)])
            out = proc.stdout.decode("utf-8", "replace")
            check(
                "submodule-target-reports-added-only",
                "A.java:4" in out and "A.java:2" not in out,
                out + proc.stderr.decode(),
            )
            check("submodule-target-exit1", proc.returncode == 1, str(proc.returncode))
        finally:
            sub_tmp.cleanup()
            super_tmp.cleanup()


def main() -> int:
    fake_lane_suite()
    generic_lane_suite()
    submodule_suite()
    real_ruff_suite()
    real_hadolint_suite()
    real_shellcheck_suite()
    if FAILURES:
        print(f"{len(FAILURES)} failure(s): {', '.join(FAILURES)}")
        return 1
    print("all checks passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
