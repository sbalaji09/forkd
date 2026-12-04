#!/bin/sh
# Step 4 of HARBOR.md: Harbor with forkd as the sandbox, oracle agent, the same 10 tasks as run_docker_baseline.sh.
# Needs `forkd daemon --pool 1` running with the same FORKD_HOME; starts nothing itself.
set -eu
BENCH=${BENCH:-$HOME/forkd-bench}
HERE=$(cd "$(dirname "$0")" && pwd)
export FORKD_HOME=${FORKD_HOME:-$BENCH/home}
export PYTHONPATH=$HERE${PYTHONPATH:+:$PYTHONPATH}
[ -S "$FORKD_HOME/daemon.sock" ] || { echo "no forkd daemon at $FORKD_HOME/daemon.sock; start: FORKD_HOME=$FORKD_HOME forkd daemon --pool 1" >&2; exit 1; }
TASKS="regex-log sparql-university cancel-async-tasks code-from-image sqlite-db-truncate
schemelike-metacircular-eval merge-diff-arc-agi-task dna-insert openssl-selfsigned-cert sqlite-with-gcov"
STAMP=$(date +%Y%m%d-%H%M)
run() { # name concurrency
  name=$1 n=$2
  set -- $(for t in $TASKS; do echo "-i $t"; done)
  "$BENCH/venv/bin/harbor" run -p "$BENCH/src/tb2" -a oracle --env forkd_env:ForkdEnvironment \
    -n "$n" -o "$BENCH/jobs" --job-name "$STAMP-$name" "$@" < /dev/null > "$BENCH/jobs/$STAMP-$name.out" 2>&1
  python3 -I "$HERE/summarize.py" "$BENCH/jobs/$STAMP-$name"
}
run forkd-warmup 4
run forkd-n1 1
run forkd-n4 4
