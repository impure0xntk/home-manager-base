"""Transparent stdio MCP proxy that filters one backend's tools/list.

Spawns the backend command from MCP_FILTER_CMD (a JSON list), relays
JSON-RPC lines in both directions, and drops tools named by the
comma-separated MCP_FILTER_INCLUDE / MCP_FILTER_EXCLUDE lists from
tools/list responses. Everything else (calls, notifications, unknown
shapes) passes through untouched.
"""

import json
import os
import subprocess
import sys
import threading

cmd = json.loads(os.environ["MCP_FILTER_CMD"])


def parse_names(key):
    return {name for name in os.environ.get(key, "").split(",") if name}


include = parse_names("MCP_FILTER_INCLUDE")
exclude = parse_names("MCP_FILTER_EXCLUDE")

child = subprocess.Popen(
    cmd,
    stdin=subprocess.PIPE,
    stdout=subprocess.PIPE,
    text=True,
    bufsize=1,
)

pending = {}
pending_lock = threading.Lock()


def feed_child():
    try:
        for line in sys.stdin:
            try:
                obj = json.loads(line)
            except ValueError:
                obj = None
            if isinstance(obj, dict) and "id" in obj and "method" in obj:
                with pending_lock:
                    pending[obj["id"]] = obj["method"]
            child.stdin.write(line if line.endswith("\n") else line + "\n")
            child.stdin.flush()
    except (BrokenPipeError, OSError):
        pass
    try:
        child.stdin.close()
    except OSError:
        pass


def filter_tools(obj):
    changed = False
    items = obj if isinstance(obj, list) else [obj]
    for item in items:
        if not isinstance(item, dict) or "id" not in item or "result" not in item:
            continue
        with pending_lock:
            method = pending.pop(item["id"], None)
        if method != "tools/list":
            continue
        result = item.get("result")
        if not isinstance(result, dict):
            continue
        tools = result.get("tools")
        if not isinstance(tools, list):
            continue
        kept = [
            tool
            for tool in tools
            if isinstance(tool, dict)
            and (not include or tool.get("name") in include)
            and tool.get("name") not in exclude
        ]
        if len(kept) != len(tools):
            result["tools"] = kept
            changed = True
    return changed


def feed_parent():
    try:
        for line in child.stdout:
            try:
                obj = json.loads(line)
            except ValueError:
                sys.stdout.write(line)
                sys.stdout.flush()
                continue
            if filter_tools(obj):
                sys.stdout.write(json.dumps(obj) + "\n")
            else:
                sys.stdout.write(line if line.endswith("\n") else line + "\n")
            sys.stdout.flush()
    except (BrokenPipeError, OSError):
        pass


threading.Thread(target=feed_child, daemon=True).start()
feed_parent()
try:
    child.stdin.close()
except OSError:
    pass
sys.exit(child.wait())
