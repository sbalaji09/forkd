#!/bin/sh
# A VM whose last command left nothing running is stopped after a short idle (3 s), and the sandbox's files are all
# there on the next command, in a fresh VM. A VM with a background process keeps today's rules (5 minutes idle), and
# once that process ends the short idle applies.
# usage: tests/idle/run.sh   (needs ./forkd built and guest/)
set -u
cd "$(dirname "$0")/../.."
F=$PWD/forkd
WORK=$(mktemp -d /tmp/forkd-idle.XXXXXX)
export FORKD_HOME=$WORK/home
mkdir -p "$FORKD_HOME" "$WORK/repo/hello"
"$F" daemon --pool 2 > "$WORK/daemon.log" 2>&1 &
DAEMON=$!
trap 'kill $DAEMON 2>/dev/null; rm -rf "$WORK"' EXIT
for _ in $(seq 1 100); do grep -q "warm VM ready" "$WORK/daemon.log" && break; sleep 0.1; done
passed=0 failed=0
check() { if [ "$2" = "$3" ]; then echo "ok    $1"; passed=$((passed + 1)); else echo "FAIL  $1 (got '$2', want '$3')"; failed=$((failed + 1)); fi; }
# quiet_stops SANDBOX: how many times the daemon stopped its VM for having nothing running
quiet_stops() { grep -c "stopping the VM for .*/sandboxes/$1/workspace after [0-9]* s idle with nothing running" "$WORK/daemon.log"; }
vms() { grep -c "gave a warm VM to .*/sandboxes/$1/workspace" "$WORK/daemon.log"; }
# wait_stop SANDBOX: waits up to 15 s for a quiet stop of its VM; prints the seconds waited
wait_stop() {
    for i in $(seq 1 150); do [ "$(quiet_stops "$1")" -ge 1 ] && { echo $((i / 10)); return; }; sleep 0.1; done
    echo never
}

printf '{"name":"hello-forkd","version":"1.0.0","bin":{"hello-forkd":"hello.js"}}\n' > "$WORK/repo/hello/package.json"
printf '#!/usr/bin/env node\nconsole.log("hello");\n' > "$WORK/repo/hello/hello.js"
for s in short server bg; do "$F" create "$WORK/repo" --name $s >/dev/null; done

echo "short commands only"
"$F" run short -- sh -c 'cd /tmp && npm pack -q /workspace/hello >/dev/null && npm i -g -q --no-audit --no-fund /tmp/hello-forkd-1.0.0.tgz >/dev/null 2>&1'
"$F" run short -- sh -c 'echo kept > /tmp/note && echo kept > /workspace/note'
check "the VM is still up right after the command" "$(quiet_stops short)" 0
waited=$(wait_stop short)
check "...and is stopped within a few seconds" "$(echo "$waited" | awk '{ print ($1 != "never" && $1 <= 5) }')" 1
check "the next command finds the install, /tmp and the workspace" "$("$F" run short -- sh -c 'hello-forkd; cat /tmp/note /workspace/note' | tr '\n' ' ')" "hello kept kept "
check "...in a fresh VM" "$(vms short)" 2

echo "a background server"
"$F" run server -- sh -c 'nohup python3 -m http.server 8123 >/dev/null 2>&1 &'
sleep 6
check "keeps its VM" "$(quiet_stops server)$(grep -c "stopping the VM for .*/sandboxes/server/workspace" "$WORK/daemon.log")" 00
check "...and answers on the next command" "$("$F" run server -- sh -c 'curl -s -o /dev/null -w %{http_code} http://127.0.0.1:8123/')" 200
check "...in the same VM" "$(vms server)" 1

echo "a background process that ends"
"$F" run bg -- sh -c 'nohup sleep 3 >/dev/null 2>&1 &'
sleep 2
check "keeps its VM while the process runs" "$(quiet_stops bg)" 0
waited=$(wait_stop bg)
check "...and loses it a few seconds after the process ends" "$(echo "$waited" | awk '{ print ($1 != "never" && $1 <= 8) }')" 1

echo
echo "$passed passed, $failed failed"
[ "$failed" = 0 ]
