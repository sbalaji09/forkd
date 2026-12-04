#!/bin/sh
set -u
R=/Users/siddharthbalaji/Documents/forkd-research; B=$HOME/forkd-bench; H=/Users/siddharthbalaji/Documents/forkd/bench/harbor
I=""; for t in regex-log sparql-university cancel-async-tasks code-from-image sqlite-db-truncate schemelike-metacircular-eval merge-diff-arc-agi-task dna-insert openssl-selfsigned-cert sqlite-with-gcov; do I="$I -i $t"; done
export FORKD_HOME=$B/home FORKD_DISK_SYNC=fsync FORKD_CMDLINE=forkd.nodelay
$R/forkd daemon --pool 1 > /tmp/fr-confirm-daemon.log 2>&1 & D=$!
sleep 2
run() { name=$(date +%Y%m%d-%H%M)-$1; shift; (cd $B && eval venv/bin/harbor run -p src/tb2 -a oracle -o jobs --job-name $name $I "$@" < /dev/null > jobs/$name.out 2>&1); python3 -I $H/summarize.py $B/jobs/$name; }
for n in 1 4; do
  PYTHONPATH=$R/bench/harbor run research-forkd-n$n --env forkd_env:ForkdEnvironment -n $n
  run research-docker-init-n$n --env docker --force-build --extra-docker-compose $H/docker-init.yaml -n $n
done
kill $D
