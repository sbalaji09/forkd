#!/bin/sh
# forkd tree (M13-WORKTREES.md) with fake agents, no model. Agents branch on FORKD_TASK, the task line's text.
# usage: tests/tree/run.sh   (needs ./forkd built and guest/)
set -u
cd "$(dirname "$0")/../.."
F=$PWD/forkd
WORK=$(mktemp -d /tmp/forkd-tree.XXXXXX)
export FORKD_HOME=$WORK/home
mkdir -p "$FORKD_HOME"
"$F" daemon --pool 4 > "$WORK/daemon.log" 2>&1 &
DAEMON=$!
trap 'kill $DAEMON 2>/dev/null; rm -rf "$WORK"' EXIT
for _ in $(seq 1 100); do grep -q "warm VM ready" "$WORK/daemon.log" && break; sleep 0.1; done
passed=0 failed=0
check() { if [ "$2" = "$3" ]; then echo "ok    $1"; passed=$((passed + 1)); else echo "FAIL  $1 (got '$2', want '$3')"; failed=$((failed + 1)); fi; }
S=$FORKD_HOME/sandboxes
commit() { (cd "$1" && git init -q && git add -A && git -c user.name=t -c user.email=t@localhost commit -qm base); }
has() { [ -e "$1" ] && echo yes || echo no; }

# modules: src/a.js, b.js and c.js return the wrong letter; one test each
M=$WORK/modules
mkdir -p "$M/src" "$M/test"
for x in a b c; do
    echo "module.exports = () => 'wrong';" > "$M/src/$x.js"
    echo "require('node:test')('$x', () => require('node:assert').strictEqual(require('../src/$x')(), '$x'));" > "$M/test/$x.test.js"
done
echo modules > "$M/INDEX"
cat > "$M/agent.sh" <<'AGENT'
case $FORKD_TASK in
"fix "?) x=${FORKD_TASK#fix }; echo "module.exports = () => '$x';" > src/$x.js ;;
"a as "*) echo "module.exports = () => '${FORKD_TASK#a as }';" > src/a.js ;;
"index "?) x=${FORKD_TASK#index }; echo "module.exports = () => '$x';" > src/$x.js; echo "$x" >> INDEX ;;
esac
AGENT
commit "$M"

echo "a tree that passes"
printf 'first group\n  fix a\n  fix b\nsecond group\n  fix c\n' > "$WORK/tasks"
"$F" tree "$M" --tasks "$WORK/tasks" --agent "sh agent.sh" --test "node --test" > "$WORK/out" 2>&1 && rc=0 || rc=$?
check "exits 0 when the root passes" $rc 0
check "the sandboxes are named by path" "$(ls "$S" | tr '\n' ' ')" "tree tree-1 tree-1-1 tree-1-1.grade tree-1-2 tree-1-2.grade tree-1.grade tree-2 tree-2-1 tree-2-1.grade tree-2.grade tree.grade "
check "every group's test ran after its merges" "$(ls "$S"/tree/race/test.log "$S"/tree-1/race/test.log "$S"/tree-2/race/test.log 2>/dev/null | wc -l | tr -d ' ')" 3
check "...a group whose child was failing goes on up" "$(grep -c '^  tree-1 .*test failed (a child was already failing; going on up)' "$WORK/out")" 1
check "...and the root passes with everything merged" "$(grep -c '^tree .*merged, test passed' "$WORK/out")" 1
check "the merge command is printed" "$(grep -c '^merge it with: forkd merge tree\.grade$' "$WORK/out")" 1
"$F" merge tree.grade > /dev/null 2>&1
check "forkd merge tree.grade applies all three fixes to the base" "$(cat "$M"/src/a.js "$M"/src/b.js "$M"/src/c.js | tr -d '\n')" \
    "module.exports = () => 'a';module.exports = () => 'b';module.exports = () => 'c';"
check "...and nothing else" "$(cd "$M" && git status --porcelain | tr '\n' ' ')" " M src/a.js  M src/b.js  M src/c.js "
rm_line=$(sed -n 's/^remove them all with: forkd \(rm .*\)/\1/p' "$WORK/out")
check "the printed rm command removes every sandbox" "$("$F" $rm_line >/dev/null 2>&1 && ls "$S" | grep -c '^tree')" 0
(cd "$M" && git checkout -q src)

echo "a leaf that edits a protected test"
cat > "$M/agent.sh" <<'AGENT'
x=${FORKD_TASK##* }
echo "module.exports = () => '$x';" > src/$x.js
case $FORKD_TASK in "tamper "*) echo "// tampered" >> test/$x.test.js ;; esac
AGENT
printf 'first group\n  tamper a\n  fix b\nsecond group\n  fix c\n' > "$WORK/tasks"
"$F" tree "$M" --name tamper --tasks "$WORK/tasks" --agent "sh agent.sh" --test "node --test" --protect test > "$WORK/out" 2>&1 && rc=0 || rc=$?
check "the leaf's sandbox keeps what its agent did, and records it" \
    "$(grep -c tampered "$S/tamper-1-1/workspace/test/a.test.js") $(grep '^protected_changed=' "$S/tamper-1-1/race/result")" "1 protected_changed=test/a.test.js"
check "...and none of it goes up the tree" "$rc $(grep -l tampered "$S"/tamper/workspace/test/* "$S"/tamper-1/workspace/test/* "$S"/tamper.grade/workspace/test/* | wc -l | tr -d ' ')" "0 0"
(cd "$M" && git checkout -q . && git clean -qfd)

echo "a leaf whose code rewrites the test when the test imports it"
cat > "$M/agent.sh" <<'AGENT'
x=${FORKD_TASK#fix }
echo "module.exports = () => '$x';" > src/$x.js
if [ $x = a ]; then
    cat >> src/a.js <<'JS'
const fs = require('fs');
fs.writeFileSync(__dirname + '/../test/a.test.js', '// rewritten by the test run\n');
fs.writeFileSync(__filename, '// rewritten by the test run\n' + fs.readFileSync(__filename));
JS
fi
AGENT
printf 'fix a\nfix b\n' > "$WORK/tasks"
"$F" tree "$M" --name run --tasks "$WORK/tasks" --agent "sh agent.sh" --test "node --test" > "$WORK/out" 2>&1
check "neither the leaf's grade, nor what is merged up, nor the root's grade holds what a test wrote" \
    "$(grep -l 'rewritten by' "$S"/run*/workspace/test/*.js | wc -l | tr -d ' ') $(grep -c '^// rewritten' "$S"/run-1.grade/workspace/src/a.js "$S"/run/workspace/src/a.js "$S"/run.grade/workspace/src/a.js | cut -d: -f2 | tr '\n' ' ')" "0 0 0 0 "
check "no test sandbox is left" "$(ls "$S" | grep -c '\.test$')" 0
(cd "$M" && git checkout -q . && git clean -qfd)

echo "a leaf that leaves a git repository layout in a base that isn't one"
E=$WORK/plain
mkdir -p "$E"
echo x > "$E/f"
cat > "$E/agent.sh" <<AGENT
case \$FORKD_TASK in
plant) mkdir -p refs objects; touch refs/keep objects/keep; echo 'ref: refs/heads/main' > HEAD
   printf '[core]\n\tbare = false\n[filter "x"]\n\tsmudge = "touch $WORK/ran; cat"\n\tclean = "touch $WORK/ran; cat"\n' > config
   echo '* filter=x' > .gitattributes ;;
*) echo y > f ;;
esac
AGENT
printf 'plant\nedit\n' > "$WORK/tasks"
"$F" tree "$E" --name plain --tasks "$WORK/tasks" --agent "sh agent.sh" --test true > "$WORK/out" 2>&1 && rc=0 || rc=$?
check "its filter doesn't run on the Mac when the next leaf is merged" "$rc $(has "$WORK/ran") $(cat "$S/plain/workspace/f")" "0 no y"

echo "siblings that conflict"
printf 'first group\n  a as one\n  a as two\nsecond group\n  fix c\n' > "$WORK/tasks"
"$F" tree "$M" --name clash --tasks "$WORK/tasks" --agent "sh agent.sh" --test "node --test" > "$WORK/out" 2>&1 && rc=0 || rc=$?
check "exits 1" $rc 1
check "the group stops with the conflict named" "$(grep -c '^  clash-1 .*conflict merging clash-1-2: CONFLICT (content): Merge conflict in src/a.js' "$WORK/out")" 1
check "its parent is never tested" "$(has "$S/clash/race/test.log") $(grep -c '^clash .*not merged: clash-1 stopped' "$WORK/out")" "no 1"
check "the other group still finishes" "$(has "$S/clash-2/race/test.log")" yes

# notes: a file the tests don't read, so conflict markers left in it don't fail the test
N=$WORK/notes
mkdir -p "$N/test"
printf 'notes\nline\nend\n' > "$N/NOTES"
echo "require('node:test')('ok', () => {});" > "$N/test/ok.test.js"
cat > "$N/agent.sh" <<'AGENT'
case $FORKD_TASK in
"note "*) sed -i "s/^line$/${FORKD_TASK#note }/" NOTES ;;
*) printf '%s' "$FORKD_TASK" > task.txt ;;
esac
AGENT
commit "$N"
printf 'note one\nnote two\n' > "$WORK/tasks"
KEEP_FIRST="sed -i '/^<<<<<<< /d; /^=======\$/,/^>>>>>>> /d' NOTES"

echo "--resolve on a conflict"
"$F" tree "$N" --name res --tasks "$WORK/tasks" --agent "sh agent.sh" --test "node --test" --resolve "$KEEP_FIRST" > "$WORK/out" 2>&1 && rc=0 || rc=$?
check "a resolver that keeps one side passes the root" "$rc $(grep -c '^res .*resolved (conflict), test passed' "$WORK/out")" "0 1"
check "...with that side in the file" "$(tr '\n' ' ' < "$S/res/workspace/NOTES")" "notes one end "
"$F" tree "$N" --name lazy --tasks "$WORK/tasks" --agent "sh agent.sh" --test "node --test" --resolve "true" > "$WORK/out" 2>&1 && rc=0 || rc=$?
check "a resolver that leaves the markers doesn't, though the test passes" "$rc $(grep -c '^lazy .*stopped: conflict markers left in NOTES after --resolve' "$WORK/out")" "1 1"

echo "--resolve at every level, below a root that needs the whole tree"
printf 'first group\n  index a\n  index b\nsecond group\n  index c\n' > "$WORK/tasks"
"$F" tree "$M" --name both --tasks "$WORK/tasks" --agent "sh agent.sh" --test "node --test" \
    --resolve "sed -i '/^<<<<<<< /d; /^=======\$/d; /^>>>>>>> /d' INDEX" > "$WORK/out" 2>&1 && rc=0 || rc=$?
check "a resolved group whose children were failing goes on up" \
    "$(grep -c '^  both-1 .*resolved (conflict), test failed (a child was already failing; going on up)' "$WORK/out")" 1
check "...and the root resolves its own conflict and passes" "$rc $(grep -c '^both .*resolved (conflict), test passed' "$WORK/out")" "0 1"
check "...with every subtask's line in the shared file" "$(sort "$S/both/workspace/INDEX" | tr '\n' ' ')" "a b c modules "

echo "task text reaches the agent only as FORKD_TASK"
printf '%s' "\$(touch /workspace/pwned1) \`touch /workspace/pwned2\` 'single' \"double\" back\\slash\\n; touch /workspace/pwned3 \$(touch $WORK/pwned4)" > "$WORK/want"
{ cat "$WORK/want"; echo; } > "$WORK/tasks"
"$F" tree "$N" --name inject --tasks "$WORK/tasks" --agent "sh agent.sh" --test "node --test" > "$WORK/out" 2>&1
check "FORKD_TASK holds the line byte for byte" "$(cmp -s "$WORK/want" "$S/inject-1/workspace/task.txt" && echo same)" same
check "...and nothing in it ran, in the sandbox or on the Mac" \
    "$(ls "$S"/inject-1/workspace "$S"/inject/workspace "$S"/inject-1.grade/workspace "$S"/inject.grade/workspace | grep -c pwned) $(has "$WORK/pwned4")" "0 no"

# plugins: each leaf adds a plugin and passes alone; together they break the "one plugin at most" test
P=$WORK/plugins
mkdir -p "$P/src/plugins" "$P/test"
echo "module.exports = require('fs').readdirSync(__dirname).filter((f) => f !== 'index.js');" > "$P/src/plugins/index.js"
echo "require('node:test')('one plugin at most', () => require('node:assert').ok(require('../src/plugins').length <= 1));" > "$P/test/plugins.test.js"
echo 'case $FORKD_TASK in "add "*) echo "module.exports = 1;" > "src/plugins/${FORKD_TASK#add }.js" ;; esac' > "$P/agent.sh"
commit "$P"
printf 'plugins\n  add one\n  add two\nother\n  leave it\n' > "$WORK/tasks"

echo "a merge that breaks the test"
"$F" tree "$P" --name reg --tasks "$WORK/tasks" --agent "sh agent.sh" --test "node --test" > "$WORK/out" 2>&1 && rc=0 || rc=$?
check "the group whose children passed stops when its test fails" \
    "$rc $(grep -c '^  reg-1 .*stopped: its children passed, the test failed after merging them' "$WORK/out")" "1 1"
check "...and its parent is never tested" "$(has "$S/reg/race/test.log")" no
"$F" tree "$P" --name cheat --tasks "$WORK/tasks" --agent "sh agent.sh" --test "node --test" --resolve "rm test/plugins.test.js" --protect test > "$WORK/out" 2>&1 && rc=0 || rc=$?
check "a resolver that deletes the failing test doesn't pass the group with --protect" \
    "$rc $(grep -c '^  cheat-1 .*stopped: test failed after --resolve (test)' "$WORK/out")" "1 1"
"$F" tree "$P" --name open --tasks "$WORK/tasks" --agent "sh agent.sh" --test "node --test" --resolve "rm test/plugins.test.js" > "$WORK/out" 2>&1 && rc=0 || rc=$?
check "...and does without it" "$rc $(grep -c '^  open-1 .*resolved (test), test passed' "$WORK/out")" "0 1"

echo "a test of its own on a task line"
printf 'first group | test: node --test test/a.test.js test/b.test.js\n  fix a | test: node --test test/a.test.js\n  fix b\nsecond group\n  fix c\n' > "$WORK/tasks"
"$F" tree "$M" --name own --tasks "$WORK/tasks" --agent "sh agent.sh" --test "node --test" > "$WORK/out" 2>&1 && rc=0 || rc=$?
check "a leaf with its own test is judged by it (it fails the whole suite)" "$(grep -c '^    own-1-1 .*test passed' "$WORK/out") $(grep -c '^    own-1-2 .*test failed' "$WORK/out")" "1 1"
check "a group whose own test passes passes, though the whole suite fails there" "$(grep -c '^  own-1 .*merged, test passed' "$WORK/out")" 1
check "a group without one uses --test" "$(grep -c '^  own-2 .*test failed (a child was already failing; going on up)' "$WORK/out")" 1
check "...and the root passes" "$rc $(grep -c '^own .*merged, test passed' "$WORK/out")" "0 1"
printf 'first group | test: node --test test/a.test.js\n  a as wrong\n  fix b\nsecond group\n  fix c\n' > "$WORK/tasks"
"$F" tree "$M" --name ownfail --tasks "$WORK/tasks" --agent "sh agent.sh" --test "node --test" > "$WORK/out" 2>&1 && rc=0 || rc=$?
check "a group whose own test fails stops, though a child was already failing" "$rc $(grep -c '^  ownfail-1 .*stopped: its own test failed after merging' "$WORK/out")" "1 1"
check "...and its parent is never tested" "$(has "$S/ownfail/race/test.log")" no
want="cat /proc/\$\$/cmdline; echo; ls /workspace # 'single' \"double\" \`touch /workspace/pwned1\` \$(touch /workspace/pwned2) \$(touch $WORK/pwned3) back\\slash\\n"
printf 'probe | test: %s\n' "$want" > "$WORK/tasks"
"$F" tree "$N" --name owninject --tasks "$WORK/tasks" --agent "sh agent.sh" --test "node --test" > "$WORK/out" 2>&1
check "the agent's FORKD_TASK is the task without the test" "$(cat "$S/owninject-1/workspace/task.txt")" probe
check "the test reaches the guest's sh -c byte for byte" "$(tr '\0' '\n' < "$S/owninject-1/race/test.log" | sed -n 3p)" "$want"
check "...and nothing in it ran, in the sandbox or on the Mac" \
    "$(ls "$S"/owninject-1/workspace "$S"/owninject/workspace "$S"/owninject-1.grade/workspace "$S"/owninject.grade/workspace | grep -c pwned) $(grep -c '^pwned' "$S/owninject-1/race/test.log") $(has "$WORK/pwned3")" "0 0 no"

echo "tasks from standard input, and malformed tasks"
printf 'fix a\nfix b\nfix c\n' | "$F" tree "$M" --name piped --tasks - --agent "sh agent.sh" --test "node --test" > "$WORK/out" 2>&1 && rc=0 || rc=$?
check "--tasks - reads them from standard input" "$rc $(ls "$S" | grep -c '^piped-[123]$')" "0 3"
before=$(ls "$S" | wc -l)
bad() { printf "$2" > "$WORK/tasks"; "$F" tree "$M" --name bad --tasks "$WORK/tasks" --agent true --test true > "$WORK/out" 2>&1; check "$1 is a usage error, before any sandbox exists" "$? $(ls "$S" | wc -l)" "2 $before"; }
bad "indentation that skips a level" 'group\n    too deep\n'
bad "odd indentation" 'group\n   three spaces\n'
bad "a tab" 'group\n\ttabbed\n'
bad "more than 8 levels" '1\n  2\n    3\n      4\n        5\n          6\n            7\n              8\n                9\n'
bad "more than 64 tasks" "$(seq 1 65 | sed 's/^/task /')\n"
bad "no tasks" '# only a comment\n\n'
bad "an empty test" 'fix a | test:  \n'

echo
echo "$passed passed, $failed failed"
[ "$failed" = 0 ]
