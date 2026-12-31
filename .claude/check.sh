#!/usr/bin/env bash
# Runs every time Claude stops with uncommitted changes, so keep it FAST (aim < 60s).
# Full and slow suites (make escape-test, make bench) are run by hand.
set -euo pipefail
cd "$(dirname "$0")/.."

# host: the C client and forkd-core (forkd.m) compile with no warnings
clang -Wall -Werror -fsyntax-only forkd.c run.c
clang -fobjc-arc -Wall -Werror -fsyntax-only forkd.m

# guest: init.c compiles for Linux with no warnings (needs the headers that make guest copies out of Docker)
if [ -d guest/sysroot/include ]; then
    clang --target=aarch64-linux-musl -nostdinc -isystem guest/sysroot/include -Wall -Werror -fsyntax-only init/init.c
else
    echo "check.sh: guest/sysroot missing, run 'make guest' to also check init/init.c" >&2
fi

# protocol framing test
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
clang -Wall -Werror proto_test.c -o "$tmp/proto_test"
"$tmp/proto_test" >/dev/null

# scripts parse
sh -n build-guest.sh
sh -n tests/escape/run.sh
sh -n tests/disk/run.sh
sh -n tests/grade/run.sh
sh -n tests/py/run.sh
sh -n tests/trace/run.sh
python3 -m py_compile bench/run.py tests/mcp/compare.py python/forkd.py python/trace_to_task.py tests/trace/sessions.py
