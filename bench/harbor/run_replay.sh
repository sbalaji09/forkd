#!/bin/sh
# Replays recorded Terminus-2 trajectories (replay_agent.py: no model, same commands and waits) on Docker (init: true)
# and forkd, $REPS reps per concurrency in $NS, order flipped each rep. REPLAY_DIR holds <task>.json files; TASKS
# defaults to every task in it. No API key is used.
set -u
BENCH=${BENCH:-$HOME/forkd-bench}
HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
REPLAY_DIR=${REPLAY_DIR:?set REPLAY_DIR}
export FORKD_HOME=$BENCH/home
TASKS=${TASKS:-$(cd "$REPLAY_DIR" && ls *.json | sed 's/\.json$//')}
I=""; for t in $TASKS; do I="$I -i $t"; done
OUT=$BENCH/jobs/replay-$(date +%Y%m%d-%H%M)
mkdir -p "$OUT"

"$REPO/forkd" daemon --pool 1 > "$OUT/daemon.log" 2>&1 &
DAEMON=$!
python3 -I "$HERE/memsample.py" "$FORKD_HOME" 5 > "$OUT/memory.tsv" &
SAMPLER=$!
trap 'kill $DAEMON $SAMPLER 2>/dev/null' EXIT
sleep 2

job() { # name env concurrency
  name=$1 env=$2 n=$3
  case $env in
    forkd) set -- --env forkd_env:ForkdEnvironment ;;
    docker) set -- --env docker --force-build --extra-docker-compose "$HERE/docker-init.yaml" ;;
  esac
  echo "$(date +%s) start $name" >> "$OUT/jobs.log"
  (cd "$BENCH" && PYTHONPATH="$HERE" venv/bin/harbor run -p src/tb2 -a replay_agent:ReplayAgent \
     -m anthropic/claude-haiku-5-5 --ak "replay_dir=$REPLAY_DIR" -o "$OUT" --job-name "$name" -n "$n" $I "$@" \
     < /dev/null > "$OUT/$name.out" 2>&1)
  echo "$(date +%s) end $name" >> "$OUT/jobs.log"
  python3 -I "$HERE/summarize.py" "$OUT/$name" | head -1
}

for rep in $(seq 1 "${REPS:-3}"); do
  for n in ${NS:-4}; do
    if [ $((rep % 2)) = 1 ]; then first=forkd second=docker; else first=docker second=forkd; fi
    job "$first-n$n-r$rep" "$first" "$n"
    job "$second-n$n-r$rep" "$second" "$n"
  done
done
echo "results in $OUT; python3 $HERE/compare.py $OUT"
