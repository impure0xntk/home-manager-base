#!/usr/bin/env python3
"""Behavioural tests for the codex-pre-tool single-hook sequencer.

Run: python3 test_codex_pre_tool.py

Codex runs matching PreToolUse command hooks in PARALLEL, so rtk's
rewrite and fence's audit cannot live in two hooks: the audit would
judge the pre-rewrite command. codex-pre-tool.sh runs both stages in
one process instead. These tests drive it with a fake rtk (canned
Claude-envelope output per case) and a fake fence-audit (records the
command it was asked about, denies when told to), and pin the whole
decision table:

- rewrite, no decision        -> allow added
- rewrite + deny/ask/allow    -> decision preserved exactly
- no rewrite                  -> fence audits the original; output passthrough
- fence deny on rewritten cmd -> deny wins, no allow, original not run
- sandbox off (no audit arg)  -> rewrite only
"""

from __future__ import annotations

import json
import os
import stat
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).parent
HOOK = HERE / "codex-pre-tool.sh"

FAILURES: list[str] = []


def check(name: str, condition: bool, detail: str = "") -> None:
    if condition:
        print(f"ok {name}")
    else:
        FAILURES.append(name)
        print(f"FAIL {name} {detail}")


FAKE_RTK = r"""#!/usr/bin/env python3
import json, os, sys
sys.stdin.read()
case = os.environ.get("FAKE_RTK_CASE", "rewrite")
if case == "rewrite":
    print(json.dumps({"hookSpecificOutput": {
        "hookEventName": "PreToolUse",
        "updatedInput": {"command": "rtk git status"}}}))
elif case == "deny":
    print(json.dumps({"hookSpecificOutput": {
        "permissionDecision": "deny",
        "updatedInput": {"command": "rtk git status"}}}))
elif case == "ask":
    print(json.dumps({"hookSpecificOutput": {
        "permissionDecision": "ask",
        "updatedInput": {"command": "rtk git status"}}}))
elif case == "allow":
    print(json.dumps({"hookSpecificOutput": {
        "permissionDecision": "allow",
        "updatedInput": {"command": "rtk git status"}}}))
elif case == "top-deny":
    print(json.dumps({
        "permissionDecision": "deny",
        "updatedInput": {"command": "rtk git status"}}))
elif case == "none":
    pass
elif case == "empty-object":
    print("{}")
"""

FAKE_AUDIT = r"""#!/usr/bin/env python3
import json, os, sys
payload = json.loads(sys.stdin.read() or "{}")
cmd = (payload.get("tool_input") or {}).get("command", "")
seen = os.environ.get("FAKE_AUDIT_SEEN")
if seen:
    with open(seen, "a", encoding="utf-8") as fh:
        fh.write(cmd + "\n")
if os.environ.get("FAKE_AUDIT_DENY") == "1":
    print(json.dumps({
        "decision": "block",
        "reason": "denied by fake fence",
        "hookSpecificOutput": {
            "hookEventName": "PreToolUse",
            "permissionDecision": "deny",
            "permissionDecisionReason": "denied by fake fence"}}))
else:
    print("{}")
"""


def make_exe(path: Path, source: str) -> Path:
    path.write_text(source, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IEXEC)
    return path


def run_hook(
    rtk: Path,
    audit: Path | None,
    case: str,
    deny: bool = False,
    seen: Path | None = None,
) -> subprocess.CompletedProcess:
    argv = ["bash", str(HOOK), str(rtk)]
    if audit is not None:
        argv.append(str(audit))
    env = dict(os.environ)
    env["FAKE_RTK_CASE"] = case
    env["FAKE_AUDIT_DENY"] = "1" if deny else "0"
    if seen is not None:
        env["FAKE_AUDIT_SEEN"] = str(seen)
    payload = json.dumps(
        {"hook_event_name": "PreToolUse", "tool_name": "Bash",
         "tool_input": {"command": "git status"}, "cwd": "/tmp"}
    )
    return subprocess.run(
        argv, input=payload.encode("utf-8"), capture_output=True,
        timeout=60, check=False, env=env,
    )


def parse(proc: subprocess.CompletedProcess) -> dict:
    out = proc.stdout.decode("utf-8", "replace").strip()
    if not out:
        return {}
    try:
        return json.loads(out)
    except ValueError:
        return {"_raw": out}


def decision_of(doc: dict) -> str:
    hso = doc.get("hookSpecificOutput") or {}
    return hso.get("permissionDecision") or doc.get("permissionDecision") or ""


def main() -> int:
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        rtk = make_exe(root / "fake-rtk", FAKE_RTK)
        audit = make_exe(root / "fake-audit", FAKE_AUDIT)

        # rewrite with no decision -> allow added, rewritten cmd kept.
        proc = run_hook(rtk, audit, "rewrite")
        doc = parse(proc)
        check(
            "rewrite-adds-allow",
            proc.returncode == 0
            and decision_of(doc) == "allow"
            and ((doc.get("hookSpecificOutput") or {}).get("updatedInput") or {}).get("command") == "rtk git status",
            proc.stdout.decode() + proc.stderr.decode(),
        )

        # explicit decisions survive untouched.
        for case, expect in (("deny", "deny"), ("ask", "ask"), ("allow", "allow"), ("top-deny", "deny")):
            proc = run_hook(rtk, audit, case)
            doc = parse(proc)
            check(
                f"decision-preserved-{case}",
                proc.returncode == 0 and decision_of(doc) == expect,
                proc.stdout.decode() + proc.stderr.decode(),
            )

        # no rewrite: audit sees the ORIGINAL command, output passes.
        seen = root / "seen.txt"
        proc = run_hook(rtk, audit, "none", seen=seen)
        doc = parse(proc)
        check(
            "no-rewrite-audits-original",
            proc.returncode == 0
            and doc == {}
            and seen.read_text(encoding="utf-8").strip() == "git status",
            proc.stdout.decode() + proc.stderr.decode(),
        )

        # fence denies the REWRITTEN command: deny wins, no allow, and
        # the audit was asked about the rewritten string, not the original.
        seen2 = root / "seen2.txt"
        proc = run_hook(rtk, audit, "rewrite", deny=True, seen=seen2)
        doc = parse(proc)
        check(
            "fence-deny-rewritten-wins",
            proc.returncode == 0
            and decision_of(doc) == "deny"
            and seen2.read_text(encoding="utf-8").strip() == "rtk git status",
            proc.stdout.decode() + proc.stderr.decode(),
        )

        # sandbox off: no audit argument -> rewrite only, still allow.
        proc = run_hook(rtk, None, "rewrite", deny=True)
        doc = parse(proc)
        check(
            "no-audit-rewrite-only",
            proc.returncode == 0 and decision_of(doc) == "allow",
            proc.stdout.decode() + proc.stderr.decode(),
        )

        # empty-object rtk output passes through unchanged.
        proc = run_hook(rtk, audit, "empty-object")
        doc = parse(proc)
        check(
            "empty-object-passthrough",
            proc.returncode == 0 and doc == {},
            proc.stdout.decode() + proc.stderr.decode(),
        )

    if FAILURES:
        print(f"{len(FAILURES)} failure(s): {', '.join(FAILURES)}")
        return 1
    print("all checks passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
