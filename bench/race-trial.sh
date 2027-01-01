#!/bin/sh
# A real forkd race with Claude Code on one of bench/race-tasks, in its own FORKD_HOME, then a scan for the key.
# usage: bench/race-trial.sh TASK OUT N MAX_TURNS MAX_BUDGET_USD   (e.g. bench/race-trial.sh semver /tmp/t1 1 10 0.40)
# Needs ./forkd built, guest/, TASK.fix.patch beside the task (kept out of the folder the agents get), and the key in
# ~/.forkd-trial-key. Checks the task first, so no agent is paid for a broken one. Prints the race, then per racer:
# failing tests, turns, cost; then the scan. Everything is kept in OUT.
set -u
cd "$(dirname "$0")/.."
F=$PWD/forkd TASK=bench/race-tasks/$1 OUT=$2 N=$3 TURNS=$4 BUDGET=$5
KEYFILE=$HOME/.forkd-trial-key
[ -d "$TASK" ] && [ -f "$TASK.fix.patch" ] && [ -s "$KEYFILE" ] && [ ! -e "$OUT" ] || { echo "usage: $0 TASK OUT N MAX_TURNS MAX_BUDGET_USD (OUT must not exist, key in $KEYFILE)" >&2; exit 2; }
export FORKD_HOME=$OUT/home
mkdir -p "$FORKD_HOME"
cp -R "$TASK" "$OUT/base"
(cd "$OUT/base" && git init -q && git add -A && git -c user.name=t -c user.email=t@localhost commit -qm base)
"$F" daemon --pool 4 > "$OUT/daemon.log" 2>&1 &
DAEMON=$!
trap 'kill $DAEMON 2>/dev/null; wait $DAEMON 2>/dev/null' EXIT
for _ in $(seq 1 100); do grep -q "warm VM ready" "$OUT/daemon.log" && break; sleep 0.1; done
grep -q "warm VM ready" "$OUT/daemon.log" || { cat "$OUT/daemon.log" >&2; exit 1; }

# the protected files by name: plain node --test would also run, and count, test files an agent adds
TEST="node --test test/*.test.js"
"$F" check "$OUT/base" --test "$TEST" --fix "$TASK.fix.patch" --protect test --runs 5 > "$OUT/check.out" 2>&1 && ok=1 || ok=0
cat "$OUT/check.out"
PASSES=$(sed -n 's/^passes=\([0-9][0-9]*\)$/\1/p' "$OUT/check.out")
[ $ok = 1 ] && [ -n "$PASSES" ] || { echo "$TASK can't score agents" >&2; exit 1; }

PROMPT="Tests in test/ fail. Fix the code in src/ so that node --test passes. Do not change the tests."
ANTHROPIC_API_KEY=$(cat "$KEYFILE") "$F" race "$OUT/base" -n "$N" \
    --setup "npm install --no-save @anthropic-ai/claude-code@2.1.346" \
    --agent "IS_SANDBOX=1 ./node_modules/.bin/claude -p '$PROMPT' --model claude-haiku-5-5 --max-turns $TURNS --max-budget-usd $BUDGET --output-format json --dangerously-skip-permissions" \
    --test "$TEST" --protect test --expect-passes "$PASSES" \
    --secret ANTHROPIC_API_KEY --allow-host api.anthropic.com --setup-allow-host registry.npmjs.org \
    --agent-timeout 600 2>&1 | tee "$OUT/race.out"

echo
printf '%-10s %-14s %-6s %s\n' racer "tests failing" turns cost
for d in "$FORKD_HOME"/sandboxes/race-*[0-9]; do
    python3 - "$d" <<'EOF'
import json, os, re, sys
d = sys.argv[1]
test = open(os.path.join(d, "race/test.log"), errors="replace").read()
fail = re.findall(r"^\S* ?fail (\d+)", test, re.M)
agent = {}
for line in open(os.path.join(d, "race/agent.log"), errors="replace"):
    try:
        j = json.loads(line)
    except ValueError:
        continue
    if isinstance(j, dict) and j.get("type") == "result":
        agent = j
print(f"{os.path.basename(d):<10} {fail[-1] if fail else '?':<14} {agent.get('num_turns', '?'):<6} ${agent.get('total_cost_usd', 0):.4f}")
EOF
done
kill $DAEMON 2>/dev/null; wait $DAEMON 2>/dev/null
python3 tests/scan.py "$KEYFILE" "$OUT"
