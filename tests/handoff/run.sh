#!/bin/sh
# The first command on a freshly assigned VM must see the sandbox's workspace: it starts in /workspace, a file there
# has the contents the host wrote, and a script from there runs. Through the daemon with a pool of 2, four ways: plain
# run, forkd mcp, the children of a fork (first commands in parallel), and batches of creates whose first commands
# run at once so the pool drains and refills. Each runs against ./forkd, then against a build that hands the share
# to a warm VM 300 ms late, so the guest's first mount comes before the share: the case that happens rarely by
# chance when the host is busy. No network.
# usage: tests/handoff/run.sh [iterations per variant]   (default 20; needs a built ./forkd and guest/)
set -u
cd "$(dirname "$0")/../.."
N=${1:-20}
WORK=$(mktemp -d /tmp/forkd-handoff.XXXXXX)
DAEMON=
trap '[ -n "$DAEMON" ] && kill $DAEMON 2>/dev/null; wait 2>/dev/null; rm -rf "$WORK"' EXIT
mkdir -p "$WORK/late"
clang -O2 -Wall forkd.c run.c -o "$WORK/late/forkd"
clang -fobjc-arc -Wall -DLATE_SHARE_MS=300 -framework Foundation -framework Virtualization -framework Network -framework Security forkd.m run.c -o "$WORK/late/forkd-core"
codesign -s - --entitlements forkd.entitlements -f "$WORK/late/forkd-core" 2>/dev/null
ln -s "$PWD/guest" "$WORK/late/guest"

# Prints "ok", or what the guest saw. T is the token the host wrote into probe.txt.
PROBE='if [ "$(pwd)" = /workspace ] && [ "$(cat probe.txt 2>&1)" = "$T" ] && [ "$(sh probe.sh 2>&1)" = "probe ran $T" ]; then
    echo ok
else
    echo "pwd: $(pwd)"; echo "probe.txt: $(cat probe.txt 2>&1)"; echo "probe.sh: $(sh probe.sh 2>&1)"
    echo "ls -la /workspace:"; ls -la /workspace 2>&1; echo "mounts:"; cat /proc/mounts
fi'
export PROBE
# repo <name> <token>: a fresh repo holding probe.txt and probe.sh; prints its path
repo() {
    dir=$WORK/repo-$1
    mkdir -p "$dir"
    printf '%s\n' "$2" > "$dir/probe.txt"
    echo 'echo "probe ran $(cat probe.txt)"' > "$dir/probe.sh"
    echo "$dir"
}

# judge <variant> <sandbox> <output file>
judge() {
    if [ "$(cat "$3")" = ok ]; then
        passed=$((passed + 1))
    else
        failed=$((failed + 1))
        echo "FAIL  $label $1: first command in $2 didn't see its workspace"
        sed 's/^/      /' "$3"
        echo "      init's console lines, newest pool VM logs first:"
        ls -t "$FORKD_HOME"/pool/vm-*.log 2>/dev/null | head -3 | while read -r log; do
            echo "      $log:"; grep '^init:' "$log" | tail -5 | sed 's/^/        /'
        done
    fi
}

probe_run() { "$FORKD" run "$1" -- sh -c "T=$2; $PROBE" > "$WORK/out-$1" 2>&1; }

mcp_probe() {
    T=$2 SANDBOX=$1 python3 - "$FORKD" > "$WORK/out-$1" <<'PY'
import json, os, subprocess, sys
probe = "T=%s; %s" % (os.environ["T"], os.environ["PROBE"])
lines = [{"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {}},
         {"jsonrpc": "2.0", "id": 1, "method": "tools/call",
          "params": {"name": "forkd_run", "arguments": {"sandbox": os.environ["SANDBOX"], "command": probe}}}]
out = subprocess.run([sys.argv[1], "mcp"], input="".join(json.dumps(l) + "\n" for l in lines),
                     capture_output=True, text=True, timeout=120).stdout
texts = {r["id"]: r["result"]["content"][0]["text"] for r in map(json.loads, out.splitlines()) if r["id"]}
text = texts.get(1, "no reply")
print("ok" if text.startswith("exit code: 0") and text.split("\n", 1)[1].strip() == "ok" else text)
PY
}

# suite <label> <forkd>: a fresh FORKD_HOME and daemon, then the four variants
suite() {
    label=$1 FORKD=$2
    export FORKD_HOME=$WORK/home-$label
    "$FORKD" daemon --pool 2 > "$WORK/daemon-$label.log" 2>&1 &
    DAEMON=$!
    for _ in $(seq 1 100); do grep -q "warm VM ready" "$WORK/daemon-$label.log" && break; sleep 0.1; done
    passed=0 failed=0
    for i in $(seq 1 "$N"); do
        t=plain-$i-$$
        "$FORKD" create "$(repo "p$i" $t)" --name "p$i" >/dev/null 2>&1
        probe_run "p$i" "$t"
        judge plain "p$i" "$WORK/out-p$i"
        "$FORKD" rm --force "p$i" >/dev/null 2>&1
    done
    echo "$label plain run: $passed passed, $failed failed"
    total_passed=$((total_passed + passed)) total_failed=$((total_failed + failed)) passed=0 failed=0

    for i in $(seq 1 "$N"); do
        t=mcp-$i-$$
        "$FORKD" create "$(repo "m$i" $t)" --name "m$i" >/dev/null 2>&1
        mcp_probe "m$i" "$t"
        judge mcp "m$i" "$WORK/out-m$i"
        "$FORKD" rm --force "m$i" >/dev/null 2>&1
    done
    echo "$label forkd mcp: $passed passed, $failed failed"
    total_passed=$((total_passed + passed)) total_failed=$((total_failed + failed)) passed=0 failed=0

    # a fork's children are 4 first commands; N/4 forks give N of them
    for i in $(seq 1 $(( (N + 3) / 4 ))); do
        t=fork-$i-$$
        "$FORKD" create "$(repo "f$i" $t)" --name "f$i" >/dev/null 2>&1
        "$FORKD" run "f$i" -- true >/dev/null 2>&1
        "$FORKD" fork "f$i" -n 4 >/dev/null 2>&1
        pids=
        for c in 1 2 3 4; do probe_run "f$i-$c" "$t" & pids="$pids $!"; done
        wait $pids
        for c in 1 2 3 4; do judge fork "f$i-$c" "$WORK/out-f$i-$c"; done
        "$FORKD" rm --force "f$i" "f$i-1" "f$i-2" "f$i-3" "f$i-4" >/dev/null 2>&1
    done
    echo "$label fork -n 4: $passed passed, $failed failed"
    total_passed=$((total_passed + passed)) total_failed=$((total_failed + failed)) passed=0 failed=0

    # 4 creates back to back, then their first commands at once: more than the pool holds
    for i in $(seq 1 $(( (N + 3) / 4 ))); do
        for c in 1 2 3 4; do "$FORKD" create "$(repo "b$i-$c" b$i-$c-$$)" --name "b$i-$c" >/dev/null 2>&1; done
        pids=
        for c in 1 2 3 4; do probe_run "b$i-$c" "b$i-$c-$$" & pids="$pids $!"; done
        wait $pids
        for c in 1 2 3 4; do judge batch "b$i-$c" "$WORK/out-b$i-$c"; done
        "$FORKD" rm --force "b$i-1" "b$i-2" "b$i-3" "b$i-4" >/dev/null 2>&1
    done
    echo "$label back-to-back creates: $passed passed, $failed failed"
    total_passed=$((total_passed + passed)) total_failed=$((total_failed + failed))
    kill $DAEMON; wait $DAEMON 2>/dev/null; DAEMON=
}

total_passed=0 total_failed=0
suite normal "$PWD/forkd"
suite late-share "$WORK/late/forkd"
echo
echo "$total_passed passed, $total_failed failed"
[ "$total_failed" = 0 ]
