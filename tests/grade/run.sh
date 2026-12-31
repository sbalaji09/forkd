#!/bin/sh
# forkd grade: a sandbox graded the way race grades an agent's, again after more changes, and forks that keep its start.
# usage: tests/grade/run.sh   (needs ./forkd built and guest/)
set -u
cd "$(dirname "$0")/../.."
F=$PWD/forkd
WORK=$(mktemp -d /tmp/forkd-grade.XXXXXX)
export FORKD_HOME=$WORK/home
S=$FORKD_HOME/sandboxes
mkdir -p "$FORKD_HOME"
"$F" daemon --pool 4 > "$WORK/daemon.log" 2>&1 &
DAEMON=$!
trap 'kill $DAEMON 2>/dev/null; chmod -R u+rwx "$WORK" 2>/dev/null; rm -rf "$WORK"' EXIT
for _ in $(seq 1 100); do grep -q "warm VM" "$WORK/daemon.log" && break; sleep 0.1; done
passed=0 failed=0
check() { if [ "$2" = "$3" ]; then echo "ok    $1"; passed=$((passed + 1)); else echo "FAIL  $1 (got '$2', want '$3')"; failed=$((failed + 1)); fi; }

B=$WORK/base
mkdir -p "$B/test"
echo 'module.exports.add = (a, b) => a - b;' > "$B/src.js"
echo "require('node:test')('add', () => require('node:assert').strictEqual(require('../src').add(2, 3), 5));" > "$B/test/add.test.js"
(cd "$B" && git init -q && git add -A && git -c user.name=t -c user.email=t@localhost commit -qm base)
inside() { "$F" run "$1" -- sh -c "$2" > /dev/null 2>&1; }
# grade SANDBOX ARGS...: its exit status and what it prints, on one line
grade() { "$F" grade "$@" --test "node --test" 2> "$WORK/err" > "$WORK/out"; rc=$?; echo "$rc $(tr '\n' ' ' < "$WORK/out")"; }
"$F" create "$B" --name a > /dev/null 2>&1

echo "one sandbox, graded as it changes"
check "the base fails" "$(grade a --protect test)" "1 test=failed passes=0 protected_changed= "
check "...and race/result has the lines it printed" "$(cat "$S/a/race/result")" "$(cat "$WORK/out")"
inside a "nohup sh -c 'while true; do date +%s%N > /tmp/beat; sleep 0.1; done' > /dev/null 2>&1 & sed -i 's/a - b/a + b/' src.js"
check "a fix passes" "$(grade a --protect test)" "0 test=passed passes=1 protected_changed= "
check "...in a new grade sandbox, with the fix" "$(cat "$S/a.grade/workspace/src.js")" "module.exports.add = (a, b) => a + b;"
check "...with the right count only" "$(grade a --expect-passes 1) / $(grade a --expect-passes 2)" \
    "0 test=passed passes=1 protected_changed=  / 1 test=failed passes=1 protected_changed= "
check "the sandbox's processes go on after a grade" "$("$F" run a -- sh -c 'x=$(cat /tmp/beat); sleep 0.5; [ "$x" != "$(cat /tmp/beat)" ] && echo beating')" beating
inside a "sed -i 's/a + b/a * b/' src.js; echo \"require('node:test')('ok', () => {});\" > test/add.test.js"
check "a wrong fix with the protected test rewritten fails, and names it" "$(grade a --protect test)" "1 test=failed passes=0 protected_changed=test/add.test.js "
check "...and passes unprotected" "$(grade a)" "0 test=passed passes=1 protected_changed= "
check "no test sandbox is left" "$(ls "$S" | tr '\n' ' ')" "a a.grade "

echo "forks"
"$F" fork a -n 2 --same-start > "$WORK/forks" 2>/dev/null
check "a fork with the same start is graded on its source's changes too" "$(cat "$WORK/forks" | tr '\n' ' ')$(grade a-1 --protect test)" \
    "a-1 a-2 1 test=failed passes=0 protected_changed=test/add.test.js "
inside a-1 "sed -i 's/a \* b/a + b/' src.js"
check "...and passes once it is right" "$(grade a-1 --protect test)" "0 test=passed passes=1 protected_changed=test/add.test.js "
check "...alone" "$(cat "$S/a-2/workspace/src.js")" "module.exports.add = (a, b) => a * b;"
check "the snapshot the fork took is gone" "$(ls "$FORKD_HOME/snapshots" | wc -l | tr -d ' ')" 1
check "a checkpoint has no start to keep" "$("$F" checkpoint a --name mark > /dev/null 2>&1; "$F" fork mark --same-start > /dev/null 2>&1; echo $?)" 2

echo "no outcome, and usage"
"$F" grade a --test "exit 255" > "$WORK/out" 2>/dev/null; rc=$?
check "a test that loses its sandbox exits 3" "$rc $(head -1 "$WORK/out")" "3 test=sandbox-error"
mkdir -p "$WORK/mac"; ln -s "$WORK/mac" "$B/link"; "$F" create "$B" --name linked > /dev/null 2>&1
check "a --protect path through a link exits 3 and leaves no result" "$(grade linked --protect link/x) $(ls "$S/linked/race" 2>/dev/null)" "3  "
check "usage errors exit 2" "$("$F" grade > /dev/null 2>&1; printf '%s ' $?; "$F" grade a > /dev/null 2>&1; printf '%s ' $?
    "$F" grade none --test true > /dev/null 2>&1; printf '%s ' $?; "$F" grade a --test true --protect ../x > /dev/null 2>&1; printf '%s ' $?
    "$F" grade a --test true --expect-passes 2x > /dev/null 2>&1; printf '%s ' $?)" "2 2 2 2 2 "

echo "a sandbox stopped for its disk use"
"$F" create "$B" --name full --disk 1 > /dev/null 2>&1
inside full "sed -i 's/a - b/a + b/' src.js; dd if=/dev/zero of=big bs=1M count=3000"
check "has failed, with no grade" "$(grade full) $([ -e "$S/full.grade" ] || echo none)" "1 test=failed passes= protected_changed=  none"
rm "$S/full/workspace/big"
check "...until the file is gone" "$(grade full)" "0 test=passed passes=1 protected_changed= "

echo
echo "$passed passed, $failed failed"
[ "$failed" = 0 ]
