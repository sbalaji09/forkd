#!/bin/sh
# Step 2 of HARBOR.md: Harbor's Docker environment, oracle agent, 10 Terminal-Bench 2.0 tasks.
# Needs Harbor installed in $BENCH/venv and terminal-bench-2 checked out in $BENCH/src/tb2.
set -eu
BENCH=${BENCH:-$HOME/forkd-bench}
HERE=$(cd "$(dirname "$0")" && pwd)
TASKS="regex-log sparql-university cancel-async-tasks code-from-image sqlite-db-truncate
schemelike-metacircular-eval merge-diff-arc-agi-task dna-insert openssl-selfsigned-cert sqlite-with-gcov"
STAMP=$(date +%Y%m%d-%H%M)
run() { # name concurrency [extra args]
  name=$1 n=$2; shift 2
  set -- $(for t in $TASKS; do echo "-i $t"; done) "$@"
  "$BENCH/venv/bin/harbor" run -p "$BENCH/src/tb2" -a oracle --env docker --force-build \
    -n "$n" -o "$BENCH/jobs" --job-name "$STAMP-$name" "$@" < /dev/null > "$BENCH/jobs/$STAMP-$name.out" 2>&1
  python3 -I "$HERE/summarize.py" "$BENCH/jobs/$STAMP-$name"
}
run warmup 4
for i in 1 2 3; do run docker-n1-$i 1; done
for i in 1 2 3; do run docker-n4-$i 4; done
run docker-init-n1 1 --extra-docker-compose "$HERE/docker-init.yaml"
run docker-init-n4 4 --extra-docker-compose "$HERE/docker-init.yaml"
# 30 trials each, to load Docker Desktop past 10 concurrent trials
for n in 4 8 16; do run docker-init-k3-n$n $n -k 3 --extra-docker-compose "$HERE/docker-init.yaml"; done
