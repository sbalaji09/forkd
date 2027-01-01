#!/bin/sh
# A real forkd race with Claude Code (Haiku 5.5) on a task from bench/trace-tasks, in its own FORKD_HOME, then a scan
# for the key.
# usage: bench/trace-race.sh TASKDIR OUT N MAX_TURNS MAX_BUDGET_USD   (the last two are per agent)
# Needs ./forkd built, guest/, and the key in ~/.forkd-trial-key. The prompt is the task's race-prompt.txt, or its
# prompt.txt. Everything is kept in OUT.
set -u
cd "$(dirname "$0")/.."
TASK=$1 OUT=$2 N=$3 TURNS=$4 BUDGET=$5
KEYFILE=$HOME/.forkd-trial-key
[ -f "$TASK/task" ] && [ -s "$KEYFILE" ] && [ ! -e "$OUT" ] || { echo "usage: $0 TASKDIR OUT N MAX_TURNS MAX_BUDGET_USD (OUT must not exist, key in $KEYFILE)" >&2; exit 2; }
export FORKD_HOME=$OUT/home
mkdir -p "$FORKD_HOME"
git clone -q "$TASK/base.bundle" "$OUT/base" || exit 1
./forkd daemon --pool 4 > "$OUT/daemon.log" 2>&1 &
DAEMON=$!
trap 'kill $DAEMON 2>/dev/null; wait $DAEMON 2>/dev/null' EXIT
for _ in $(seq 1 100); do grep -q "warm VM ready" "$OUT/daemon.log" && break; sleep 0.1; done

field() { sed -n "s/^$1=//p" "$TASK/task"; }
PROMPT=$TASK/race-prompt.txt
[ -f "$PROMPT" ] || PROMPT=$TASK/prompt.txt
QUOTED=$(python3 -c 'import shlex, sys; print(shlex.quote(open(sys.argv[1]).read()))' "$PROMPT")
set --
while IFS= read -r path; do set -- "$@" --protect "$path"; done <<EOF
$(field protect)
EOF
while IFS= read -r host; do [ -z "$host" ] || set -- "$@" --setup-allow-host "$host"; done <<HOSTS
$(field setup_allow_host)
HOSTS
SETUP=$(field setup)
ANTHROPIC_API_KEY=$(cat "$KEYFILE") ./forkd race "$OUT/base" -n "$N" \
    --setup "${SETUP:+$SETUP && }npm install -g @anthropic-ai/claude-code@2.1.346" \
    --agent "IS_SANDBOX=1 claude -p $QUOTED --model claude-haiku-5-5 --max-turns $TURNS --max-budget-usd $BUDGET --output-format json --dangerously-skip-permissions" \
    --test "$(field test)" "$@" --expect-passes "$(field expect_passes)" \
    --secret ANTHROPIC_API_KEY --allow-host api.anthropic.com --setup-allow-host registry.npmjs.org \
    --agent-timeout 900 2>&1 | tee "$OUT/race.out"

echo
for d in "$FORKD_HOME"/sandboxes/race-*[0-9]; do
    python3 - "$d" <<'EOF'
import json, os, sys
d = sys.argv[1]
agent = {}
for line in open(os.path.join(d, "race/agent.log"), errors="replace"):
    try:
        j = json.loads(line)
    except ValueError:
        continue
    if isinstance(j, dict) and j.get("type") == "result":
        agent = j
result = " ".join(open(os.path.join(d, "race/result")).read().split("\n"))
print(f"{os.path.basename(d)}: {result}| {agent.get('num_turns', '?')} turns, ${agent.get('total_cost_usd', 0):.4f}, {agent.get('subtype', 'no result')}")
EOF
done
kill $DAEMON 2>/dev/null; wait $DAEMON 2>/dev/null
python3 tests/scan.py "$KEYFILE" "$OUT"
