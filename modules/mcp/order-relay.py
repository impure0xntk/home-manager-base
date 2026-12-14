"""Order-restoring relay in front of mcp-remote for rmcp Auto clients.

rmcp (mcpfs) in ClientLifecycleMode::Auto sends server/discover (id 0)
and, without waiting for the correlated -32601 that marks the server
legacy, immediately sends initialize (id 1). The hub answers over two
HTTP streams, so the id 0 error can arrive after the id 1 result.
rmcp's initialize wait rejects that late id 0 error as uncorrelated
(`expected id 1, error response carried 0`) and the mount aborts.

This relay spawns the backend command from MCP_ORDER_CMD (a JSON list),
relays requests parent->child untouched, and on the child->parent path
holds back the error response for the client's discovery request until
the initialize result has been delivered. The client is still in its
discover wait at that point (the initialize result it already holds
is buffered by the transport), so the held error classifies the
server as Legacy and the fallback proceeds, exactly as a well-ordered
stream would.

Verified against the live hub: with the hub answering initialize
first, plain forwarding fails with the uncorrelated error above, while
holding the id 0 error behind the id 1 result mounts successfully.
"""

import json
import os
import subprocess
import sys
import threading
import time

cmd = json.loads(os.environ["MCP_ORDER_CMD"])


def pump_in():
    try:
        for line in sys.stdin:
            try:
                child.stdin.write(line if line.endswith("\n") else line + "\n")
                child.stdin.flush()
            except (BrokenPipeError, OSError):
                break
    except (BrokenPipeError, OSError):
        pass
    try:
        child.stdin.close()
    except OSError:
        pass


child = subprocess.Popen(
    cmd,
    stdin=subprocess.PIPE,
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    text=True,
    bufsize=1,
)

threading.Thread(target=pump_in, daemon=True).start()
threading.Thread(
    target=lambda: [
        sys.stderr.buffer.write(chunk)
        for chunk in iter(lambda: child.stderr.read(4096), "")
    ],
    daemon=True,
).start()

held = []
released = False

for line in child.stdout:
    try:
        obj = json.loads(line)
    except ValueError:
        obj = None
    mid = obj.get("id") if isinstance(obj, dict) else None
    is_error = isinstance(obj, dict) and "error" in obj
    # Hold only the discover error (the lowest request id on a fresh
    # connection is rmcp's discover probe): everything until the
    # initialize result is kept, then flushed behind it.
    if not released and is_error and mid == 0 and isinstance(obj, dict) and "result" not in obj:
        held.append(line if line.endswith("\n") else line + "\n")
        continue
    sys.stdout.write(line if line.endswith("\n") else line + "\n")
    sys.stdout.flush()
    if not released and isinstance(obj, dict) and mid == 1 and "result" in obj:
        released = True
        time.sleep(0.05)
        for pending in held:
            sys.stdout.write(pending)
            sys.stdout.flush()
        held = []

for pending in held:
    sys.stdout.write(pending)
    sys.stdout.flush()

try:
    sys.exit(child.wait())
except OSError:
    sys.exit(1)
