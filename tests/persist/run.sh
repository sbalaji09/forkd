#!/bin/sh
# Files a command writes outside /workspace live on the sandbox's own root image, so they outlast its VM, go with a
# fork and go away with rm. Builds its own forkd with a 2 s idle timeout so VMs stop on their own between commands.
# The global install is a packed local package, so the test needs no network.
# usage: tests/persist/run.sh   (needs guest/ built)
set -u
cd "$(dirname "$0")/../.."
WORK=$(mktemp -d /tmp/forkd-persist.XXXXXX)
mkdir -p "$WORK/bin" "$WORK/repo/hello"
clang -O2 -Wall forkd.c run.c -o "$WORK/bin/forkd"
clang -fobjc-arc -Wall -DVM_IDLE_SECONDS=2 -framework Foundation -framework Virtualization -framework Network -framework Security forkd.m run.c -o "$WORK/bin/forkd-core"
codesign -s - --entitlements forkd.entitlements -f "$WORK/bin/forkd-core" 2>/dev/null
ln -s "$PWD/guest" "$WORK/bin/guest"
export FORKD_HOME=$WORK/home
F=$WORK/bin/forkd
"$F" daemon --pool 1 > "$WORK/daemon.log" 2>&1 &
DAEMON=$!
trap 'kill $DAEMON 2>/dev/null; rm -rf "$WORK"' EXIT
sleep 2
passed=0 failed=0
check() { if [ "$2" = "$3" ]; then echo "ok    $1"; passed=$((passed + 1)); else echo "FAIL  $1 (got '$2', want '$3')"; failed=$((failed + 1)); fi; }
# stopped SANDBOX: waits for the daemon to stop its VM for being idle
stopped() {
    for _ in $(seq 1 100); do grep -q "stopping the VM for .*/sandboxes/$1/workspace after" "$WORK/daemon.log" && return; sleep 0.1; done
}

printf '{"name":"hello-forkd","version":"1.0.0","bin":{"hello-forkd":"hello.js"}}\n' > "$WORK/repo/hello/package.json"
printf '#!/usr/bin/env node\nconsole.log("hello from a global package");\n' > "$WORK/repo/hello/hello.js"
"$F" create "$WORK/repo" --name p >/dev/null
"$F" run p -- sh -c 'cd /tmp && npm pack -q /workspace/hello >/dev/null && npm i -g -q --no-audit --no-fund /tmp/hello-forkd-1.0.0.tgz >/dev/null 2>&1
                     echo kept > /tmp/note; mkdir -p /root/.config && echo kept > /root/.config/note'
stopped p
check "the VM stopped between the commands" "$(grep -c "stopping the VM for .*/sandboxes/p/workspace after" "$WORK/daemon.log")" 1
check "a global npm package works after its VM stopped" "$("$F" run p -- hello-forkd)" "hello from a global package"
check "...and /tmp and the home folder are as they were" "$("$F" run p -- cat /tmp/note /root/.config/note | tr '\n' ' ')" "kept kept "

"$F" fork p -n 1 >/dev/null
check "a fork has the package" "$("$F" run p-1 -- hello-forkd)" "hello from a global package"
"$F" run p-1 -- sh -c 'echo fork > /tmp/note'
check "...and its writes stay its own" "$("$F" run p -- cat /tmp/note)" kept

"$F" run p -- dd if=/dev/urandom of=/var/tmp/big bs=1M count=200 status=none
image=$FORKD_HOME/sandboxes/p/deps/root-upper.img
check "200 MB written outside /workspace lands on the sandbox's image" "$(du -m "$image" | awk '{ print ($1 >= 200) }')" 1
"$F" rm --force p >/dev/null
check "rm takes the image with the sandbox" "$(ls "$image" 2>/dev/null | wc -l | tr -d ' ')" 0

echo
echo "$passed passed, $failed failed"
[ "$failed" = 0 ]
