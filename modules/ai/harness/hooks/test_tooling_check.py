#!/usr/bin/env python3
"""End-to-end tests for the tooling-check post-edit verification hook.

Run: python3 test_tooling_check.py

Builds a temporary directory with a registry JSON naming fake syntax
lanes, and drives tooling-check.py through its hook payloads (stdin
JSON, Claude/PostToolUse and goose/jcode plain-text dialects). The
contract under test:

- PASS: lane runs clean -> no report, exit 0.
- FAIL: lane runs and finds a syntax error -> blocking report plus a
  `{"decision": "block"}` JSON on the PostToolUse channel, exit 0.
- SKIP: lane cannot run at all (missing tool / timeout) -> an explicit
  "verification skipped" line naming the lane, never silent, exit 0.
  A dead checker must not break the edit flow, but it must also never
  be indistinguishable from a verified file.
- Non-blocking lanes report findings as information, not blocks.
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).parent
RUNNER = HERE / "tooling-check.py"
PY = sys.executable

FAILURES: list[str] = []


def check(name: str, condition: bool, detail: str = "") -> None:
    if condition:
        print(f"ok {name}")
    else:
        FAILURES.append(name)
        print(f"FAIL {name} {detail}")


def write_registry(path: Path, syntax_command: list[str], blocking: bool = True) -> None:
    path.write_text(
        json.dumps(
            {
                "languages": {
                    "python": {
                        "extensions": [".py"],
                        "syntax": {"command": syntax_command, "blocking": blocking},
                    }
                }
            }
        ),
        encoding="utf-8",
    )


def run_hook(registry: Path, payload: dict, env_extra: dict | None = None) -> subprocess.CompletedProcess:
    env = dict(os.environ)
    if env_extra:
        env.update(env_extra)
    return subprocess.run(
        [PY, str(RUNNER), str(registry)],
        input=json.dumps(payload).encode("utf-8"),
        capture_output=True,
        timeout=60,
        check=False,
        env=env,
    )


def edit_payload(path: Path, event: str | None = "PostToolUse") -> dict:
    payload: dict = {
        "tool_name": "Edit",
        "tool_input": {"file_path": str(path)},
        "cwd": str(path.parent),
    }
    if event is not None:
        payload["hook_event_name"] = event
    return payload


def main() -> int:
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        good = root / "good.py"
        good.write_text("x = 1\n", encoding="utf-8")
        broken = root / "broken.py"
        broken.write_text("{\n", encoding="utf-8")

        py_compile = [PY, "-m", "py_compile", "{file}"]

        # PASS: clean file, blocking lane -> silent, exit 0.
        registry = root / "registry.json"
        write_registry(registry, py_compile)
        proc = run_hook(registry, edit_payload(good))
        check(
            "pass-silent-exit0",
            proc.returncode == 0
            and proc.stdout.strip() == b""
            and proc.stderr.strip() == b"",
            proc.stdout.decode() + proc.stderr.decode(),
        )

        # FAIL: broken file on the PostToolUse channel -> block decision
        # JSON on stdout, human report on stderr, still exit 0.
        proc = run_hook(registry, edit_payload(broken))
        out = proc.stdout.decode("utf-8", "replace")
        err = proc.stderr.decode("utf-8", "replace")
        decision = {}
        try:
            decision = json.loads(out) if out.strip() else {}
        except ValueError:
            decision = {}
        check(
            "fail-blocks-posttooluse",
            proc.returncode == 0
            and decision.get("decision") == "block"
            and "syntax check failed" in (decision.get("reason") or "")
            and "syntax check failed" in err,
            out + err,
        )

        # FAIL on the plain-text channel (goose AfterFileEdit): the
        # report goes to stdout as text, no JSON envelope.
        proc = run_hook(registry, edit_payload(broken, event="AfterFileEdit"))
        out = proc.stdout.decode("utf-8", "replace")
        check(
            "fail-plain-text-channel",
            proc.returncode == 0 and "syntax check failed" in out and "decision" not in out,
            out + proc.stderr.decode(),
        )

        # SKIP (unavailable): missing tool -> explicit skip line naming
        # the cause on both channels, exit 0, no block, no silence.
        write_registry(registry, ["/nonexistent/tool-xyz", "{file}"])
        proc = run_hook(registry, edit_payload(good))
        out = proc.stdout.decode("utf-8", "replace")
        err = proc.stderr.decode("utf-8", "replace")
        check(
            "skip-unavailable-posttooluse",
            proc.returncode == 0
            and "verification skipped" in err
            and "tool-xyz unavailable" in err
            and "decision" not in out,
            out + err,
        )
        proc = run_hook(registry, edit_payload(good, event="AfterFileEdit"))
        out = proc.stdout.decode("utf-8", "replace")
        check(
            "skip-unavailable-plain-channel",
            proc.returncode == 0 and "verification skipped" in out and "tool-xyz unavailable" in out,
            out + proc.stderr.decode(),
        )

        # SKIP (timeout): a checker that hangs is reported as a timeout,
        # not a failure, and does not block. The lane timeout is shrunk
        # via env so the test does not wait out the real 20s.
        write_registry(registry, [PY, "-c", "import time; time.sleep(30)", "{file}"])
        proc = run_hook(
            registry, edit_payload(good), env_extra={"TOOLING_CHECK_SYNTAX_TIMEOUT": "1"}
        )
        out = proc.stdout.decode("utf-8", "replace")
        err = proc.stderr.decode("utf-8", "replace")
        check(
            "skip-timeout-posttooluse",
            proc.returncode == 0
            and "verification skipped" in err
            and "timeout" in err
            and "decision" not in out
            and "syntax check failed" not in err,
            out + err,
        )

        # Non-blocking lane: a syntax error is informational only -
        # reported, but never a block decision.
        write_registry(registry, py_compile, blocking=False)
        proc = run_hook(registry, edit_payload(broken))
        out = proc.stdout.decode("utf-8", "replace")
        err = proc.stderr.decode("utf-8", "replace")
        check(
            "nonblocking-fail-informs",
            proc.returncode == 0 and "decision" not in out and err.strip() != "",
            out + err,
        )

        # UNCHECKED: no lane declares this extension. Distinct from
        # SKIP (a lane exists but could not run) and from PASS: the
        # file was never eligible, and the report says so by name.
        write_registry(registry, ["/nonexistent/tool-xyz", "{file}"])
        other = root / "notes.txt"
        other.write_text("hello\n", encoding="utf-8")
        proc = run_hook(registry, edit_payload(other))
        out = proc.stdout.decode("utf-8", "replace")
        err = proc.stderr.decode("utf-8", "replace")
        check(
            "unchecked-extension-reported",
            proc.returncode == 0
            and "no verification lane for" in err
            and "notes.txt" in err
            and "verification skipped" not in err
            and "decision" not in out,
            out + err,
        )

    if FAILURES:
        print(f"{len(FAILURES)} failure(s): {', '.join(FAILURES)}")
        return 1
    print("all checks passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
