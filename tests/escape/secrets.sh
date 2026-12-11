#!/bin/sh
# secret substitution (M9): a key given with --secret must never exist inside a sandbox, and the proxy must swap it in
# only for the secret's host, only in the x-api-key and authorization headers.
# usage: tests/escape/secrets.sh   (needs guest/ and /usr/bin/openssl; builds its own forkd with -DFORKD_TESTING so the
# proxy can send a secret host's traffic to a local test server; the shipped binaries have no such switch)

set -u
cd "$(dirname "$0")/../.."
SRC=$PWD
WORK=$(mktemp -d /tmp/fkm.XXXXXX)
mkdir -p "$WORK/bin" "$WORK/repo"
clang -O2 -Wall forkd.c run.c -o "$WORK/bin/forkd" || exit 1
clang -fobjc-arc -Wall -DFORKD_TESTING -framework Foundation -framework Virtualization -framework Network -framework Security \
    forkd.m run.c -o "$WORK/bin/forkd-core" || exit 1
codesign -s - --entitlements forkd.entitlements -f "$WORK/bin/forkd-core" 2>/dev/null
ln -s "$SRC/guest" "$WORK/bin/guest"
F=$WORK/bin/forkd
export FORKD_HOME=$WORK/home
echo "app" > "$WORK/repo/app.txt"
passed=0
failed=0
daemon=

cleanup() {
    [ -n "$daemon" ] && kill "$daemon" 2>/dev/null
    rm -rf "$WORK"
}
trap cleanup EXIT

ok() {
    echo "ok    $1"
    passed=$((passed + 1))
}
bad() {
    echo "FAIL  $1"
    failed=$((failed + 1))
}
# check NAME COMMAND...: passes when the command succeeds
check() {
    name=$1
    shift
    if "$@" >/dev/null 2>&1; then ok "$name"; else bad "$name"; fi
}
# refuse NAME COMMAND...: passes when the command fails
refuse() {
    name=$1
    shift
    if "$@" >/dev/null 2>&1; then bad "$name"; else ok "$name"; fi
}

KEY=sk-test-$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')
HOST=secret.test
export ANTHROPIC_API_KEY=$KEY

echo "registration (no daemon)"
refuse "create --secret is refused without a daemon" "$F" create "$WORK/repo" --name nodaemon --secret ANTHROPIC_API_KEY
check "...and leaves no sandbox behind" test ! -e "$FORKD_HOME/sandboxes/nodaemon"

"$F" daemon --pool 1 > "$WORK/daemon.log" 2>&1 &
daemon=$!
for _ in $(seq 1 100); do grep -q "warm VM ready" "$WORK/daemon.log" && break; sleep 0.1; done

echo "registration"
check "create --secret NAME" "$F" create "$WORK/repo" --name s1 --secret ANTHROPIC_API_KEY --allow-host api.anthropic.com
refuse "a secret without a default host needs =host" "$F" create "$WORK/repo" --name bad1 --secret MY_TOKEN
SHORT=short
refuse "a short value is refused" env MY_TOKEN=$SHORT "$F" create "$WORK/repo" --name bad2 --secret MY_TOKEN=$HOST
refuse "an unset variable is refused" env -u NOPE_KEY "$F" create "$WORK/repo" --name bad3 --secret NOPE_KEY=$HOST
refuse "a wildcard secret host is refused" "$F" create "$WORK/repo" --name bad4 --secret 'ANTHROPIC_API_KEY=*.example.com'
check "meta records the name and host" grep -qx 'secrets=ANTHROPIC_API_KEY@api.anthropic.com' "$FORKD_HOME/sandboxes/s1/meta"
refuse "meta does not hold the value" grep -rq -- "$KEY" "$FORKD_HOME/sandboxes/s1" "$FORKD_HOME/snapshots"
check "the CA key is mode 0600" test "$(stat -f %Lp "$FORKD_HOME/ca/ca.key")" = 600

echo "the value never reaches the guest"
"$F" run s1 --env "FOO=$KEY" --env "BAR=Bearer $KEY" -- sh -c 'env; for p in /proc/[0-9]*; do tr "\0" "\n" < $p/environ 2>/dev/null; done; echo "$KEY_ARG"' > "$WORK/guest-env.txt" 2>&1
PLACEHOLDER=$(grep '^ANTHROPIC_API_KEY=' "$WORK/guest-env.txt" | head -1 | cut -d= -f2)
check "the sandbox env gets NAME=<placeholder>" sh -c "echo '$PLACEHOLDER' | grep -q '^forkd-ph-'"
check "the placeholder is as long as the value" test "${#PLACEHOLDER}" = "${#KEY}"
refuse "the real value is nowhere in the guest's env or /proc/*/environ" grep -q -- "$KEY" "$WORK/guest-env.txt"
check "--env NAME=<real value> arrives as the placeholder" grep -qx "FOO=$PLACEHOLDER" "$WORK/guest-env.txt"
check "the value inside a longer --env is swapped too" grep -qx "BAR=Bearer $PLACEHOLDER" "$WORK/guest-env.txt"
"$F" run s1 -- sh -c "echo \"$KEY\" > /workspace/arg.txt; cat /workspace/arg.txt" > "$WORK/guest-arg.txt" 2>&1
refuse "the value on the command line is swapped before it reaches the guest" grep -q -- "$KEY" "$WORK/guest-arg.txt" "$FORKD_HOME/sandboxes/s1/workspace/arg.txt"
refuse "the value is in no file of the sandbox" grep -rq -- "$KEY" "$FORKD_HOME/sandboxes/s1"

echo "forks"
"$F" fork s1 > "$WORK/fork.name" 2>/dev/null
CHILD=$(cat "$WORK/fork.name")
check "a fork records the secret's name and host" grep -qx 'secrets=ANTHROPIC_API_KEY@api.anthropic.com' "$FORKD_HOME/sandboxes/$CHILD/meta"
CHILD_PH=$("$F" run "$CHILD" -- sh -c 'echo $ANTHROPIC_API_KEY' 2>/dev/null)
check "a fork gets a placeholder of its own" sh -c "[ -n '$CHILD_PH' ] && [ '$CHILD_PH' != '$PLACEHOLDER' ]"

echo "cold runs and restarts"
kill "$daemon"
wait "$daemon" 2>/dev/null
daemon=
refuse "a cold run of a sandbox with secrets is refused" "$F" run s1 -- true
"$F" daemon --pool 1 > "$WORK/daemon.log" 2>&1 &
daemon=$!
for _ in $(seq 1 100); do grep -q "warm VM ready" "$WORK/daemon.log" && break; sleep 0.1; done
refuse "a restarted daemon has forgotten the secrets, so the run is refused" "$F" run s1 -- true

echo
echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]
