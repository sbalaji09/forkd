#!/bin/sh
# python/trace_to_task.py on made-up sessions (sessions.py): one it accepts, one whose test command it guesses, and
# the refusals. forkd check really runs.
# usage: tests/trace/run.sh   (needs ./forkd built and guest/)
set -u
cd "$(dirname "$0")/../.."
WORK=$(mktemp -d /tmp/forkd-trace.XXXXXX)
export FORKD_HOME=$WORK/home PYTHONDONTWRITEBYTECODE=1
mkdir -p "$FORKD_HOME"
./forkd daemon --pool 2 > "$WORK/daemon.log" 2>&1 &
DAEMON=$!
trap 'kill $DAEMON 2>/dev/null; chmod -R u+rwx "$WORK"; rm -rf "$WORK"' EXIT
for _ in $(seq 1 100); do grep -q "warm VM ready" "$WORK/daemon.log" && break; sleep 0.1; done
passed=0 failed=0
check() { if [ "$2" = "$3" ]; then echo "ok    $1"; passed=$((passed + 1)); else echo "FAIL  $1 (got '$2', want '$3')"; failed=$((failed + 1)); fi; }
python3 tests/trace/sessions.py "$WORK" || exit 1
HOMEDIR=$(cd "$WORK" && pwd -P)
# convert NAME OUT [ARGS...]: the converter on NAME's session, into OUT.task, what it says in OUT.said, its exit status in OUT.rc
convert() { name=$1 out=$WORK/$2; shift 2; HOME=$HOMEDIR python3 python/trace_to_task.py "$WORK/$name.jsonl" --out "$out.task" "$@" > "$out.said" 2>&1; echo $? > "$out.rc"; }
result() { said=$(cat "$WORK/$1.said") rc=$(cat "$WORK/$1.rc") written=$([ -e "$WORK/$1.task" ] && echo written); }
field() { sed -n "s/^$2=//p" "$WORK/$1.task/task"; }
refused() { result "$2"; check "$1" "$said $rc $written" "refused: $3 1 "; }

touch "$WORK/valid/src.js" # git status would now rewrite the index
state() { git -C "$WORK/valid" count-objects; git -C "$WORK/valid" for-each-ref; shasum "$WORK/valid/.git/index"; }
before=$(state)
# each has its own sandboxes and output, so they run at once
JOBS=
for name in valid guessed folder tilde variable nocommits passing onlytests notests dirty network cuda module data mixed merge branch ownfirst others gpu requirements pyproject npm npminstall installed badsetup gone; do convert $name $name & JOBS="$JOBS $!"; done
convert valid dry --dry-run & JOBS="$JOBS $!"
wait $JOBS

echo "a session with commits and new tests"
result dry
check "--dry-run accepts it and writes nothing" "$rc $written" "0 "
result valid
check "is accepted" "$said" "accepted: 2 commits, 1 test files, 1 others, test_source=session, expect_passes=2, in $WORK/valid.task"
check "the session's command is used, on the test file alone and without its variables" "$(field valid test)" "node --test test/add.test.js"
check "the test file is protected" "$(field valid protect)" test/add.test.js
check "the commits are the two inside the session" "$(field valid commits)" \
    "$(git -C "$WORK/valid" rev-parse main~2),$(git -C "$WORK/valid" rev-parse main~1)"
check "the original base is named" "$(field valid base_commit)" "$(git -C "$WORK/valid" rev-parse main~3)"
check "the repo's URL is kept without its token" "$(field valid repo)" "https://example.com/me/calc.git"
check "the prompt is the first thing the person asked" "$(cat "$WORK/valid.task/prompt.txt")" "add() is wrong

fix it"
check "fix.patch changes only the code, without later commits" \
    "$(git apply --numstat "$WORK/valid.task/fix.patch")" "1	1	src.js"
git clone -q "$WORK/valid.task/base.bundle" "$WORK/clone"
check "the bundle has the bug and the new test, and no history" \
    "$(cat "$WORK/clone/src.js") $(ls "$WORK/clone/test") $(git -C "$WORK/clone" rev-list --all --count)" \
    "module.exports.add = (a, b) => a - b; add.test.js 1"
check "the user's repo is untouched" "$(state)" "$before"
./forkd check "$WORK/clone" --test "$(field valid test)" --fix "$WORK/valid.task/fix.patch" --protect test/add.test.js --runs 1 > "$WORK/out" 2>&1
check "the folder alone passes forkd check" "$? $(grep '^passes=' "$WORK/out")" "0 passes=2"
convert valid valid
result valid
check "a folder that exists is not overwritten" "$said" "$WORK/valid.task already exists"

check "a task that needs no install has no setup" "$(grep -c '^setup' "$WORK/valid.task/task")" 0

echo "sessions whose tests need an install"
for task in "requirements:pip install -r requirements.txt:1" "pyproject:pip install -e .:1" "npminstall:npm install --no-save left-pad@1.3.0:2" "installed:pip install -q 'toolz>=1.0':1"; do
    name=${task%%:*} rest=${task#*:}
    result "$name"
    check "$name: setup is '${rest%:*}', and the task is accepted" "$rc $(field "$name" setup) $(field "$name" expect_passes)" "0 ${rest%:*} ${rest##*:}"
    check "$name: the registries are named for the setup" "$(field "$name" setup_allow_host | tr '\n' ' ')" "pypi.org files.pythonhosted.org registry.npmjs.org "
done

result npm
check "a package-lock.json needs no setup, since forkd installs from it" "$rc $(field npm setup) $(field npm expect_passes)" "0  2"

echo "a session that ran no tests"
result guessed
check "gets a guessed command" "$rc $(field guessed test_source) $(field guessed test) $(field guessed expect_passes)" \
    "0 guessed python3 -m pytest tests/test_calc.py 1"

echo "a session that ran its tests in a folder of the repo"
result folder
check "its command runs there, with only a PYTHONPATH inside the repo" "$rc $(field folder test_source) $(field folder test)" \
    "0 session cd backend && env PYTHONPATH=. python3 -m pytest tests/test_calc.py"
check "a remote that is a path on this Mac is not written down" "$(field folder repo) $(grep -c /Users "$WORK/folder.task/task")" "folder 0"

result tilde
check "...also one under ~, and a script has no pass count" "$rc $(field tilde test) $(field tilde expect_passes)" "0 cd sub && sh tests/run.sh "
result variable
check "a folder in a variable is taken for the repo" "$rc $(field variable test)" "0 sh tests/run.sh"

echo "a session that committed on another branch"
result branch
check "its commits there are taken, and nobody else's" "$rc $(field branch commits)" \
    "0 $(git -C "$WORK/branch" rev-parse fix~1),$(git -C "$WORK/branch" rev-parse fix)"
check "...so the fix has only its files" "$(git apply --numstat "$WORK/branch.task/fix.patch")" "2	1	src.js"

result ownfirst
check "its own branch comes first, though another has more commits" "$rc $(field ownfirst commits)" "0 $(git -C "$WORK/ownfirst" rev-parse main)"

echo "refusals"
refused "no commits" nocommits "no commits on the session's branch, or to files it edited on another, while it ran"
refused "tests that pass without the fix" passing "forkd check: start fails: passed 3 of 3 runs"
refused "only tests changed" onlytests "the commits change only tests"
refused "no tests changed" notests "the commits change no tests"
refused "uncommitted changes" dirty "uncommitted changes in files the session committed"
refused "no repo" gone "the session's working directory is gone"
refused "older work between the session's commits" mixed "other commits are mixed in with the session's"
refused "a merge" merge "the session's commits have a merge between them, which brings in other work"
refused "only commits on another branch, to files the session didn't edit" others "no commits on the session's branch, or to files it edited on another, while it ran"
refused "only test data changed" data "none of the changed test files can be run on its own"
refused "a failing test that only mentions CUDA" cuda "forkd check: fix passes: failed 3 of 3 runs"
refused "a module the guest lacks" module "the tests need a module a clean copy doesn't have: nosuchmodule (forkd check: fix passes: failed 3 of 3 runs)"
refused "a test that needs a GPU" gpu "the tests need a GPU (forkd check: fix passes: failed 3 of 3 runs)"
result badsetup
check "a setup that fails" "${said%%: ERROR*} $rc" "refused: the setup fails (pip install -r requirements.txt) 1"
result network
check "a test that needs the network" "${said%% (*} $rc" "refused: the tests need network 1"
check "no sandbox is left" "$(ls "$FORKD_HOME/sandboxes")" ""

echo
echo "$passed passed, $failed failed"
[ "$failed" = 0 ]
