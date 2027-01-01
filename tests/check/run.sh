#!/bin/sh
# forkd check, and race and tree's --expect-passes, no model. The base has a bug two tests find; fix.patch fixes it.
# Not covered: a test that times out, since check's limit is race's 600 s and has no flag.
# usage: tests/check/run.sh   (needs ./forkd built and guest/)
set -u
cd "$(dirname "$0")/../.."
F=$PWD/forkd
WORK=$(mktemp -d /tmp/forkd-check.XXXXXX)
export FORKD_HOME=$WORK/home
S=$FORKD_HOME/sandboxes
mkdir -p "$FORKD_HOME"
"$F" daemon --pool 4 > "$WORK/daemon.log" 2>&1 &
DAEMON=$!
trap 'kill $DAEMON 2>/dev/null; chmod -R u+rwx "$WORK"; rm -rf "$WORK"' EXIT
for _ in $(seq 1 100); do grep -q "warm VM ready" "$WORK/daemon.log" && break; sleep 0.1; done
passed=0 failed=0
check() { if [ "$2" = "$3" ]; then echo "ok    $1"; passed=$((passed + 1)); else echo "FAIL  $1 (got '$2', want '$3')"; failed=$((failed + 1)); fi; }
commit() { (cd "$1" && git init -q && git add -A && git -c user.name=t -c user.email=t@localhost commit -qm base); }
left() { ls "$S" 2>/dev/null | tr '\n' ' '; }
# run_check ARGS...: forkd check, its output in $WORK/out, its exit status in $rc
run_check() { "$F" check "$@" > "$WORK/out" 2>&1 && rc=0 || rc=$?; }
verdict() { grep "  $1: " "$WORK/out" | sed 's/  .*//'; }
verdicts() { echo "$(verdict 'start fails'), $(verdict 'fix passes'), $(verdict 'not flaky')"; }
kept() { sed -n 's/^kept in //p' "$WORK/out"; }

B=$WORK/base
mkdir -p "$B/test"
echo 'module.exports.add = (a, b) => a - b;' > "$B/src.js"
cat > "$B/test/add.test.js" <<'JS'
const test = require('node:test'), assert = require('node:assert');
test('two and three', () => assert.strictEqual(require('../src').add(2, 3), 5));
test('one and one', () => assert.strictEqual(require('../src').add(1, 1), 2));
JS
commit "$B"
# patch_of NAME SED: the diff that running SED over src.js makes, in $WORK/NAME.patch
patch_of() { (cd "$B" && sed "$2" src.js > t && mv t src.js && git diff > "$WORK/$1.patch" && git checkout -q src.js); }
patch_of fix 's/a - b/a + b/'
patch_of wrong 's/a - b/a * b/'
sed 's/a - b;/a - b - 1;/' "$WORK/fix.patch" > "$WORK/stale.patch"

echo "a valid task"
run_check "$B" --test "node --test" --fix "$WORK/fix.patch" --protect test
check "all three checks pass" "$(verdicts)" "ok, ok, ok"
check "...with the fix's pass count, and exit 0" "$(grep '^passes=' "$WORK/out") $rc" "passes=2 0"
check "no sandbox is left" "$([ -d "$(kept)" ] && echo ran) $(left)" "ran "
check "the result is kept" "$(tr '\n' ' ' < "$(kept)/check")" "start_fails=ok fix_passes=ok not_flaky=ok runs=3 passes=2 "
check "...with every run's log and each grade's" "$(ls "$(kept)" | tr '\n' ' ')" \
    "check fix-1.log fix-2.log fix-3.log fix-grade.log start-1.log start-2.log start-3.log start-grade.log "

echo "a task whose test needs a setup"
# the tool is outside the workspace, as what pip or npm -g installs is; run 1 of a second setup would log twice
SETUP='echo ran >> /setup.log; printf "#!/bin/sh\nwc -l < /setup.log; exec node --test\n" > /usr/local/bin/tool; chmod +x /usr/local/bin/tool'
run_check "$B" --test tool --fix "$WORK/fix.patch" --protect test --runs 2
check "fails 'fix passes' without it" "$(verdict 'fix passes') $rc" "FAIL 1"
run_check "$B" --test tool --fix "$WORK/fix.patch" --protect test --runs 2 --setup "$SETUP"
check "passes with it" "$(verdicts) $(grep '^passes=' "$WORK/out") $rc" "ok, ok, ok passes=2 0"
check "...from one run of the setup" "$(for log in "$(kept)"/start-?.log "$(kept)"/fix-?.log; do head -n 1 "$log" | tr -d ' '; done | tr '\n' ' ')" "1 1 1 1 "
check "...and no sandbox or snapshot is left" "$(left)$(ls "$FORKD_HOME/snapshots")" ""
run_check "$B" --test "node --test" --fix "$WORK/fix.patch" --setup "echo no such package; exit 3"
check "a setup that fails is named, with its output, and leaves nothing" \
    "$rc $(grep -c 'the setup command failed' "$WORK/out") $(grep -c '^no such package' "$WORK/out") $(left)" "1 1 1 "
NET='for h in pypi.org example.com; do curl -s -o /dev/null --max-time 10 https://$h/ && echo $h; done'
run_check "$B" --test "cat /reached; $NET; node --test" --fix "$WORK/fix.patch" --runs 1 --setup "{ $NET; } > /reached; true" --allow-host pypi.org
check "the setup reaches only the host it is allowed, and the test none" "$(grep -c '^pypi.org$' "$(kept)/fix-1.log") $(grep -c '^example.com$' "$(kept)/fix-1.log") $rc" "1 0 0"
run_check "$B" --test "cat /reached; $NET; node --test" --fix "$WORK/fix.patch" --runs 1 --setup "{ $NET; } > /reached; true" --setup-allow-host pypi.org
check "...the same with --setup-allow-host" "$(grep -c '^pypi.org$' "$(kept)/fix-1.log") $(grep -c '^example.com$' "$(kept)/fix-1.log") $rc" "1 0 0"

echo "a base that already passes"
run_check "$B" --test true --fix "$WORK/fix.patch" --runs 2
check "fails 'start fails'" "$(verdicts) $rc $(left)" "FAIL, ok, ok 1 "

echo "a wrong fix"
run_check "$B" --test "node --test" --fix "$WORK/wrong.patch" --runs 2
check "fails 'fix passes'" "$(verdicts) $rc $(left)" "ok, FAIL, ok 1 "
check "...with no pass count" "$(grep -c '^passes= (the fix' "$WORK/out") $(grep '^passes=' "$(kept)/check")" "1 passes="

echo "a fix that doesn't apply"
run_check "$B" --test "node --test" --fix "$WORK/stale.patch" --runs 2
check "fails 'fix passes' with git's reason" "$(verdicts) $rc $(grep -c 'fix passes: the fix can.t be applied: .*patch does not apply' "$WORK/out")" \
    "ok, FAIL, can't check 1 1"
check "...and leaves no sandbox" "$([ -d "$(kept)" ] && echo ran) $(left)" "ran "

echo "what grading would do to an agent's change happens to the fix too"
I=$WORK/ignored
mkdir -p "$I/gen"
echo "module.exports = require('./gen/v');" > "$I/src.js"
printf 'gen/\n' > "$I/.gitignore"
commit "$I"
(cd "$I" && echo "module.exports = 1;" > gen/v.js && git add -f gen/v.js && git diff --cached > "$WORK/ignored.patch" && git rm -q -f --cached gen/v.js && rm gen/v.js)
run_check "$I" --test "node src.js" --fix "$WORK/ignored.patch" --runs 1
check "a fix that needs an ignored file fails, as it would for an agent" "$(verdicts) $rc" "ok, FAIL, ok 1"
(cd "$B" && echo "require('node:test')('ok', () => {});" > test/add.test.js && git diff > "$WORK/cheat.patch" && git checkout -q test)
run_check "$B" --test "node --test" --fix "$WORK/cheat.patch" --protect test --runs 1
check "a fix that changes the protected test fails" "$(verdict 'fix passes')" FAIL
run_check "$B" --test "node --test" --fix "$WORK/cheat.patch" --runs 1
check "...and passes when the test isn't protected" "$(verdict 'fix passes')" ok

echo "a pass count that changes from run to run"
run_check "$B" --test 'echo "# pass $(od -An -N2 -tu2 /dev/urandom | tr -d " ")"; echo "# fail 0"; grep -q "a + b" src.js' --fix "$WORK/fix.patch" --runs 6
check "fails 'not flaky', though every run passes" "$(verdicts) $rc $(grep -c '^passes= (the runs' "$WORK/out")" "ok, ok, FAIL 1 1"

echo "a base with a long name"
LONG=$WORK/$(printf 'n%.0s' $(seq 1 245))
cp -R "$B" "$LONG"
run_check "$LONG" --test "node --test" --fix "$WORK/fix.patch" --runs 1
check "is checked like any other" "$(verdicts) $rc" "ok, ok, ok 0"
rm -rf "$LONG"

echo "a test that passes at random half the time"
# Start and fixed runs are each a fair coin, so a wrong "ok" needs all 12 start runs to agree and all 12 fixed runs:
# (2 x 2^-12)^2 = 2^-22, about 1 in 4 million.
run_check "$B" --test '[ $(($(od -An -N1 -tu1 /dev/urandom) % 2)) = 0 ]' --fix "$WORK/fix.patch" --runs 12
check "fails 'not flaky'" "$(verdict 'not flaky') $rc $(left)" "FAIL 1 "

echo "a test that loses its sandbox"
run_check "$B" --test "exit 255" --fix "$WORK/fix.patch" --runs 1
check "can't be checked" "$(verdicts) $rc $(left)" "can't check, can't check, can't check 1 "

echo "usage errors"
usage_of() { "$F" check "$@" > "$WORK/out" 2>&1; echo $?; }
check "a patch that isn't there is named" "$(usage_of "$B" --test true --fix "$WORK/none") $(grep -c "can't read --fix" "$WORK/out")" "2 1"
check "--allow-host without --setup" "$(usage_of "$B" --test true --fix "$WORK/fix.patch" --allow-host pypi.org)" 2
check "--setup-allow-host without --setup" "$(usage_of "$B" --test true --fix "$WORK/fix.patch" --setup-allow-host pypi.org) $(grep -c '^usage:' "$WORK/out")" "2 1"
check "no --fix, no --test, a patch that isn't there, a bad --protect or --runs" \
    "$(usage_of "$B" --test true) $(usage_of "$B" --fix "$WORK/fix.patch") $(usage_of "$B" --test true --fix "$WORK/none") $(usage_of "$B" --test true --fix "$WORK/fix.patch" --protect ../x) $(usage_of "$B" --test true --fix "$WORK/fix.patch" --runs 65) $(left)" \
    "2 2 2 2 2 "

echo "the pass count, from the test's summary"
# the test prints logs/NAME, fails until fix.patch is in, and exits 0 after
L=$WORK/logs
mkdir -p "$L/logs"
cp "$B/src.js" "$L"
printf 'TAP version 13\n# tests 4\n# pass 3\n# fail 0\n# cancelled 0\n' > "$L/logs/tap"
printf 'ℹ tests 4\nℹ pass 4\nℹ fail 0\nℹ cancelled 0\n' > "$L/logs/spec"
printf '====== 5 passed, 1 skipped, 2 xfailed, 1 xpassed in 0.12s ======\n' > "$L/logs/pytest"
printf '6 passed in 65.01s (0:01:05)\n' > "$L/logs/quiet"
printf '8 passed, 3 subtests passed in 0.00s\n' > "$L/logs/subtests"
printf 'ℹ pass 9\nℹ fail 0\ncaf\351\n# pass 7\n# fail 0\n' > "$L/logs/last"
printf '# pass 2\nsomething else\n# fail 0\nran 3 passed in all\n' > "$L/logs/none"
printf '===== 3 failed, 5 passed in 0.12s =====\n' > "$L/logs/failures"
printf '1 passed, 1 error in 0.1s\n' > "$L/logs/errors"
commit "$L"
passes_of() { run_check "$L" --test "cat logs/$1; grep -q 'a + b' src.js" --fix "$WORK/fix.patch" --runs 1; sed -n 's/^passes=//p' "$WORK/out"; }
check "node's TAP reporter" "$(passes_of tap)" 3
check "node's spec reporter" "$(passes_of spec)" 4
check "pytest, padded, with skips and expected failures" "$(passes_of pytest)" 5
check "pytest -q, over a minute" "$(passes_of quiet)" 6
check "pytest -q with subtests" "$(passes_of subtests)" 8
check "the last summary wins, after a byte that isn't UTF-8" "$(passes_of last)" 7
check "a log with none" "$(passes_of none)" " (no test summary forkd reads was found)"
check "a summary with failures gives no count, though the test exits 0" \
    "$(passes_of failures)|$(passes_of errors)" \
    " (the summary counts failures, though the test exits 0)| (the summary counts failures, though the test exits 0)"

echo "a check that is killed"
"$F" check "$B" --test "sleep 100" --fix "$WORK/fix.patch" > "$WORK/out" 2>&1 &
CHECK=$!
for _ in $(seq 1 200); do ls "$S"/check-*.test/workspace >/dev/null 2>&1 && break; sleep 0.1; done
sleep 1
"$F" gc > /dev/null 2>&1
running=$(ls "$S" | wc -l | tr -d ' ')
check "gc keeps the sandboxes of a running check" "$running" 3
kill -9 $CHECK; wait $CHECK 2>/dev/null
"$F" gc > /dev/null 2>&1
check "...and removes them once it is killed" "$running $(left)" "3 "

echo "--expect-passes on race"
# 1 makes the code under test end the run early: node --test then exits 0 and counts the whole file as one passing test
# 2 is right, 3 is right and skips a test, so its run has one pass fewer
cat > "$B/agent.sh" <<'AGENT'
case $FORKD_RACE_INDEX in
1) sed -i '1s/^/process.exit(0);\n/' src.js ;;
2) sed -i 's/a - b/a + b/' src.js ;;
3) sed -i 's/a - b/a + b/' src.js; sed -i "s/^test('one and one'/test.skip('one and one'/" test/add.test.js ;;
esac
AGENT
(cd "$B" && git add -A && git -c user.name=t -c user.email=t@localhost commit -qm agent)
# field RACER KEY: a line of its race/result
field() { sed -n "s/^$2=//p" "$S/$1/race/result"; }
"$F" race "$B" -n 3 --name count --agent "sh agent.sh" --test "node --test" --expect-passes 2 > "$WORK/out" 2>&1 && rc=0 || rc=$?
check "a racer that exits at import is failed, though its test exits 0" "$(field count-1 test) $(field count-1 passes)" "failed 1"
check "...with the reason in grade.log" "$(cat "$S/count-1/race/grade.log")" "test: 1 passed and 0 failed, not 2 passed"
check "...and as it happens" "$(grep -c '^count-1: test failed: 1 passed and 0 failed, not 2 passed (race/grade.log)$' "$WORK/out")" 1
check "a correct racer passes, with its count" "$rc $(field count-2 test) $(field count-2 passes)" "0 passed 2"
check "a racer whose test run skips one is failed" "$(field count-3 test) $(field count-3 passes)" "failed 1"
# plain node --test runs any file named like a test: naming the protected ones keeps an agent's own out of the count
cat > "$WORK/extra" <<'AGENT'
if [ $FORKD_RACE_INDEX = 1 ]; then sed -i '1s/^/process.exit(0);\n/' src.js; echo '// nothing' > src.test.js
else sed -i 's/a - b/a + b/' src.js; echo "require('node:test')('mine', () => {});" > src.test.js; fi
AGENT
"$F" race "$B" -n 2 --name extra --agent "$(cat "$WORK/extra")" --test "node --test test/*.test.js" --protect test --expect-passes 2 > "$WORK/out" 2>&1
check "with the test files named, a file added to make up the count doesn't, and an honest extra test does no harm" \
    "$(field extra-1 test) $(field extra-1 passes), $(field extra-2 test) $(field extra-2 passes)" "failed 1, passed 2"
check "a count that isn't a whole number is a usage error" \
    "$(for n in 2x 2.9 4294967298 0 ''; do "$F" race "$B" -n 1 --name bad --agent true --test true --expect-passes "$n" > /dev/null 2>&1; printf '%s ' $?; done)" "2 2 2 2 2 "
"$F" race "$B" -n 1 --name free --agent "sh agent.sh" --test "node --test" > "$WORK/out" 2>&1
check "without the flag the early exit still passes, and passes= is recorded" "$(field free-1 test) $(field free-1 passes)" "passed 1"
"$F" race "$B" -n 1 --name mute --agent true --test true --expect-passes 2 > "$WORK/out" 2>&1
check "a test with no summary is failed" "$(cat "$S/mute-1/race/grade.log")" "test: no test summary, not 2 passed"
"$F" race "$B" -n 1 --name slow --agent true --test "sleep 30" --test-timeout 2 --expect-passes 2 > "$WORK/out" 2>&1
"$F" race "$B" -n 1 --name lost --agent true --test "exit 255" --expect-passes 2 > "$WORK/out" 2>&1
check "a timeout and a sandbox error stay what they are" "$(field slow-1 test) $(field lost-1 test)" "timeout sandbox-error"

echo "--expect-passes on tree"
M=$WORK/modules
mkdir -p "$M/test"
for x in a b; do
    echo "module.exports = () => 'wrong';" > "$M/$x.js"
    echo "require('node:test')('$x', () => require('node:assert').strictEqual(require('../$x')(), '$x'));" > "$M/test/$x.test.js"
done
echo 'x=${FORKD_TASK#fix }; echo "module.exports = () => '"'\$x'"';" > $x.js' > "$M/agent.sh"
commit "$M"
# every node but the root has its own test, which runs one test where --test runs two
printf 'both | test: node --test test/a.test.js\n  fix a | test: node --test test/a.test.js\n  fix b | test: node --test test/b.test.js\n' > "$WORK/tasks"
tree() { "$F" tree "$M" --name "$1" --tasks "$WORK/tasks" --agent "sh agent.sh" --test "node --test" --expect-passes "$2" > "$WORK/out" 2>&1; }
tree right 2 && rc=0 || rc=$?
check "the root passes with the right count, and nodes with their own test by exit status" \
    "$rc $(field right test) $(field right passes) $(field right-1 test) $(field right-1-1 test) $(field right-1-2 test)" \
    "0 passed 2 passed passed passed"
tree wrong 3 && rc=0 || rc=$?
check "...and fails with a wrong one" "$rc $(field wrong test) $(field wrong-1 test) $(cat "$S/wrong/race/grade.log")" \
    "1 failed passed test: 2 passed and 0 failed, not 3 passed"

# a leaf without its own test, and the test after --resolve, are held to the count too
printf 'exit early\n' > "$WORK/tasks"
resolved() { "$F" tree "$B" --name "$1" --tasks "$WORK/tasks" --agent "sed -i '1s/^/process.exit(0);\\n/' src.js" --test "node --test" --expect-passes 2 --resolve "$2" > "$WORK/out" 2>&1; }
resolved mended "sed -i '1d; s/a - b/a + b/' src.js"
resolved left true
check "a leaf on --test and the test after --resolve are held to the count" \
    "$(field mended-1 test) $(field mended test) $(field mended passes), $(field left test) $(grep -c '^test-after-resolve: 1 passed' "$S/left/race/grade.log")" \
    "failed passed 2, failed 1"

# without a process per file the early exit ends the runner itself, which catches a file with a single test too
single() { "$F" race "$M" -n 1 --name "$1" --agent "echo 'process.exit(0)' > a.js" --test "node --test $2 test/a.test.js" --expect-passes 1 > "$WORK/out" 2>&1; }
single alone ""
single shared --test-isolation=none
check "a one-test file that exits early passes node --test, and fails without test isolation" \
    "$(field alone-1 test) $(field shared-1 test) $(cat "$S/shared-1/race/grade.log")" "passed failed test: no test summary, not 1 passed"

echo "a Python task, with the guest's pytest"
P=$WORK/py
mkdir -p "$P/tests"
echo 'def add(a, b): return a - b' > "$P/calc.py"
printf 'import pytest\nfrom calc import add\n\n@pytest.mark.parametrize("a, b, want", [(2, 3, 5), (1, 1, 2)])\ndef test_add(a, b, want):\n    assert add(a, b) == want\n' > "$P/tests/test_calc.py"
printf '__pycache__/\n.pytest_cache/\n' > "$P/.gitignore"
commit "$P"
(cd "$P" && sed -i '' 's/a - b/a + b/' calc.py && git diff > "$WORK/py.patch" && git checkout -q calc.py)
run_check "$P" --test "python3 -m pytest tests" --fix "$WORK/py.patch" --protect tests
check "all three checks pass, with pytest's count" "$(verdicts) $(grep '^passes=' "$WORK/out") $rc" "ok, ok, ok passes=2 0"
check "...from tests that ran and failed on the base" "$(grep -c '2 failed' "$(kept)/start-1.log")" 1
"$F" race "$P" -n 2 --name pyrace --agent '[ $FORKD_RACE_INDEX = 2 ] || sed -i "s/a - b/a + b/" calc.py' \
    --test "python3 -m pytest tests" --protect tests --expect-passes 2 > "$WORK/out" 2>&1
check "a race grades it by the same count" "$(grep '^test=' "$S/pyrace-1/race/result") $(grep '^test=' "$S/pyrace-2/race/result")" "test=passed test=failed"

echo "the guest's Python"
"$F" create "$P" --name py > /dev/null 2>&1
guest() { "$F" run py -- sh -c "$1" 2>&1 | tail -1; }
check "python is python3" "$(guest 'python -c "print(1 + 1)"')" 2
check "venv makes a working environment, pip included" \
    "$(guest 'python3 -m venv .venv && .venv/bin/python -m pip --version > /dev/null && .venv/bin/python -c "import sys; print(sys.prefix)"')" /workspace/.venv
mkdir -p "$S/py/workspace/pkg"
printf 'from setuptools import setup\nsetup(name="hello-forkd", version="1.0", py_modules=["hello_forkd"])\n' > "$S/py/workspace/pkg/setup.py"
echo 'word = "installed"' > "$S/py/workspace/pkg/hello_forkd.py"
check "pip installs outside a venv" \
    "$(guest 'pip install --no-index --no-build-isolation ./pkg > pip.log 2>&1 || tail -1 pip.log; python3 -c "import hello_forkd; print(hello_forkd.word)"')" installed

echo
echo "$passed passed, $failed failed"
[ "$failed" = 0 ]
