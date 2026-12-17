#!/bin/sh
# A dependency-image build that runs out of time is stopped: create fails with a clear error, no partial image or
# temporary sandbox is left, and the next create (with the normal timeout) builds the image. Cold VMs, then the daemon.
# Builds its own forkd with a 3 s build timeout; needs ./forkd built and guest/. Rebuilds the benchmark repo the way
# `make bench` does when it's incomplete: macOS deletes old files under /tmp, and a repo left with no package.json makes
# npm ci fail at once, before any timeout.
set -u
cd "$(dirname "$0")/../.."
python3 -c 'import sys; sys.path.insert(0, "bench"); import run; run.setup()' || exit 1
REPO=/tmp/forkd-bench/repo
WORK=$(mktemp -d /tmp/forkd-timeout.XXXXXX)
mkdir -p "$WORK/bin"
clang -O2 -Wall forkd.c run.c -o "$WORK/bin/forkd"
clang -fobjc-arc -Wall -DDEPS_BUILD_SECONDS=3 -framework Foundation -framework Virtualization -framework Network -framework Security forkd.m run.c -o "$WORK/bin/forkd-core"
codesign -s - --entitlements forkd.entitlements -f "$WORK/bin/forkd-core" 2>/dev/null
ln -s "$PWD/guest" "$WORK/bin/guest"
SHORT=$WORK/bin/forkd
F=$PWD/forkd
DAEMON=
trap '[ -n "$DAEMON" ] && kill $DAEMON 2>/dev/null; rm -rf "$WORK"' EXIT
passed=0 failed=0
check() { if [ "$2" = "$3" ]; then echo "ok    $1"; passed=$((passed + 1)); else echo "FAIL  $1 (got '$2', want '$3')"; failed=$((failed + 1)); fi; }

for mode in cold daemon; do
    export FORKD_HOME=$WORK/$mode
    mkdir -p "$FORKD_HOME"
    if [ $mode = daemon ]; then
        "$F" daemon --pool 1 > "$WORK/daemon.log" 2>&1 &
        DAEMON=$!
        sleep 3
    fi
    "$SHORT" create "$REPO" --name a > "$WORK/out" 2>&1 && rc=0 || rc=1
    check "$mode: create fails when the build runs out of time" $rc 1
    check "$mode: ...and says so" "$(grep -c 'took over 3 s and was stopped' "$WORK/out")" 1
    check "$mode: no image or partial image is left" "$(ls "$FORKD_HOME/deps" 2>/dev/null | wc -l | tr -d ' ')" 0
    check "$mode: no build sandbox is left" "$(ls "$FORKD_HOME/sandboxes" 2>/dev/null | wc -l | tr -d ' ')" 0
    start=$(date +%s)
    "$F" create "$REPO" --name a > /dev/null 2>&1 && rc=0 || rc=1
    check "$mode: the next create builds the image" "$rc:$(ls "$FORKD_HOME/deps" | grep -vc upper.img)" 0:1
    check "$mode: ...without waiting out the stopped one" "$([ $(( $(date +%s) - start )) -lt 120 ] && echo yes)" yes
    if [ $mode = daemon ]; then kill $DAEMON; wait $DAEMON 2>/dev/null; DAEMON=; fi
done

echo
echo "$passed passed, $failed failed"
[ "$failed" = 0 ]
