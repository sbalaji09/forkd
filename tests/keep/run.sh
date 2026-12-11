#!/bin/sh
# create --keep-vm: the daemon must not stop such a sandbox's VM when it goes idle; an ordinary one is stopped.
# Builds its own forkd with a 2 s idle timeout so the test doesn't wait 5 minutes.
set -u
cd "$(dirname "$0")/../.."
WORK=$(mktemp -d /tmp/forkd-keep.XXXXXX)
mkdir -p "$WORK/bin" "$WORK/repo"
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
"$F" create "$WORK/repo" --name kept --keep-vm >/dev/null
"$F" create "$WORK/repo" --name plain >/dev/null
for s in kept plain; do "$F" run $s -- sh -c 'nohup sleep 1000 >/dev/null 2>&1 &'; done
sleep 5
passed=0 failed=0
check() { if [ "$2" = "$3" ]; then echo "ok    $1"; passed=$((passed + 1)); else echo "FAIL  $1 (got '$2', want '$3')"; failed=$((failed + 1)); fi; }
check "a --keep-vm sandbox keeps its VM and processes while idle" "$("$F" run kept -- sh -c 'pgrep -x sleep >/dev/null && echo alive || echo gone')" alive
check "an ordinary sandbox's VM is stopped after the idle timeout" "$("$F" run plain -- sh -c 'pgrep -x sleep >/dev/null && echo alive || echo gone')" gone
check "the daemon logged the idle stop for the ordinary sandbox only" "$(grep -c 'after 2 s idle' "$WORK/daemon.log")" 1
grep -q '^keep=1$' "$FORKD_HOME/sandboxes/kept/meta" && check "meta records keep=1" yes yes || check "meta records keep=1" no yes
echo
echo "$passed passed, $failed failed"
[ "$failed" = 0 ]
