#!/bin/sh
# Step 5 of HARBOR.md: Docker (init: true) vs forkd, oracle agent, 10 tasks, 1/4/8/16 concurrent, 3 interleaved reps,
# order flipped each rep; shipped Docker once at 1 and 4 for reference. Starts and stops its own forkd daemon and a
# memory sampler. Needs Harbor in $BENCH/venv and terminal-bench-2 in $BENCH/src/tb2.
set -u
BENCH=${BENCH:-$HOME/forkd-bench}
HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
export FORKD_HOME=$BENCH/home
TASKS="regex-log sparql-university cancel-async-tasks code-from-image sqlite-db-truncate schemelike-metacircular-eval
merge-diff-arc-agi-task openssl-selfsigned-cert llm-inference-batching-scheduler raman-fitting"
I=""; for t in $TASKS; do I="$I -i $t"; done
STAMP=$(date +%Y%m%d-%H%M)
OUT=$BENCH/jobs/compare-$STAMP
mkdir -p "$OUT"

"$REPO/forkd" daemon --pool 1 > "$OUT/daemon.log" 2>&1 &
DAEMON=$!
python3 -I "$HERE/memsample.py" "$FORKD_HOME" 5 > "$OUT/memory.tsv" &
SAMPLER=$!
trap 'kill $DAEMON $SAMPLER 2>/dev/null' EXIT
sleep 2

job() { # name env concurrency attempts
  name=$1 env=$2 n=$3 k=$4
  case $env in
    forkd) set -- --env forkd_env:ForkdEnvironment ;;
    docker) set -- --env docker --force-build --extra-docker-compose "$HERE/docker-init.yaml" ;;
    docker-shipped) set -- --env docker --force-build ;;
  esac
  echo "$(date +%s) start $name" >> "$OUT/jobs.log"
  (cd "$BENCH" && PYTHONPATH="$HERE" venv/bin/harbor run -p src/tb2 -a oracle -o "$OUT" --job-name "$name" \
     -n "$n" -k "$k" $I "$@" < /dev/null > "$OUT/$name.out" 2>&1)
  echo "$(date +%s) end $name" >> "$OUT/jobs.log"
  python3 -I "$HERE/summarize.py" "$OUT/$name" | head -1
}

job warmup-forkd forkd 4 1
job warmup-docker docker 4 1
for rep in $(seq 1 ${REPS:-3}); do
  for n in ${NS:-1 4 8 16}; do
    k=3; [ "$n" = 1 ] && k=1
    if [ $((rep % 2)) = 1 ]; then first=forkd second=docker; else first=docker second=forkd; fi
    job "$first-n$n-r$rep" "$first" "$n" "$k"
    job "$second-n$n-r$rep" "$second" "$n" "$k"
  done
done
[ -n "${NS:-}" ] || job docker-shipped-n1 docker-shipped 1 1
[ -n "${NS:-}" ] || job docker-shipped-n4 docker-shipped 4 3
echo "results in $OUT; python3 $HERE/compare.py $OUT"
