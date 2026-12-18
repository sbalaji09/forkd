#!/bin/sh
# Where a tree should beat one agent: a fixed turn cap per agent, on bench/tree-tasks/lib5 (five independent modules,
# 160 tests taken from the packages they must match). Claude Code with Haiku 5.5, --setup installing it once per run.
# usage: bench/tree-cap-trial.sh dry OUT CAP N [module]   N single agents at once (forkd race -n N) at CAP turns, on
#                                                         the whole task, or on one module (to see a leaf can finish)
#        bench/tree-cap-trial.sh run OUT CAP RUNS         RUNS trees (5 leaves, CAP turns and $LEAF_USD each, each
#                                                         leaf judged by its module's test), then RUNS single agents
#                                                         at CAP turns and the tree's total budget, 5 x $LEAF_USD
# Needs ./forkd built, guest/, and the key in ~/.forkd-trial-key; ends with a scan of OUT for the key.
set -u
cd "$(dirname "$0")/.."
F=$PWD/forkd KEYFILE=$HOME/.forkd-trial-key LEAF_USD=0.08
MODE=${1:-} OUT=${2:-} CAP=${3:-} N=${4:-} MODULE=${5:-}
case $MODE in dry|run) ;; *) MODE= ;; esac
[ -n "$MODE" ] && [ -n "$OUT" ] && [ -n "$CAP" ] && [ -n "$N" ] && [ -s "$KEYFILE" ] && [ ! -e "$OUT" ] ||
    { echo "usage: $0 dry OUT CAP N [module] | run OUT CAP RUNS (OUT must not exist, key in $KEYFILE)" >&2; exit 2; }
export FORKD_HOME=$OUT/home
mkdir -p "$FORKD_HOME"
cp -R bench/tree-tasks/lib5 "$OUT/base"
(cd "$OUT/base" && git init -q && git add -A && git -c user.name=t -c user.email=t@localhost commit -qm base)
"$F" daemon --pool 4 > "$OUT/daemon.log" 2>&1 &
DAEMON=$!
trap 'kill $DAEMON 2>/dev/null; wait $DAEMON 2>/dev/null' EXIT
for _ in $(seq 1 100); do grep -q "warm VM ready" "$OUT/daemon.log" && break; sleep 0.1; done
grep -q "warm VM ready" "$OUT/daemon.log" || { cat "$OUT/daemon.log" >&2; exit 1; }

CLAUDE="IS_SANDBOX=1 ./node_modules/.bin/claude --model claude-haiku-5-5 --output-format json --dangerously-skip-permissions --max-turns $CAP"
SETUP="npm install --no-save @anthropic-ai/claude-code@2.1.346"
HOSTS="--secret ANTHROPIC_API_KEY --allow-host api.anthropic.com --allow-host registry.npmjs.org"
WHOLE='Implement the five modules in src/ as README.md describes, so that node --test passes. Do not change test/.'
task() { echo "Implement src/$1.js as README.md describes, so that test/$1.test.js passes. Only change src/$1.js. Do not change test/."; }
key() { cat "$KEYFILE"; }

if [ "$MODE" = dry ]; then
    if [ -n "$MODULE" ]; then prompt=$(task "$MODULE") test="node --test test/$MODULE.test.js"; else prompt=$WHOLE test="node --test"; fi
    start=$(date +%s)
    ANTHROPIC_API_KEY=$(key) "$F" race "$OUT/base" -n "$N" --name dry --setup "$SETUP" \
        --agent "$CLAUDE --max-budget-usd $(echo "$LEAF_USD * 5" | bc) -p '$prompt'" \
        --test "$test" --protect test $HOSTS --agent-timeout 1800 > "$OUT/dry.out" 2>&1
    echo "dry: exit $?, $(( $(date +%s) - start )) s"
else
    for m in semver qs mustache ini dotenv; do echo "$m: $(task $m) | test: node --test test/$m.test.js"; done > "$OUT/tasks"
    for i in $(seq 1 "$N"); do
        start=$(date +%s)
        ANTHROPIC_API_KEY=$(key) "$F" tree "$OUT/base" --tasks "$OUT/tasks" --name "tree$i" --setup "$SETUP" \
            --agent "$CLAUDE --max-budget-usd $LEAF_USD -p \"\$FORKD_TASK\"" \
            --test "node --test" --protect test $HOSTS --agent-timeout 1800 > "$OUT/tree$i.out" 2>&1
        echo "tree$i: exit $?, $(( $(date +%s) - start )) s, conflicts: $(grep -c 'conflict merging' "$OUT/tree$i.out")"
    done
    for i in $(seq 1 "$N"); do
        start=$(date +%s)
        ANTHROPIC_API_KEY=$(key) "$F" race "$OUT/base" -n 1 --name "single$i" --setup "$SETUP" \
            --agent "$CLAUDE --max-budget-usd $(echo "$LEAF_USD * 5" | bc) -p '$WHOLE'" \
            --test "node --test" --protect test $HOSTS --agent-timeout 1800 > "$OUT/single$i.out" 2>&1
        echo "single$i: exit $?, $(( $(date +%s) - start )) s"
    done
fi

echo
printf '%-12s %-6s %-9s %-22s %s\n' sandbox turns cost stopped "tests passing"
for log in "$FORKD_HOME"/sandboxes/*/race/agent.log "$FORKD_HOME"/sandboxes/*/race/test.log; do
    [ -e "$log" ] || continue
    python3 - "$log" <<'EOF'
import json, os, re, sys
log = sys.argv[1]
race = os.path.dirname(log)
name = os.path.basename(os.path.dirname(race))
def passing(path):
    text = open(path, errors="replace").read() if os.path.exists(path) else ""
    p, t = re.findall(r"^\S* ?pass (\d+)", text, re.M), re.findall(r"^\S* ?tests (\d+)", text, re.M)
    return f"{p[-1]}/{t[-1]}" if p and t else "?"
if log.endswith("agent.log"):
    agent = {}
    for line in open(log, errors="replace"):
        try:
            j = json.loads(line)
        except ValueError:
            continue
        if isinstance(j, dict) and j.get("type") == "result":
            agent = j
    print(f"{name:<12} {agent.get('num_turns', '?'):<6} ${agent.get('total_cost_usd', 0):<8.4f} {agent.get('subtype', '?'):<22} {passing(os.path.join(race, 'test.log'))}")
elif not os.path.exists(os.path.join(race, "agent.log")):
    print(f"{name:<12} {'':<6} {'':<9} {'(group)':<22} {passing(log)}")
EOF
done
kill $DAEMON 2>/dev/null; wait $DAEMON 2>/dev/null
python3 tests/scan.py "$KEYFILE" "$OUT"
