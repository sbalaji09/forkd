#!/bin/sh
# Model-driven runs: an agent (default Terminus-2) on the step-5 tasks, Docker (init: true) vs forkd, -n 4, 3 reps
# with the order flipped each rep, after a one-trial smoke test on each side. forkd runs with the SetupSnapshots
# plugin, so trials after the first of each (task, agent) pair fork from the sandbox the agent set itself up in.
# AGENT, TASKS, K (samples per task), AGENT_TIMEOUT (agent timeout multiplier), REPS and FIRST_REP (to continue a run) override the defaults.
# APT_CACHE=1 starts the apt cache (aptcache.sh) and sends every config's apt through it: forkd via FORKD_HTTP_CACHE,
# Docker via docker-aptcache.yaml. Installs then stop depending on the Ubuntu mirror's speed.
# Stops before the next job once the summed cost_usd of everything it ran passes $CAP_USD. Needs ANTHROPIC_API_KEY
# in $BENCH/.env.
set -u
BENCH=${BENCH:-$HOME/forkd-bench}
HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
MODEL=${MODEL:-anthropic/claude-haiku-5-5}
AGENT=${AGENT:-terminus-2}
K=${K:-1}
SIDES=${SIDES:-"forkd docker"} # configs run per rep: forkd, docker, docker-commit
CAP_USD=${CAP_USD:-25}
export FORKD_HOME=$BENCH/home
TASKS=${TASKS:-"regex-log sparql-university cancel-async-tasks code-from-image sqlite-db-truncate schemelike-metacircular-eval
merge-diff-arc-agi-task openssl-selfsigned-cert llm-inference-batching-scheduler raman-fitting"}
I=""; for t in $TASKS; do I="$I -i $t"; done
OUT=$BENCH/jobs/$AGENT-$(date +%Y%m%d-%H%M)
mkdir -p "$OUT"

CACHE_COMPOSE=""
if [ -n "${APT_CACHE:-}" ]; then
  "$HERE/aptcache.sh" start || exit 1
  export FORKD_HTTP_CACHE=127.0.0.1:3142
  export FORKD_APT_PROXY_CONF=$HERE/apt-proxy.conf
  CACHE_COMPOSE="--extra-docker-compose $HERE/docker-aptcache.yaml"
fi
"$REPO/forkd" daemon --pool 1 > "$OUT/daemon.log" 2>&1 &
DAEMON=$!
python3 -I "$HERE/memsample.py" "$FORKD_HOME" 5 > "$OUT/memory.tsv" &
SAMPLER=$!
trap 'kill $DAEMON $SAMPLER 2>/dev/null' EXIT
sleep 2

spent() {
  python3 -I -c "
import json, pathlib, sys
total = 0.0
for p in pathlib.Path(sys.argv[1]).glob('*/*/result.json'):
    ctx = (json.loads(p.read_text()).get('agent_result') or {})
    total += ctx.get('cost_usd') or 0.0
print(f'{total:.2f}')" "$OUT"
}

job() { # name env concurrency tasks...
  name=$1 env=$2 n=$3; shift 3
  over=$(python3 -I -c "print(float('$(spent)') > float('$CAP_USD'))")
  if [ "$over" = True ]; then echo "stopping before $name: spent \$$(spent) > cap \$$CAP_USD"; exit 0; fi
  case $env in
    forkd) envargs="--env forkd_env:ForkdEnvironment --plugin forkd_env:SetupSnapshots" ;;
    docker) envargs="--env docker --force-build --extra-docker-compose $HERE/docker-init.yaml $CACHE_COMPOSE" ;;
    # --force-build so first trials build the Dockerfile like `docker` does (the tasks' published images aren't
    # local, and Docker Hub rate-limits); DockerSnapshotEnvironment.start() turns it off for trials it starts from a commit
    docker-commit) envargs="--env docker_snapshot_env:DockerSnapshotEnvironment --plugin docker_snapshot_env:DockerSetupSnapshots --force-build --extra-docker-compose $HERE/docker-init.yaml $CACHE_COMPOSE" ;;
  esac
  echo "$(date +%s) start $name" >> "$OUT/jobs.log"
  (cd "$BENCH" && PYTHONPATH="$HERE" venv/bin/harbor run -p src/tb2 -a "$AGENT" -m "$MODEL" --env-file "$BENCH/.env" \
     -o "$OUT" --job-name "$name" -n "$n" ${AGENT_TIMEOUT:+--agent-timeout-multiplier $AGENT_TIMEOUT} "$@" $envargs < /dev/null > "$OUT/$name.out" 2>&1)
  echo "$(date +%s) end $name" >> "$OUT/jobs.log"
  echo "$(python3 -I "$HERE/summarize.py" "$OUT/$name" | head -1)  spent so far \$$(spent)"
}

for side in $SIDES; do job "smoke-$side" "$side" 1 -i regex-log; done
set -- $SIDES
for rep in $(seq "${FIRST_REP:-1}" "${REPS:-3}"); do
  # rotate the order: rep r starts at side r, so with 3 sides each goes first once
  j=0
  while [ $j -lt $# ]; do
    eval "side=\${$(( (j + rep - 1) % $# + 1 ))}"
    job "$side-n4-r$rep" "$side" 4 -k "$K" $I
    j=$((j + 1))
  done
done
echo "results in $OUT; python3 $HERE/compare.py $OUT; total spent \$$(spent)"
