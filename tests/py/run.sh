#!/bin/sh
# python/forkd.py, and examples/agent_loop.py without a model, against a real daemon, on the race test's broken add function.
# usage: tests/py/run.sh   (needs ./forkd built and guest/)
set -u
cd "$(dirname "$0")/../.."
WORK=$(mktemp -d /tmp/forkd-py.XXXXXX)
export FORKD_HOME=$WORK/home
mkdir -p "$FORKD_HOME"
./forkd daemon --pool 4 > "$WORK/daemon.log" 2>&1 &
DAEMON=$!
trap 'kill $DAEMON 2>/dev/null; chmod -R u+rwx "$WORK" 2>/dev/null; rm -rf "$WORK"' EXIT
for _ in $(seq 1 100); do grep -q "warm VM" "$WORK/daemon.log" && break; sleep 0.1; done
B=$WORK/base
mkdir -p "$B/test"
echo 'module.exports.add = (a, b) => a - b;' > "$B/src.js"
echo "require('node:test')('add', () => require('node:assert').strictEqual(require('../src').add(2, 3), 5));" > "$B/test/add.test.js"
(cd "$B" && git init -q && git add -A && git -c user.name=t -c user.email=t@localhost commit -qm base)
export PYTHONDONTWRITEBYTECODE=1 PYTHONPATH=python
python3 tests/py/env.py "$B" && python3 tests/py/agent_loop.py "$B"
