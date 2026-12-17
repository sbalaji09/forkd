#!/bin/sh
# A real forkd tree with Claude Code on bench/tree-tasks/units, then the same whole task given to one agent with the
# tree's total budget (forkd race -n 1), in one FORKD_HOME; then a scan for the key.
# usage: bench/tree-trial.sh OUT   (needs ./forkd built, guest/, and the key in ~/.forkd-trial-key)
# Budget: 3 leaves x $0.35 / 20 turns + up to 2 resolvers x $0.20 / 10 turns = $1.45 for the tree; $1.45 / 80 turns
# for the single agent.
set -u
cd "$(dirname "$0")/.."
F=$PWD/forkd OUT=${1:-} KEYFILE=$HOME/.forkd-trial-key
[ -n "$OUT" ] && [ -s "$KEYFILE" ] && [ ! -e "$OUT" ] || { echo "usage: $0 OUT (OUT must not exist, key in $KEYFILE)" >&2; exit 2; }
export FORKD_HOME=$OUT/home
mkdir -p "$FORKD_HOME"
cp -R bench/tree-tasks/units "$OUT/base"
(cd "$OUT/base" && git init -q && git add -A && git -c user.name=t -c user.email=t@localhost commit -qm base)
"$F" daemon --pool 4 > "$OUT/daemon.log" 2>&1 &
DAEMON=$!
trap 'kill $DAEMON 2>/dev/null; wait $DAEMON 2>/dev/null' EXIT
for _ in $(seq 1 100); do grep -q "warm VM ready" "$OUT/daemon.log" && break; sleep 0.1; done
grep -q "warm VM ready" "$OUT/daemon.log" || { cat "$OUT/daemon.log" >&2; exit 1; }

cat > "$OUT/tasks" <<'TASKS'
parsing: durations and byte sizes
  Implement src/duration.js as README.md describes, and export its functions from src/index.js, so that test/duration.test.js and test/index.test.js's checks for its functions pass. Only work on that module and src/index.js. Do not change test/.
  Implement src/bytes.js as README.md describes, and export its functions from src/index.js, so that test/bytes.test.js and test/index.test.js's checks for its functions pass. Only work on that module and src/index.js. Do not change test/.
text
  Implement src/case.js as README.md describes, and export its function from src/index.js, so that test/case.test.js and test/index.test.js's checks for its function pass. Only work on that module and src/index.js. Do not change test/.
TASKS
CLAUDE="IS_SANDBOX=1 ./node_modules/.bin/claude --model claude-haiku-5-5 --output-format json --dangerously-skip-permissions"
SETUP="npm install --no-save @anthropic-ai/claude-code@2.1.346"
HOSTS="--secret ANTHROPIC_API_KEY --allow-host api.anthropic.com --allow-host registry.npmjs.org"
RESOLVE='if [ "$FORKD_RESOLVE" = conflict ]; then P="Parallel work on this repo was merged and left git conflict markers in some files. Resolve every conflict, keeping the changes from both sides. Do not implement anything else and do not change test/; tests for parts that are not merged yet may still fail."; else P="Parallel work on this repo was merged and node --test now fails. Fix the code so that it passes. Do not change test/."; fi; '"$CLAUDE"' --max-turns 10 --max-budget-usd 0.20 -p "$P"'

key() { cat "$KEYFILE"; }
start=$(date +%s)
ANTHROPIC_API_KEY=$(key) "$F" tree "$OUT/base" --tasks "$OUT/tasks" --setup "$SETUP" \
    --agent "$CLAUDE --max-turns 20 --max-budget-usd 0.35 -p \"\$FORKD_TASK\"" --resolve "$RESOLVE" \
    --test "node --test" --protect test $HOSTS --agent-timeout 900 > "$OUT/tree.out" 2>&1
echo "tree: exit $?, $(( $(date +%s) - start )) s"
start=$(date +%s)
ANTHROPIC_API_KEY=$(key) "$F" race "$OUT/base" -n 1 --name single --setup "$SETUP" \
    --agent "$CLAUDE --max-turns 80 --max-budget-usd 1.45 -p 'Implement the three modules in src/ as README.md describes, and export their functions from src/index.js, so that node --test passes. Do not change test/.'" \
    --test "node --test" --protect test $HOSTS --agent-timeout 2700 > "$OUT/single.out" 2>&1
echo "single agent: exit $?, $(( $(date +%s) - start )) s"

echo
printf '%-12s %-26s %-6s %-9s %s\n' sandbox log turns cost "tests failing after"
for log in "$FORKD_HOME"/sandboxes/*/race/agent.log "$FORKD_HOME"/sandboxes/*/race/resolve.log; do
    [ -e "$log" ] || continue
    python3 - "$log" <<'EOF'
import json, os, re, sys
log = sys.argv[1]
race = os.path.dirname(log)
agent = {}
for line in open(log, errors="replace"):
    try:
        j = json.loads(line)
    except ValueError:
        continue
    if isinstance(j, dict) and j.get("type") == "result":
        agent = j
test = os.path.join(race, "test-after-resolve.log" if log.endswith("resolve.log") else "test.log")
fail = re.findall(r"^\S* ?fail (\d+)", open(test, errors="replace").read(), re.M) if os.path.exists(test) else []
name = os.path.basename(os.path.dirname(race))
print(f"{name:<12} {os.path.basename(log):<26} {agent.get('num_turns', '?'):<6} ${agent.get('total_cost_usd', 0):<8.4f} {fail[-1] if fail else '?'}")
EOF
done
kill $DAEMON 2>/dev/null; wait $DAEMON 2>/dev/null
python3 tests/scan.py "$KEYFILE" "$OUT"
