#!/usr/bin/env python3
"""forkd_run must return the same result with and without the daemon.

Without a daemon, forkd mcp spawns `forkd run` (a fresh VM per call). With one, it sends the command over a
connection it keeps to the sandbox's VM. Every call below must give an identical MCP result both ways.
Usage: tests/mcp/compare.py   (needs a built ./forkd, ./forkd-core and guest/)
"""

import json
import os
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
FORKD = os.path.join(ROOT, "forkd")

CALLS = [
    {"sandbox": "cmp", "command": "echo out; cat file.txt"},
    {"sandbox": "cmp", "command": "echo err >&2; exit 3"},
    {"sandbox": "cmp", "command": "echo a; echo b >&2; exit 0"},
    {"sandbox": "cmp", "command": "true"},
    {"sandbox": "cmp", "command": "head -c 150000 /dev/zero | tr '\\0' x; echo; head -c 120000 /dev/zero | tr '\\0' y >&2"},
    {"sandbox": "cmp", "command": "echo before; sleep 20", "timeout_seconds": 3},
    {"sandbox": "cmp", "command": "curl -s -m 5 https://example.com/ >/dev/null; echo curl=$?"},
    {"sandbox": "nosuch", "command": "true"},
    {"sandbox": "bad/name", "command": "true"},
]


def mcp_results(env):
    server = subprocess.Popen([FORKD, "mcp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=env, text=True)
    lines = [{"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}}]
    lines += [{"jsonrpc": "2.0", "id": i + 1, "method": "tools/call", "params": {"name": "forkd_run", "arguments": a}}
              for i, a in enumerate(CALLS)]
    out, _ = server.communicate("".join(json.dumps(l) + "\n" for l in lines), timeout=600)
    replies = {r["id"]: r for r in map(json.loads, out.splitlines())}
    return [replies[i + 1]["result"] for i in range(len(CALLS))]


def main():
    work = tempfile.mkdtemp(prefix="forkd-mcp-", dir="/tmp")
    env = dict(os.environ, FORKD_HOME=os.path.join(work, "home"))
    env.pop("FORKD_TRACE", None)
    os.makedirs(os.path.join(work, "repo"))
    with open(os.path.join(work, "repo", "file.txt"), "w") as f:
        f.write("hello from the workspace\n")
    subprocess.run([FORKD, "create", os.path.join(work, "repo"), "--name", "cmp"], check=True, stdout=subprocess.DEVNULL, env=env)
    try:
        cold = mcp_results(env)
        log = open(os.path.join(work, "daemon.log"), "w")
        daemon = subprocess.Popen([FORKD, "daemon", "--pool", "1"], stdout=log, stderr=log, env=env)
        try:
            for _ in range(300):
                if "warm VM ready" in open(os.path.join(work, "daemon.log")).read():
                    break
                time.sleep(0.1)
            held = mcp_results(env)
            reused = "gave a warm VM" in open(os.path.join(work, "daemon.log")).read()
        finally:
            daemon.terminate()
            daemon.wait()
    finally:
        shutil.rmtree(work, ignore_errors=True)

    failed = 0
    for args, a, b in zip(CALLS, cold, held):
        label = args["command"][:40] + ("" if args["sandbox"] == "cmp" else f"  (sandbox {args['sandbox']})")
        if a == b:
            print(f"ok    {label}")
        else:
            failed += 1
            print(f"FAIL  {label}\n      without daemon: {json.dumps(a)[:300]}\n      held connection: {json.dumps(b)[:300]}")
    if not reused:
        failed += 1
        print("FAIL  the daemon never handed out a VM, so the held-connection path wasn't exercised")
    print(f"\n{len(CALLS) - failed} same, {failed} different")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
