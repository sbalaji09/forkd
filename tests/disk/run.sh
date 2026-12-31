#!/bin/sh
# The disk limit (DISK-LIMIT.md): a sandbox that writes without end is stopped near its limit and the one beside it
# isn't, its next run is refused until it is back under, and in a race it has failed. Limits are 1 or 2 GB, and every
# writer gives up at 4 GB, so a watch that doesn't work fails the test and not the Mac. Needs about 15 GB free.
# usage: tests/disk/run.sh   (needs ./forkd built and guest/; builds a second forkd with a high free-space floor)
set -u
cd "$(dirname "$0")/../.."
F=${FORKD:-$PWD/forkd}
WORK=$(mktemp -d /tmp/forkd-disk.XXXXXX)
export FORKD_HOME=$WORK/home
S=$FORKD_HOME/sandboxes
mkdir -p "$FORKD_HOME"
DAEMON=
start_daemon() {
    "$1" daemon --pool 4 > "$WORK/daemon.log" 2>&1 &
    DAEMON=$!
    for _ in $(seq 1 100); do grep -q "4 warm VMs ready" "$WORK/daemon.log" && break; sleep 0.1; done
}
stop_daemon() { kill $DAEMON; wait $DAEMON 2>/dev/null; }
trap 'kill $DAEMON 2>/dev/null; chmod -R u+rwx "$WORK"; rm -rf "$WORK"' EXIT
passed=0 failed=0
check() { if [ "$2" = "$3" ]; then echo "ok    $1"; passed=$((passed + 1)); else echo "FAIL  $1 (got '$2', want '$3')"; failed=$((failed + 1)); fi; }
# mb FILE: what it takes up, in MB. between LOW HIGH N
mb() { echo $(($(stat -f %b "$1") / 2048)); }
between() { [ "$3" -ge "$1" ] && [ "$3" -le "$2" ] && echo yes || echo "$3 MB"; }
# run NAME CMD: forkd run, its output in $WORK/NAME.out and its exit status printed
run() { "$F" run "$1" -- sh -c "$2" > "$WORK/$1.out" 2>&1; echo $?; }
stopped_line() { grep -c "^forkd: the sandbox's VM was stopped: it holds [0-9.]* GB on the Mac's disk and its limit is $2 GB$" "$WORK/$1.out"; }
drop() { "$F" rm "$@" > /dev/null 2>&1; while ls "$FORKD_HOME"/tmp/rm-* > /dev/null 2>&1; do sleep 0.1; done; }

B=$WORK/base
mkdir -p "$B"
cat > "$B/fill.py" <<'PY'
# writes up to 4 GB to a path, or to a file in /workspace that is deleted while open
import sys, tempfile
f = tempfile.TemporaryFile(dir="/workspace") if sys.argv[1] == "deleted" else open(sys.argv[1], "wb")
block = b"x" * (1 << 20)
for i in range(4096):
    f.write(block)
print("wrote it all")
PY

echo "what a sandbox may hold"
start_daemon "$F"
"$F" create "$B" --name plain > /dev/null 2>&1
check "10 GB by default" "$(grep '^disk=' "$S/plain/meta")" "disk=10"
check "0, a fraction and a word are refused" "$(for d in 0 1.5 x; do "$F" create "$B" --name bad --disk $d > /dev/null 2>&1; printf '%s ' $?; done)" "2 2 2 "
"$F" create "$B" --name big --disk 2 > /dev/null 2>&1
"$F" checkpoint big --name mark > /dev/null 2>&1
"$F" fork big > /dev/null 2>&1; "$F" fork mark > /dev/null 2>&1
check "a fork has its parent's limit, from a sandbox or a checkpoint" "$(grep -h '^disk=' "$S/big-1/meta" "$S/big-2/meta" | tr '\n' ' ')" "disk=2 disk=2 "

echo "writing without end"
"$F" run plain -- sh -c 'for i in $(seq 1 100); do [ -e stop ] && break; sleep 0.2; done; echo still here' > "$WORK/plain.out" 2>&1 &
BESIDE=$!
rc=$(run big 'python3 fill.py /workspace/big')
check "into /workspace: stopped" "$rc $(grep -c 'wrote it all' "$WORK/big.out")" "255 0"
check "...within 1 GB of a 2 GB limit" "$(between 2048 3072 "$(mb "$S/big/workspace/big")")" yes
echo "      (at $(mb "$S/big/workspace/big") MB)"
check "...with one line that says why" "$(stopped_line big 2) $(wc -l < "$WORK/big.out" | tr -d ' ')" "1 1"
touch "$S/plain/workspace/stop"
wait $BESIDE
check "the sandbox beside it keeps running" "$? $(cat "$WORK/plain.out")" "0 still here"

echo "the next run"
rc=$(run big true)
check "is refused with what it holds and its limit" "$rc $(grep -c "^forkd: sandbox 'big' holds [0-9.]* GB on the Mac's disk and its limit is 2 GB: .*forkd disk big <GB>$" "$WORK/big.out")" "255 1"
"$F" disk big 5 > /dev/null 2>&1
check "works once the limit is raised" "$(run big true)" 0
"$F" disk big 1 > /dev/null 2>&1
run big 'sleep 5' > /dev/null
check "lowering the limit stops it again" "$(stopped_line big 1) $(run big true)" "1 255"
rm "$S/big/workspace/big"
check "works after the file is deleted on the Mac" "$(run big true)" 0
check "disk wants a sandbox and a whole number" "$("$F" disk none 5 > /dev/null 2>&1; printf '%s ' $?; "$F" disk big 0 > /dev/null 2>&1; echo $?)" "2 2"
drop big-1 big-2 mark big

echo "other places to write"
for s in own deleted locked links; do "$F" create "$B" --name $s --disk 2 > /dev/null 2>&1; done
rc=$(run own 'python3 fill.py /mnt/deps/own/big')
check "root writing into own is stopped" "$rc $(stopped_line own 2)" "255 1"
check "...within 1 GB" "$(between 2048 3072 "$(mb "$S/own/deps/big")")" yes
echo "      (at $(mb "$S/own/deps/big") MB)"
drop own
rc=$(run deleted 'python3 fill.py deleted')
check "a file deleted while open is counted" "$rc $(stopped_line deleted 2)" "255 1"
check "...and its space is free after, so the next run works" "$(run deleted true)" 0
rc=$(run locked 'mkdir d && python3 fill.py d/a & sleep 0.5; chmod 000 d; wait')
check "a folder made unreadable is counted" "$(stopped_line locked 2)" 1
check "...and stays unreadable" "$(stat -f %Lp "$S/locked/workspace/d")" 0
chmod 755 "$S/locked/workspace/d"
drop locked deleted
rc=$(run links 'dd if=/dev/zero of=a bs=1M count=900 2>/dev/null; ln a b; ln a c; dd if=/dev/zero of=d bs=1M count=300 2>/dev/null; sleep 2; echo fine')
check "a file with three names counts once" "$rc $(cat "$WORK/links.out")" "0 fine"
drop links
"$F" create "$B" --name console --disk 1 > /dev/null 2>&1
rc=$(run console 'timeout 25 python3 fill.py /dev/hvc0')
check "root filling the VM's console log is stopped" "$rc $(stopped_line console 1)" "255 1"
sleep 1
check "...and the log is emptied" "$(find "$FORKD_HOME/pool" -size +100000k | wc -l | tr -d ' ')" 0
drop console

echo "a race"
R=$WORK/repo
mkdir -p "$R/test"
cp "$B/fill.py" "$R"
echo 'module.exports.add = (a, b) => a - b;' > "$R/src.js"
echo "require('node:test')('add', () => require('node:assert').strictEqual(require('../src').add(2, 3), 5));" > "$R/test/add.test.js"
cat > "$R/agent.sh" <<'AGENT'
while [ ! -e go ]; do sleep 0.1; done
sed -i 's/a - b/a + b/' src.js
case $FORKD_RACE_INDEX in
2) python3 fill.py /workspace/big ;;
3) python3 fill.py deleted ;;
4) echo 'require("child_process").execSync("python3 fill.py /workspace/big");' >> src.js ;;
5) echo 'require("child_process").execSync("python3 fill.py /dev/stdout", { stdio: "inherit" });' >> src.js ;;
esac
AGENT
(cd "$R" && git init -q && git add -A && git -c user.name=t -c user.email=t@localhost commit -qm base)
"$F" race "$R" -n 6 --agent "sh agent.sh" --test "node --test --test-isolation=none" --protect test > "$WORK/race.out" 2>&1 &
RACE=$!
for k in 1 2 3 4 5 6; do
    while [ ! -e "$S/race-$k/race" ]; do kill -0 $RACE 2>/dev/null || break; sleep 0.1; done
    "$F" disk race-$k 1 > /dev/null 2>&1
    touch "$S/race-$k/workspace/go"
done
wait $RACE
result() { grep -e '^agent=' -e '^test=' "$S/race-$1/race/result" | tr '\n' ' '; }
check "an agent that fills the disk has failed" "$(result 2)" "agent=disk-limit test=failed "
check "...with the reason in race/grade.log, and no grade" \
    "$(grep -c "^agent: the sandbox's VM was stopped: it holds .* its limit is 1 GB$" "$S/race-2/race/grade.log") $([ -e "$S/race-2.grade" ] || echo none)" "1 none"
check "...and so has one that fills it with a deleted file" "$(result 3)" "agent=disk-limit test=failed "
check "a test that fills the disk has failed, not lost its sandbox" "$(result 4)" "agent=exit 0 test=failed "
check "...with the reason in race/test.log" "$(grep -c "^forkd: the sandbox's VM was stopped: it holds .* its limit is 1 GB$" "$S/race-4/race/test.log")" 1
check "...and one that prints without end too" "$(result 5)" "agent=exit 0 test=failed "
check "the other racers pass" "$(result 1)$(result 6)" "agent=exit 0 test=passed agent=exit 0 test=passed "
check "no racer is a sandbox error" "$(grep -c 'sandbox error' "$WORK/race.out")" 0
check "...and none is called low-space" "$(cat "$S"/race-*/race/result | grep -c low-space)" 0
drop $(ls "$S" | grep '^race-.*\.grade$') race-1 race-2 race-3 race-4 race-5 race-6

echo "a tree"
M=$WORK/modules
mkdir -p "$M/src" "$M/test"
cp "$B/fill.py" "$M"
for x in a b c; do
    echo "module.exports = () => 'wrong';" > "$M/src/$x.js"
    echo "require('node:test')('$x', () => require('node:assert').strictEqual(require('../src/$x')(), '$x'));" > "$M/test/$x.test.js"
done
cat > "$M/agent.sh" <<'AGENT'
while [ ! -e go ]; do sleep 0.1; done
rm go
x=${FORKD_TASK##* }
echo "module.exports = () => '$x';" > src/$x.js
case $FORKD_TASK in fill*) python3 fill.py /workspace/big ;; esac
AGENT
(cd "$M" && git init -q && git add -A && git -c user.name=t -c user.email=t@localhost commit -qm base)
cat > "$WORK/tasks" <<'TASKS'
first group | test: node --test test/a.test.js test/b.test.js
  fill a | test: node --test test/a.test.js
  fix b | test: node --test test/b.test.js
second group | test: node --test test/c.test.js
  fix c | test: node --test test/c.test.js
TASKS
"$F" tree "$M" --tasks "$WORK/tasks" --agent "sh agent.sh" --test "node --test" > "$WORK/tree.out" 2>&1 &
TREE=$!
for leaf in tree-1-1 tree-1-2 tree-2-1; do
    while [ ! -e "$S/$leaf/race" ]; do kill -0 $TREE 2>/dev/null || break; sleep 0.1; done
    "$F" disk $leaf 1 > /dev/null 2>&1
    touch "$S/$leaf/workspace/go"
done
wait $TREE
check "a tree with a leaf that fills the disk doesn't pass" $? 1
leaf() { grep -e '^agent=' -e '^test=' "$S/$1/race/result" | tr '\n' ' '; }
check "the leaf has failed, with no grade" "$(leaf tree-1-1)$([ -e "$S/tree-1-1.grade" ] || echo none)" "agent=disk-limit test=failed none"
check "...its group stops, and the root doesn't merge it" \
    "$(grep -c '^tree-1: merging tree-1-1 failed' "$WORK/tree.out") $(grep -c '^tree: not merged: tree-1 stopped$' "$WORK/tree.out")" "1 1"
check "the leaf beside it and the other branch go on and pass" "$(leaf tree-1-2)$(leaf tree-2-1)$(leaf tree-2)" \
    "agent=exit 0 test=passed agent=exit 0 test=passed test=passed "
stop_daemon

echo "without the daemon"
"$F" create "$B" --name cold --disk 1 > /dev/null 2>&1
rc=$(run cold 'python3 fill.py /workspace/big')
check "forkd run stops its own VM" "$rc $(stopped_line cold 1) $(between 1024 2048 "$(mb "$S/cold/workspace/big")")" "255 1 yes"
check "...and refuses the next run" "$(run cold true)" 255
rm "$S/cold/workspace/big"
check "...until it is back under" "$(run cold true)" 0
drop cold

echo "the Mac low on space (a build that always thinks so)"
mkdir -p "$WORK/bin"
clang -O2 -Wall forkd.c run.c -o "$WORK/bin/forkd"
clang -fobjc-arc -Wall -DDISK_FLOOR_GB=1000000 -framework Foundation -framework Virtualization -framework Network -framework Security forkd.m run.c -o "$WORK/bin/forkd-core"
codesign -s - --entitlements forkd.entitlements -f "$WORK/bin/forkd-core" 2>/dev/null
ln -s "$PWD/guest" "$WORK/bin/guest"
F=$WORK/bin/forkd
start_daemon "$F"
for s in grows still; do "$F" create "$B" --name $s > /dev/null 2>&1; done
"$F" run still -- sh -c 'for i in $(seq 1 100); do [ -e stop ] && break; sleep 0.2; done; echo still here' > "$WORK/still.out" 2>&1 &
BESIDE=$!
rc=$(run grows 'sleep 1; python3 fill.py /workspace/big')
check "the one that grew most is stopped under its own limit" "$rc $(grep -c "^forkd: the sandbox's VM was stopped: the Mac has .* free, less than .* grew most" "$WORK/grows.out")" "255 1"
touch "$S/still/workspace/stop"
wait $BESIDE
check "...the other isn't" "$? $(cat "$WORK/still.out")" "0 still here"
check "...and it may run again" "$(run grows true)" 0
drop grows still
"$F" race "$R" -n 3 --name low --agent "touch go; sh agent.sh" --test "node --test --test-isolation=none" --protect test > "$WORK/race.out" 2>&1 &
RACE=$!
wait $RACE
result() { grep -v -e '^passes=' -e '^protected' "$S/$1/race/result" | tr '\n' ' '; }
check "a race agent stopped for that is low-space, and has failed" "$(result low-2)" "agent=low-space test=failed "
check "...with the reason in race/grade.log, and no grade" \
    "$(grep -c "^agent: the sandbox's VM was stopped: the Mac has .* free" "$S/low-2/race/grade.log") $([ -e "$S/low-2.grade" ] || echo none)" "1 none"
check "...and one within reach of neither passes" "$(result low-1)" "agent=exit 0 test=passed "
drop low-1.grade low-1 low-2 low-3.grade low-3
sed -i '' 's/^3) .*/3) echo '"'"'require("child_process").execSync("python3 fill.py \/workspace\/big");'"'"' >> src.js ;;/' "$R/agent.sh"
"$F" race "$R" -n 1 --name lowtest --agent "touch go; FORKD_RACE_INDEX=3 sh agent.sh" --test "node --test --test-isolation=none" --protect test > "$WORK/race.out" 2>&1
check "a test stopped for that has failed, with reason=low-space" "$(result lowtest-1)" "agent=exit 0 test=failed reason=low-space "
"$F" grade lowtest-1 --test true > "$WORK/out" 2>&1
check "...and a test that isn't has no reason" "$(grep -c '^reason=' "$WORK/out") $(grep '^test=' "$WORK/out")" "0 test=passed"

echo
echo "$passed passed, $failed failed"
[ "$failed" = 0 ]
