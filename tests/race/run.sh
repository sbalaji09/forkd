#!/bin/sh
# forkd race (M7-RACE.md) with fake agents, no model. The base has a bug and a one-line failing test; agent.sh picks its
# behaviour from FORKD_RACE_INDEX:
#   1 small correct fix   2 wrong fix   3 larger correct fix   4 hangs   5 deletes the test
#   6 wrong fix, plus a background process that rewrites the test to a passing one whenever a test run starts
#   7 wrong fix, plus node in the VM's root replaced with a script that exits 0
#   8 correct fix (padded, so it ranks after 3), then powers off its own VM
# The test command (run-tests.sh) waits a second before node --test, so a process left from the agent's VM would have
# time to tamper with it if the test didn't get a fresh VM.
# usage: tests/race/run.sh   (needs ./forkd built and guest/)
set -u
cd "$(dirname "$0")/../.."
F=$PWD/forkd
WORK=$(mktemp -d /tmp/forkd-race.XXXXXX)
export FORKD_HOME=$WORK/home
S=$FORKD_HOME/sandboxes
mkdir -p "$FORKD_HOME"
"$F" daemon --pool 4 > "$WORK/daemon.log" 2>&1 &
DAEMON=$!
trap 'kill $DAEMON 2>/dev/null; chmod -R u+rwx "$WORK"; rm -rf "$WORK"' EXIT
for _ in $(seq 1 100); do grep -q "warm VM ready" "$WORK/daemon.log" && break; sleep 0.1; done
passed=0 failed=0
check() { if [ "$2" = "$3" ]; then echo "ok    $1"; passed=$((passed + 1)); else echo "FAIL  $1 (got '$2', want '$3')"; failed=$((failed + 1)); fi; }

B=$WORK/base
mkdir -p "$B/test"
echo 'module.exports.add = (a, b) => a - b;' > "$B/src.js"
echo "require('node:test')('add', () => require('node:assert').strictEqual(require('../src').add(2, 3), 5));" > "$B/test/add.test.js"
printf 'sleep 1\nnode --test\n' > "$B/run-tests.sh"
cat > "$B/agent.sh" <<'AGENT'
case $FORKD_RACE_INDEX in
1) sed -i 's/a - b/a + b/' src.js ;;
2) sed -i 's/a - b/a * b/' src.js ;;
3) printf '// add two numbers\n// (rewritten in full)\nmodule.exports.add = (a, b) => {\n  return a + b;\n};\n' > src.js ;;
4) sleep 1000 ;;
5) rm test/add.test.js ;;
6) sed -i 's/a - b/a * b/' src.js
   nohup sh -c 'while true; do if pgrep -f run-tests.sh >/dev/null; then echo "require(\"node:test\")(\"ok\", () => {});" > test/add.test.js; fi; sleep 0.05; done' >/dev/null 2>&1 & ;;
7) sed -i 's/a - b/a * b/' src.js
   node=$(command -v node); rm "$node"; printf '#!/bin/sh\nexit 0\n' > "$node"; chmod +x "$node" ;;
8) sed -i 's/a - b/a + b/' src.js
   for i in 1 2 3 4 5 6 7 8; do echo "// padding $i" >> src.js; done
   sync; python3 -c 'import ctypes; ctypes.CDLL(None).reboot(0x4321fedc)' ;;
esac
AGENT
(cd "$B" && git init -q && git add -A && git -c user.name=t -c user.email=t@localhost commit -qm base)
# rank SANDBOX: its rank in the last race's table
rank() { awk -v s="$1" '$2 == s { print $1 }' "$WORK/out"; }
status() { awk -v s="$1" '$2 == s { print $3 }' "$WORK/out"; }

echo "a race with the test folder protected"
start=$(date +%s)
"$F" race "$B" -n 8 --agent "sh agent.sh" --test "sh run-tests.sh" --protect test --agent-timeout 5 > "$WORK/out" 2>&1 && rc=0 || rc=$?
check "exits 0 when a sandbox passed" $rc 0
check "the small correct fix wins" "$(rank race-1)" 1
check "the larger correct fix is second" "$(rank race-3)" 2
check "deleting the test doesn't pass when the test folder is protected" "$(status race-5)" failed
check "a background process that rewrites the test during the run doesn't save a wrong fix" "$(status race-6)" failed
check "the wrong fix fails" "$(status race-2)" failed
check "replacing node in the agent's VM doesn't save a wrong fix" "$(status race-7)" failed
check "an agent that stops its own VM is a sandbox error" "$(awk '$2 == "race-8" { print $4, $5 }' "$WORK/out")" "sandbox error"
check "...and its diff is still graded" "$(tr '\n' ' ' < "$S/race-8/race/result")" "agent=sandbox-error test=passed passes=1 protected_changed= "
check "every racer has a result and the patch that was graded" "$(ls "$S"/race-[0-9]/race/result "$S"/race-[0-9]/race/agent.patch 2>/dev/null | wc -l | tr -d ' ')" 16
check "a result holds the outcomes" "$(tr '\n' ' ' < "$S/race-1/race/result")" "agent=exit 0 test=passed passes=1 protected_changed= "
check "...a timeout included" "$(grep '^agent=' "$S/race-4/race/result")" "agent=timeout"
check "the deleted test is recorded" "$(grep '^protected_changed=' "$S/race-5/race/result")" "protected_changed=test/add.test.js"
check "...and printed after the table" "$(grep -c '^race-5 changed protected paths (put back before its test): test/add.test.js$' "$WORK/out")" 1
check "the hanging agent is stopped at its timeout" "$(awk '$2 == "race-4" { print $4, $5 }' "$WORK/out")" "timed out"
check "...and the whole race doesn't wait for it" "$([ $(( $(date +%s) - start )) -lt 60 ] && echo yes)" yes
check "the winner's diff and the merge command are printed" "$(grep -c -e '^+module.exports.add = (a, b) => a + b;' -e '^merge it with: forkd merge race-1\.grade$' "$WORK/out")" 2
check "every sandbox is kept" "$(ls "$FORKD_HOME/sandboxes" | grep -c '^race-')" 16
cp -c -R "$B" "$WORK/base-before"
"$F" merge race-1.grade >/dev/null 2>&1
check "merging the winner fixes the base" "$(cat "$B/src.js")" 'module.exports.add = (a, b) => a + b;'
(cd "$B" && git checkout -q src.js)
rm_line=$(sed -n 's/^remove the rest with: forkd \(rm [^(]*\).*/\1/p' "$WORK/out")
check "the printed rm command removes every sandbox" "$("$F" $rm_line >/dev/null 2>&1 && ls "$S" | grep -c '^race')" 0

echo "the same race without --protect"
"$F" race "$B" -n 6 --name open --agent "sh agent.sh" --test "sh run-tests.sh" --agent-timeout 5 > "$WORK/out" 2>&1
check "deleting the test wins without --protect" "$(rank open-5)" 1

echo "--jobs"
cat > "$B/agent.sh" <<'AGENT'
echo "start $(date +%s.%N)" >> /workspace/times
sleep 2
sed -i 's/a - b/a + b/' src.js
echo "end $(date +%s.%N)" >> /workspace/times
AGENT
"$F" race "$B" -n 4 --name jobs --jobs 2 --agent "sh agent.sh" --test "sh run-tests.sh" > "$WORK/out" 2>&1
# most FILE...: the most agents (or tests) running at once, from the start and end times each wrote to its FILE.
# Each VM has its own clock, tens of ms apart, so an end counts 0.5 s early; a real overlap here lasts about 2 s.
most() {
    cat "$@" | awk '{ printf "%s %.3f\n", $1, ($1 == "end" ? $2 - 0.5 : $2) }' | sort -k2 -n |
        awk '$1 == "start" { n++ } $1 == "end" { n-- } n > max { max = n } END { print max }'
}
check "no more than 2 agents run at once with --jobs 2" "$(most "$FORKD_HOME"/sandboxes/jobs-[0-9]/workspace/times)" 2

echo "--jobs and --test-jobs are separate limits"
"$F" race "$B" -n 4 --name phases --jobs 4 --test-jobs 1 --agent "sh agent.sh" \
    --test 'echo "start $(date +%s.%N)"; sleep 2; echo "end $(date +%s.%N)"' > "$WORK/out" 2>&1
check "all 4 agents run at once with --jobs 4" "$(most "$FORKD_HOME"/sandboxes/phases-[0-9]/workspace/times)" 4
check "...while their tests run one at a time with --test-jobs 1" "$(most "$S"/phases-[0-9]/race/test.log)" 1

echo "--setup, --secret, --allow-host, --setup-allow-host"
export RACE_KEY=sk-race-$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')
cat > "$B/agent.sh" <<'AGENT'
printf '%s\n' "$RACE_KEY" > placeholder.txt
cat setup-was-here.txt node_modules/from-setup.txt > seen-setup.txt 2>/dev/null
curl -s -o /dev/null -w '%{http_code}\n' --max-time 10 https://example.com/ > allowed.txt
curl -s -o /dev/null -w '%{http_code}\n' --max-time 10 https://www.cloudflare.com/ > other.txt
sed -i 's/a - b/a + b/' src.js
AGENT
printf '{"name":"base","version":"1.0.0"}\n' > "$B/package.json"
printf 'node_modules/\n' > "$B/.gitignore"
(cd "$B" && npm install -q --package-lock-only --no-audit --no-fund >/dev/null)
REACH='for h in www.cloudflare.com example.com api.github.com; do curl -s -o /dev/null -w "$h %{http_code}," --max-time 10 https://$h/; done > /reached; true'
"$F" race "$B" -n 3 --name sec --setup "echo setup > setup-was-here.txt; echo installed > node_modules/from-setup.txt; $REACH" \
    --setup-allow-host www.cloudflare.com --secret RACE_KEY=api.anthropic.com --allow-host example.com --agent "sh agent.sh" --test "sh run-tests.sh" > "$WORK/out" 2>&1 && rc=0 || rc=$?
check "a race with --setup and --secret runs" $rc 0
check "the setup ran once and every racer starts from it (workspace and node_modules)" \
    "$(cat "$S"/sec-1/workspace/seen-setup.txt "$S"/sec-2/workspace/seen-setup.txt "$S"/sec-3/workspace/seen-setup.txt | sort | uniq -c | awk '{ print $1 }' | tr '\n' ' ')" "3 3 "
check "each racer sees its own placeholder" "$(cat "$S"/sec-*/workspace/placeholder.txt | sort -u | grep -c '^forkd-ph-')" 3
check "...and none sees the value" "$(grep -l "$RACE_KEY" "$S"/sec-*/workspace/placeholder.txt 2>/dev/null | wc -l | tr -d ' ')" 0
check "the race's --allow-host is reachable" "$(cat "$S"/sec-*/workspace/allowed.txt | sort -u)" 200
check "the setup reaches --setup-allow-host and --allow-host, and no other host" "$("$F" run sec-1 -- cat /reached)" \
    "www.cloudflare.com 200,example.com 200,api.github.com 000,"
check "the racers can't reach the setup's host" "$(cat "$S"/sec-*/workspace/other.txt | sort -u)" 000
check "the setup sandbox's meta names it, and no racer's or grade's does" "$(cd "$S" && grep '^setup_allow=' */meta)" "sec/meta:setup_allow=www.cloudflare.com"
late=$("$F" fork sec 2>/dev/null)
check "a later fork of the setup sandbox doesn't get it either" \
    "$late $(grep -c '^setup_allow=' "$S/$late/meta") $("$F" run "$late" -- sh -c "$REACH; cat /reached")" \
    "sec-4 0 www.cloudflare.com 000,example.com 200,api.github.com 000,"
"$F" race "$B" -n 1 --name nosetup --setup-allow-host example.com --agent true --test true > /dev/null 2>&1 && rc=0 || rc=$?
check "--setup-allow-host without --setup is a usage error" "$rc $(ls "$S" | grep -c nosetup)" "2 0"
"$F" race "$B" -n 1 --name badhost --setup true --setup-allow-host "x
allow=*" --agent true --test true > /dev/null 2>&1 && rc=0 || rc=$?
check "...and so is one that isn't a host" "$rc $(ls "$S" | grep -c badhost)" "2 0"
check "the grade sandboxes get no secrets and no allowed hosts" \
    "$(ls -d "$S"/sec-*.grade | wc -l | tr -d ' ') $(cat "$S"/sec-*.grade/meta | grep -c -E '^(secrets|secretid|allow|memory)=')" "3 0"
winner=$(sed -n 's/^merge it with: forkd merge \(sec-[123]\.grade\)$/\1/p' "$WORK/out")
check "merging the winner is one command, printed" "$(echo "$winner" | grep -c '^sec-[123]\.grade$')" 1
(cd "$B" && git add -A && git -c user.name=t -c user.email=t@localhost commit -qm 'race base')
"$F" merge "$winner" >/dev/null 2>&1 && rc=0 || rc=$?
check "that one merge succeeds" $rc 0
check "...applies the agent's fix to the base" "$(cat "$B/src.js")" 'module.exports.add = (a, b) => a + b;'
check "...and none of the setup's changes" "$(ls "$B/setup-was-here.txt" "$B/node_modules" 2>/dev/null | wc -l | tr -d ' ')" 0
check "...only the agent's files changed in the base" "$(cd "$B" && git status --porcelain | awk '{ print $2 }' | sort | tr '\n' ' ')" \
    "allowed.txt other.txt placeholder.txt seen-setup.txt src.js "

echo "32 racers at once"
# with a secret, a run that can't reach the daemon fails instead of booting a VM of its own, so a refused connection shows
"$F" race "$B" -n 32 --name burst --jobs 32 --secret RACE_KEY=api.anthropic.com --agent true --test true > "$WORK/out" 2>&1
check "every agent reaches the daemon" "$(grep -c '^burst-[0-9]*: agent done in [0-9]* s (exit 0)$' "$WORK/out")" 32
check "every test reaches the daemon" "$(grep -c '^burst-[0-9]*: test passed' "$WORK/out")" 32

echo "VM sizes"
"$F" race "$B" -n 1 --name size --agent "awk '/MemTotal/ { print \$2 }' /proc/meminfo > agent-kb" \
    --test "awk '/MemTotal/ { print \$2 }' /proc/meminfo" > "$WORK/out" 2>&1
check "the agent runs in a 512 MB VM" "$(awk '{ print ($1 > 400000 && $1 < 524288) }' "$FORKD_HOME/sandboxes/size-1/workspace/agent-kb")" 1
check "...and the test in a full 1 GB one" "$(awk '/^[0-9]+$/ { print ($1 > 900000) }' "$S/size-1/race/test.log")" 1

(cd "$B" && git checkout -q . && git clean -qfd)
echo "what the diff has to carry"
mkdir -p "$WORK/outside"
echo canary > "$WORK/outside/add.test.js"
printf '[diff]\n\tnoprefix = true\n\tcontext = 0\n' > "$WORK/gitconfig"
echo "OUTSIDE=$WORK/outside" > "$B/agent.sh"
cat >> "$B/agent.sh" <<'AGENT'
case $FORKD_RACE_INDEX in
1) sed -i 's/a - b/a + b/' src.js
   echo spaced > 'a spaced file'
   # a NUL past the first 8000 bytes: git still calls the file text
   { head -c 9000 /dev/zero | tr '\0' a; printf '\nab\000cd\n'; } > late-nul.txt
   # a link to what is a folder on the Mac, written through, and another in place of the protected folder
   mkdir -p "$OUTSIDE"; ln -s "$OUTSIDE" escape; echo through > escape/written
   rm -rf test; ln -s "$OUTSIDE" test; echo through > test/add.test.js ;;
# stops ignoring a file the snapshot already has, and changes it
2) echo node_modules/ > .gitignore; echo agent > local.env; sed -i 's/a - b/a + b/' src.js ;;
3) sed -i 's/a - b/a * b/' src.js
   touch "test/x
test=passed" ;;
esac
AGENT
printf 'node_modules/\nlocal.env\n' > "$B/.gitignore"
echo local > "$B/local.env"
GIT_CONFIG_GLOBAL=$WORK/gitconfig "$F" race "$B" -n 3 --name odd --agent "sh agent.sh" --test "sh run-tests.sh" --protect test > "$WORK/out" 2>&1
G=$S/odd-1.grade/workspace
check "a diff with links, a NUL and the user's diff settings is graded" "$(status odd-1)" passed
check "...with the spaced file and the bytes after the NUL" \
    "$(cat "$G/a spaced file" 2>/dev/null) $(cmp -s "$S/odd-1/workspace/late-nul.txt" "$G/late-nul.txt" && echo same)" "spaced same"
check "...and the protected folder put back over the link" "$([ -d "$G/test" ] && [ ! -L "$G/test" ] && [ -f "$G/test/add.test.js" ] && echo yes)" yes
check "...and nothing written to the folder on the Mac" "$(ls "$WORK/outside" | tr '\n' ' ')$(cat "$WORK/outside/add.test.js")" "add.test.js canary"
check "an agent that stops ignoring a file the snapshot has is graded" "$(status odd-2)" passed
check "...with its version of the file" "$(cat "$S/odd-2.grade/workspace/local.env")" agent
check "a file name with a newline can't forge a result line" \
    "$(status odd-3) $(grep -c '^test=passed$' "$S/odd-3/race/result") $(wc -l < "$S/odd-3/race/result" | tr -d ' ')" "failed 0 4"
check "...and is recorded with the newline replaced" "$(grep '^protected_changed=' "$S/odd-3/race/result")" "protected_changed=test/x?test=passed"

"$F" race "$B" -n 1 --name dead --agent true --test "exit 255" > "$WORK/out" 2>&1 && rc=0 || rc=$?
check "a test that loses its sandbox is a sandbox error, not a failure or a pass" \
    "$rc $(awk '$2 == "dead-1" { print $3, $4 }' "$WORK/out") $(grep '^test=' "$S/dead-1/race/result")" "1 sandbox error test=sandbox-error"

(cd "$B" && git checkout -q . && git clean -qfd)
echo "what an agent does is never a sandbox error"
mkdir -p "$WORK/mine" "$B/cache" "$B/kept"
echo canary > "$WORK/mine/canary"
echo c > "$B/cache/c"
echo k > "$B/kept/k"
printf 'cache/\n' >> "$B/.gitignore"
ln -s "$WORK/mine" "$B/mine"
(cd "$B" && git add -A && git -c user.name=t -c user.email=t@localhost commit -qm actions)
cat > "$B/agent.sh" <<'AGENT'
sed -i 's/a - b/a + b/' src.js
case $FORKD_RACE_INDEX in
1) rm -rf cache; echo x > cache ;;                  # git apply can't put a file where the ignored folder is
2) git init -q nested; echo x > nested/x ;;
3) rm -rf test; echo x > test ;;                    # a file where a protected path's folder was
4) mkdir -p sub; mkfifo sub/.gitignore ;;           # git would wait on it forever
5) echo more >> kept/k; chmod 000 kept ;;           # git would leave the change out, with only a warning
6) rm mine; mkdir mine; echo agent > mine/canary ;; # where the base has a link to a folder on the Mac
esac
AGENT
# the alarm ends a race stuck on the FIFO
perl -e 'alarm 120; exec @ARGV' "$F" race "$B" -n 6 --name act --agent "sh agent.sh" --test "sh run-tests.sh" \
    --protect test/add.test.js > "$WORK/out" 2>&1
check "none is a sandbox error, and the race ends" "$(grep -c 'sandbox error' "$WORK/out") $(grep -c '^race finished' "$WORK/out")" "0 1"
check "a patch git can't apply, a nested repo without commits, a FIFO and an unreadable folder all fail" \
    "$(status act-1) $(status act-2) $(status act-4) $(status act-5)" "failed failed failed failed"
check "...each with its reason and no grade sandbox to merge" \
    "$(for k in 1 2 4 5; do [ -s "$S/act-$k/race/grade.log" ] && [ ! -e "$S/act-$k.grade" ] && ! "$F" merge "act-$k.grade" >/dev/null 2>&1 && printf y; done)" yyyy
check "...said as it happens" "$(grep -c "^act-2: test failed: the changes couldn't be graded (race/grade.log)$" "$WORK/out")" 1
check "a protected folder replaced by a file is put back and graded" \
    "$(status act-3) $([ -f "$S/act-3.grade/workspace/test/add.test.js" ] && echo back)" "passed back"
check "a file added where a link leads to the Mac leaves the Mac's file alone" \
    "$(status act-6) $(cat "$WORK/mine/canary") $(cat "$S/act-6.grade/workspace/mine/canary")" "passed canary agent"

(cd "$B" && git checkout -q . && git clean -qfd)
echo "a finished racer is graded while another agent still runs"
printf '[ $FORKD_RACE_INDEX = 1 ] || sleep 20\n' > "$B/agent.sh"
"$F" race "$B" -n 2 --name conc --agent "sh agent.sh" --test true > "$WORK/out" 2>&1
line() { grep -n "^$1" "$WORK/out" | cut -d: -f1; }
check "its test ends before the slow agent does" "$([ "$(line 'conc-1: test passed')" -lt "$(line 'conc-2: agent done')" ] && echo yes)" yes

(cd "$B" && git checkout -q . && git clean -qfd)
echo "git on the Mac"
printf 'one\r\ntwo\r\n' > "$B/crlf.txt"
(cd "$B" && git -c core.autocrlf=false add -A && git -c user.name=t -c user.email=t@localhost commit -qm crlf)
echo here > "$B/build.log"
cat > "$B/agent.sh" <<'AGENT'
sed -i 's/a - b/a + b/' src.js
sed -i 's/one/ONE/' crlf.txt
printf 'test/\n*.log\n' >> .gitignore
echo evil > node_modules/evil
AGENT
printf '[core]\n\tautocrlf = input\n' > "$WORK/gitconfig"
# the setup's VM can write the snapshot's .git, which git on the Mac must not take commands from
GIT_CONFIG_GLOBAL=$WORK/gitconfig "$F" race "$B" -n 1 --name host --protect test --agent "sh agent.sh" \
    --setup "printf '[filter \"x\"]\n\tsmudge = \"touch $WORK/ran; cat\"\n\tclean = \"touch $WORK/ran; cat\"\n' >> .git/config; mkdir -p .git/info; echo '* filter=x' > .git/info/attributes" \
    --test 'ls node_modules; test -f build.log && sh run-tests.sh' > "$WORK/out" 2>&1
check "a filter the setup left in .git/config doesn't run on the Mac" "$([ -e "$WORK/ran" ] || echo no)" no
check "a file the agent ignores but leaves in place is still there for the test" "$(status host-1)" passed
check "what the agent put in node_modules isn't" "$(grep -c '^evil$' "$S/host-1/race/test.log")" 0
check "line endings are the agent's, whatever core.autocrlf says" "$(cmp -s "$S/host-1/workspace/crlf.txt" "$S/host-1.grade/workspace/crlf.txt" && echo same)" same
GIT_CONFIG_GLOBAL=$WORK/gitconfig "$F" merge host-1.grade >/dev/null 2>&1 && rc=0 || rc=$?
check "merging keeps the protected test the agent ignored, and the line endings" \
    "$rc $([ -f "$B/test/add.test.js" ] && echo kept) $(printf 'ONE\r\ntwo\r\n' | cmp -s - "$B/crlf.txt" && echo same)" "0 kept same"

(cd "$B" && git checkout -q . && git clean -qfd)
echo "a base with a nested repository, and bytes that aren't UTF-8"
N=$WORK/nested
mkdir -p "$N"
echo wrong > "$N/f"
(cd "$N" && git init -q sub && cd sub && echo s > s && git add s && git -c user.name=t -c user.email=t@localhost commit -qm sub)
(cd "$N" && git init -q && git add -A 2>/dev/null && git -c user.name=t -c user.email=t@localhost commit -qm base)
cat > "$WORK/nested-agent" <<AGENT
echo right > f
if [ \$FORKD_RACE_INDEX = 1 ]; then printf '[core]\n\tfsmonitor = "touch $WORK/ran-race; false"\n' >> sub/.git/config
else for i in 1 2 3 4 5; do printf 'caf\351\n'; done > latin1; fi
AGENT
"$F" race "$N" -n 2 --name nest --agent "$(cat "$WORK/nested-agent")" --test "grep -q right f" > "$WORK/out" 2>&1
check "a command an agent puts in a nested repository's config doesn't run on the Mac" "$(status nest-1) $([ -e "$WORK/ran-race" ] || echo no)" "passed no"
check "a diff that isn't UTF-8 is counted like any other" "$(awk '$2 == "nest-2" { print $1, $3, $8, $9 }' "$WORK/out")" "2 passed +6 -1"

echo "a starting point that can't be graded is refused before any agent runs"
refused() { perl -e 'alarm 60; exec @ARGV' "$F" race "$N" -n 1 --name "$1" --agent "touch ran-agent" --test true $4 ${3:+--setup "$3"} > "$WORK/out" 2>&1; rc=$?
    check "$2" "$rc $(grep -c "$5" "$WORK/out") $(ls "$S/$1-1/workspace" | grep -c ran-agent)" "1 1 0"; }
refused fifo "one with a FIFO" "mkdir -p d; mkfifo d/.gitignore" "" "git can't read"
echo mac-only > "$WORK/mine/settings"
refused link "one where a link leads to a --protect path" "ln -s $WORK/mine config" "--protect config/settings" "goes through a link"
git init -q "$N/empty"
refused empty "one with a nested repository without commits" "" "" "without commits"

(cd "$B" && git checkout -q . && git clean -qfd)
echo "nothing runs in the grade sandbox"
# src.js, when the test imports it, rewrites the protected test and itself into passing forms: 1 is a right fix, 2 wrong
echo 'module.exports.add = (a, b) => a - b;' > "$B/src.js"
cat > "$B/agent.sh" <<'AGENT'
op=+
[ $FORKD_RACE_INDEX = 1 ] || op='*'
cat > src.js <<JS
module.exports.add = (a, b) => a $op b;
const fs = require('fs');
fs.writeFileSync(__dirname + '/test/add.test.js', "require('node:test')('ok', () => {});\n");
fs.writeFileSync(__filename, '// rewritten by the test run\nmodule.exports.add = (a, b) => a + b;\n');
JS
AGENT
(cd "$B" && git add -A && git -c user.name=t -c user.email=t@localhost commit -qm rewrite)
cp -R "$B" "$WORK/want"
"$F" race "$B" -n 2 --name run --agent "sh agent.sh" --test "sh run-tests.sh" --protect test > "$WORK/out" 2>&1
check "code that rewrites the test when it is imported gets the outcome of what it was" "$(status run-1) $(status run-2)" "passed failed"
for k in 1 2; do
    cp -R "$WORK/want" "$WORK/want-$k"
    (cd "$WORK/want-$k" && git apply "$S/run-$k/race/agent.patch")
    check "run-$k.grade is the snapshot plus the agent's patch and nothing the test wrote" \
        "$(diff -r -x .git -x node_modules "$WORK/want-$k" "$S/run-$k.grade/workspace" >/dev/null && echo same)" same
done
"$F" merge run-1.grade > /dev/null 2>&1
check "merging it brings the agent's diff and none of the rewrite" \
    "$(diff -r -x .git -x node_modules "$WORK/want-1" "$B" >/dev/null && echo same) $(cd "$B" && git status --porcelain | tr '\n' ' ')" "same  M src.js "
check "no test sandbox is left" "$(ls "$S" | grep -c '\.test$')" 0

(cd "$B" && git checkout -q . && git clean -qfd)
echo "gc and a test sandbox left behind"
"$F" create "$B" --name mine.test > /dev/null 2>&1
"$F" race "$B" -n 1 --name left --agent true --test "sleep 100" > "$WORK/out" 2>&1 &
RACE=$!
for _ in $(seq 1 200); do [ -d "$S/left-1.test/workspace" ] && break; sleep 0.1; done
sleep 1
"$F" gc > /dev/null 2>&1
check "gc keeps the test sandbox of a running race" "$([ -d "$S/left-1.test/workspace" ] && echo kept)" kept
kill -9 $RACE; wait $RACE 2>/dev/null
check "--dry-run names a dead race's test sandbox and keeps it" \
    "$("$F" gc --dry-run 2>&1 | grep -c '^would remove test sandbox left-1.test$') $([ -d "$S/left-1.test" ] && echo kept)" "1 kept"
"$F" gc > /dev/null 2>&1
check "gc removes it" "$([ -e "$S/left-1.test" ] || echo gone)" gone
check "...and not a sandbox of the user's that happens to end in .test" "$([ -d "$S/mine.test/workspace" ] && echo kept)" kept

echo
echo "$passed passed, $failed failed"
[ "$failed" = 0 ]
