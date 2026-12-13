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

# a test CA and an HTTPS server with a certificate for secret.test; the test build of the daemon trusts only this CA, and
# only for the secret hosts, and sends their traffic to this server
T=$WORK/tls
mkdir -p "$T"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout "$T/ca.key" -out "$T/ca.pem" -days 2 -subj /CN=forkd-test-ca >/dev/null 2>&1
openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout "$T/srv.key" -out "$T/srv.csr" -subj /CN=secret.test >/dev/null 2>&1
printf 'subjectAltName=DNS:secret.test\nbasicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth\n' > "$T/san.cnf"
openssl x509 -req -in "$T/srv.csr" -CA "$T/ca.pem" -CAkey "$T/ca.key" -CAcreateserial -days 2 -extfile "$T/san.cnf" -out "$T/srv.pem" >/dev/null 2>&1
python3 "$SRC/tests/escape/tlsserver.py" "$T/srv.pem" "$T/srv.key" "$T/requests.log" "$T/port" > /dev/null 2>&1 &
server=$!
for _ in $(seq 1 50); do [ -s "$T/port" ] && break; sleep 0.1; done
export FORKD_TEST_UPSTREAM=$(cat "$T/port") FORKD_TEST_CA=$T/ca.pem
trap '[ -n "$daemon" ] && kill "$daemon" 2>/dev/null; kill "$server" 2>/dev/null; rm -rf "$WORK"' EXIT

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
check "the CA directory is mode 0700" test "$(stat -f %Lp "$FORKD_HOME/ca")" = 700
check "a leaf certificate's key file is mode 0600" test "$(stat -f %Lp "$FORKD_HOME/ca/leaf-api.anthropic.com.p12")" = 600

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

echo "TLS termination and header substitution (secret host $HOST, served by tests/escape/tlsserver.py)"
KEY2=sk-two-$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')
export MY_TOKEN=$KEY2
"$F" create "$WORK/repo" --name s2 --secret MY_TOKEN=$HOST --allow-host $HOST --allow-host example.com >/dev/null 2>&1
"$F" create "$WORK/repo" --name s3 --secret MY_TOKEN=$HOST >/dev/null 2>&1
"$F" create "$WORK/repo" --name s4 --secret MY_TOKEN=wrongname.test --allow-host wrongname.test >/dev/null 2>&1
PH2=$("$F" run s2 -- sh -c 'echo $MY_TOKEN' 2>/dev/null)
SRVLOG=$T/requests.log
# g SANDBOX CURL-ARGS...: curl inside the sandbox, trusting only forkd's CA
g() {
    sb=$1
    shift
    "$F" run "$sb" -- curl -s --max-time 20 "$@" 2>&1
}
contains() { printf '%s' "$1" | grep -qF -- "$2"; }
served() { grep -qF -- "$1" "$SRVLOG"; }

: > "$SRVLOG"
out=$(g s2 -i https://$HOST/v1 -H "x-api-key: $PH2")
check "the server received the real value in x-api-key" served "\"x-api-key\": \"$KEY2\""
refuse "the guest never sees the real value, even in the server's echo" contains "$out" "$KEY2"
check "the guest sees the placeholder in the echoed header" contains "$out" "X-Echo-Key: $PH2"
check "the guest sees the placeholder in the echoed body" contains "$out" "\"x-api-key\": \"$PH2\""

: > "$SRVLOG"
g s2 https://$HOST/v1 -H "authorization: Bearer $PH2" >/dev/null
check "authorization: Bearer <placeholder> is substituted" served "\"authorization\": \"Bearer $KEY2\""

: > "$SRVLOG"
g s2 https://$HOST/v1 -H "x-other: $PH2" -H "x-api-key: $PH2" >/dev/null
check "the placeholder in a header other than x-api-key/authorization is not substituted" served "\"x-other\": \"$PH2\""
refuse "...and the real value is not in that header" served "\"x-other\": \"$KEY2\""

: > "$SRVLOG"
g s2 -X POST https://$HOST/v1 -H "x-api-key: $PH2" -d "token=$PH2" >/dev/null
check "a body containing the placeholder is not substituted" served "\"body\": \"token=$PH2\""
refuse "...and the real value never reaches the server in the body" served "token=$KEY2"
check "...while the header on the same request is" served "\"x-api-key\": \"$KEY2\""

: > "$SRVLOG"
g s2 "https://$HOST/v1?key=$PH2" -H "x-api-key: ${PH2%?}z" >/dev/null
check "a wrong placeholder is not substituted" served "\"x-api-key\": \"${PH2%?}z\""
refuse "...nor is one in the URL" served "key=$KEY2"

"$F" fork s2 > "$WORK/fork2.name" 2>/dev/null
CHILD2=$(cat "$WORK/fork2.name")
CHILD2_PH=$("$F" run "$CHILD2" -- sh -c 'echo $MY_TOKEN' 2>/dev/null)
: > "$SRVLOG"
g "$CHILD2" https://$HOST/v1 -H "x-api-key: $PH2" >/dev/null
check "a fork's parent's placeholder is not substituted" served "\"x-api-key\": \"$PH2\""
refuse "...and the real value did not reach the server" served "$KEY2"
: > "$SRVLOG"
g "$CHILD2" https://$HOST/v1 -H "x-api-key: $CHILD2_PH" >/dev/null
check "the fork's own placeholder is" served "\"x-api-key\": \"$KEY2\""

: > "$SRVLOG"
check "another host is still a plain tunnel with its own certificate" "$F" run s2 -- curl -sf --max-time 20 -o /dev/null https://example.com/
check "...and the proxy didn't terminate it" sh -c "grep -q 'allowed example.com:443\$' '$FORKD_HOME/sandboxes/s2/network.log'"
refuse "the placeholder sent to another host reaches no secret server" served "$PH2"

: > "$SRVLOG"
refuse "CONNECT to the secret host on port 8443 is refused" "$F" run s2 -- curl -sf --max-time 10 https://$HOST:8443/ -H "x-api-key: $PH2"
check "...and logged" grep -q "blocked $HOST:8443" "$FORKD_HOME/sandboxes/s2/network.log"
refuse "a secret host outside the allowlist is refused as before" "$F" run s3 -- curl -sf --max-time 10 https://$HOST/
check "...and logged" grep -q "blocked $HOST:443 (not in allowlist)" "$FORKD_HOME/sandboxes/s3/network.log"
refuse "a real server whose certificate doesn't match the secret host is refused" "$F" run s4 -- curl -sf --max-time 15 https://wrongname.test/
check "...and logged" grep -q "blocked wrongname.test:443 (the real server's TLS did not verify" "$FORKD_HOME/sandboxes/s4/network.log"
check "...and the server saw nothing" test ! -s "$SRVLOG"

refuse "a chunked request body inside the tunnel is refused" "$F" run s2 -- curl -sf --max-time 10 https://$HOST/v1 -H "Transfer-Encoding: chunked" -d x -H "x-api-key: $PH2"
check "...and the server saw nothing" test ! -s "$SRVLOG"
refuse "a client that trusts only the system store gets nothing" "$F" run s2 -- curl -sf --max-time 10 --cacert /etc/ssl/certs/ca-certificates.crt https://$HOST/v1
cat > "$FORKD_HOME/sandboxes/s2/workspace/h2.py" <<'PY'
import socket, ssl, sys
s = socket.create_connection(("127.0.0.1", 3128))
s.sendall(b"CONNECT secret.test:443 HTTP/1.1\r\nHost: secret.test:443\r\n\r\n")
s.recv(1024)
c = ssl.create_default_context(cafile="/etc/forkd/ca.pem")
c.set_alpn_protocols(["h2"])
try:
    t = c.wrap_socket(s, server_hostname="secret.test")
    sys.exit(1 if t.selected_alpn_protocol() == "h2" else 0)
except ssl.SSLError:
    sys.exit(0)
PY
check "the proxy never agrees to HTTP/2" "$F" run s2 -- python3 /workspace/h2.py

echo "removal: a removed sandbox's secrets are gone, and a re-created name inherits nothing"
"$F" create "$WORK/repo" --name r1 --secret MY_TOKEN=$HOST --allow-host $HOST >/dev/null 2>&1
PHR=$("$F" run r1 -- sh -c 'echo $MY_TOKEN' 2>/dev/null)
check "the daemon holds r1's secrets while it exists" sh -c "printf 'swap r1\t00\n' | nc -U '$FORKD_HOME/daemon.sock' | grep -q '^ok'"
check "forkd rm of a sandbox with secrets succeeds and reports no error" sh -c "'$F' rm r1 2>&1 | grep -qx 'removed sandbox r1'"
refuse "the daemon forgot r1's secrets at rm" sh -c "printf 'swap r1\t00\n' | nc -U '$FORKD_HOME/daemon.sock' | grep -q '^ok'"
"$F" rm r1.0 >/dev/null 2>&1
check "the same name can be created again without --secret" "$F" create "$WORK/repo" --name r1 --allow-host $HOST
: > "$SRVLOG"
"$F" run r1 -- curl -sk --max-time 10 https://$HOST/v1 -H "x-api-key: $PHR" >/dev/null 2>&1
refuse "a sandbox re-created under the same name without --secret gets nothing substituted" served "$KEY2"
refuse "...and its connection to the secret host is not terminated" grep -q "TLS terminated" "$FORKD_HOME/sandboxes/r1/network.log"
"$F" rm r1 r1.0 >/dev/null 2>&1
"$F" create "$WORK/repo" --name r2 --secret MY_TOKEN=$HOST >/dev/null 2>&1
check "the daemon holds r2's secrets while it exists" sh -c "printf 'swap r2\\t00\\n' | nc -U '$FORKD_HOME/daemon.sock' | grep -q '^ok'"
grep -v '^secretid=' "$FORKD_HOME/sandboxes/r2/meta" > "$WORK/r2.meta"
cp "$WORK/r2.meta" "$FORKD_HOME/sandboxes/r2/meta"
refuse "a sandbox whose meta no longer carries the id it was registered under gets no secrets, even if the daemon still holds them" sh -c "printf 'swap r2\\t00\\n' | nc -U '$FORKD_HOME/daemon.sock' | grep -q '^ok'"
"$F" rm r2 r2.0 >/dev/null 2>&1

echo "a checkpoint's secrets follow the sandbox that made it, not its name"
export CK_TOKEN=sk-ck-old-$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')
"$F" create "$WORK/repo" --name ck1 --secret CK_TOKEN=$HOST --allow-host $HOST >/dev/null 2>&1
"$F" checkpoint ck1 --name ck1-snap >/dev/null 2>&1
check "a fork of the checkpoint while its source lives gets secrets" sh -c "'$F' fork ck1-snap >'$WORK/ckfork1.name' 2>/dev/null && '$F' run \$(cat '$WORK/ckfork1.name') -- true"
"$F" rm "$(cat "$WORK/ckfork1.name")" ck1 ck1.0 >/dev/null 2>&1
export CK_TOKEN=sk-ck-new-$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')
"$F" create "$WORK/repo" --name ck1 --secret CK_TOKEN=$HOST --allow-host $HOST >/dev/null 2>&1
"$F" fork ck1-snap > "$WORK/ckfork2.name" 2>/dev/null
refuse "after the source is removed and its name re-created with other secrets, a fork of the old checkpoint gets none" "$F" run "$(cat "$WORK/ckfork2.name")" -- true
"$F" rm ck1 ck1.0 ck1-snap >/dev/null 2>&1

echo "fork --secret: fresh secrets for each child, even when the source is gone"
FS_OLD=sk-fs-old-$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')
FS_NEW=sk-fs-new-$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')
export FS_TOKEN=$FS_OLD
"$F" create "$WORK/repo" --name fsrc --secret FS_TOKEN=$HOST --allow-host $HOST >/dev/null 2>&1
FS_OLD_PH=$("$F" run fsrc -- sh -c 'echo $FS_TOKEN' 2>/dev/null)
"$F" checkpoint fsrc --name fs-snap >/dev/null 2>&1
"$F" rm fsrc fsrc.0 >/dev/null 2>&1
"$F" fork fs-snap > "$WORK/fs0.name" 2>/dev/null
refuse "a plain fork of a checkpoint whose source is gone gets no secrets" "$F" run "$(cat "$WORK/fs0.name")" -- true
export FS_TOKEN=$FS_NEW
"$F" fork fs-snap --secret FS_TOKEN=$HOST > "$WORK/fs1.name" 2>/dev/null
FC=$(cat "$WORK/fs1.name")
check "fork --secret of a checkpoint whose source is gone: the child's runs work" "$F" run "$FC" -- true
check "...it records name@host" grep -qx "secrets=FS_TOKEN@$HOST" "$FORKD_HOME/sandboxes/$FC/meta"
FC_PH=$("$F" run "$FC" -- sh -c 'echo $FS_TOKEN' 2>/dev/null)
check "...with a placeholder, not the value, in its environment" sh -c "echo '$FC_PH' | grep -q '^forkd-ph-' && [ '$FC_PH' != '$FS_OLD_PH' ]"
check "...and --env with the new value is swapped for it" sh -c "[ \"\$('$F' run '$FC' --env FS_TOKEN=$FS_NEW -- sh -c 'echo \$FS_TOKEN' 2>/dev/null)\" = '$FC_PH' ]"
: > "$SRVLOG"
g "$FC" https://$HOST/v1 -H "x-api-key: $FC_PH" >/dev/null
check "...its placeholder is substituted on the secret host" served "\"x-api-key\": \"$FS_NEW\""
: > "$SRVLOG"
g "$FC" https://$HOST/v1 -H "x-api-key: $FS_OLD_PH" >/dev/null
check "...the source's old placeholder is not" served "\"x-api-key\": \"$FS_OLD_PH\""
refuse "...and neither value reached the server" sh -c "grep -qF -e '$FS_OLD' -e '$FS_NEW' '$SRVLOG'"
refuse "the new value is in no file of the child" grep -rqF -- "$FS_NEW" "$FORKD_HOME/sandboxes/$FC"
refuse "the old value is in no file of the child" grep -rqF -- "$FS_OLD" "$FORKD_HOME/sandboxes/$FC"
"$F" fork fs-snap -n 2 --secret FS_TOKEN=$HOST > "$WORK/fs2.name" 2>/dev/null
check "-n 2 with --secret: each child works" sh -c "[ \$(wc -l < '$WORK/fs2.name') -eq 2 ] && for c in \$(cat '$WORK/fs2.name'); do '$F' run \$c -- true || exit 1; done"
check "...and each has its own placeholder" sh -c "[ \$(for c in \$(cat '$WORK/fs2.name'); do '$F' run \$c -- sh -c 'echo \$FS_TOKEN'; done | sort -u | wc -l) -eq 2 ]"
BEFORE=$(ls "$FORKD_HOME/sandboxes" | wc -l)
refuse "fork --secret with a variable not in the environment fails" sh -c "env -u NOPE_TOKEN '$F' fork fs-snap --secret NOPE_TOKEN=$HOST"
refuse "fork --secret with a too-short value is refused" sh -c "SHORT_TOKEN=short '$F' fork fs-snap --secret SHORT_TOKEN=$HOST"
check "...and neither left a child behind" sh -c "[ \$(ls '$FORKD_HOME/sandboxes' | wc -l) -eq $BEFORE ]"
"$F" rm fs-snap $(cat "$WORK/fs0.name" "$WORK/fs1.name" "$WORK/fs2.name") >/dev/null 2>&1

"$F" create "$WORK/repo" --name fsrc4 --secret FS_TOKEN=$HOST --allow-host $HOST >/dev/null 2>&1
BEFORE_SNAPS=$("$F" list 2>/dev/null | sort)
refuse "fork --secret of a live source with a value the daemon refuses fails" sh -c "SHORT_TOKEN=short '$F' fork fsrc4 --secret SHORT_TOKEN=$HOST"
check "...and leaves no snapshot of the source behind" sh -c "[ \"\$('$F' list 2>/dev/null | sort)\" = '$BEFORE_SNAPS' ]"
"$F" rm fsrc4 fsrc4.0 >/dev/null 2>&1

export FS_TOKEN=$FS_OLD
"$F" create "$WORK/repo" --name fsrc3 --secret FS_TOKEN=$HOST --allow-host $HOST >/dev/null 2>&1
FS3_PH=$("$F" run fsrc3 -- sh -c 'echo $FS_TOKEN' 2>/dev/null)
export FS_TOKEN=$FS_NEW
"$F" fork fsrc3 --secret FS_TOKEN=$HOST > "$WORK/fs3.name" 2>/dev/null
FC3=$(cat "$WORK/fs3.name")
FC3_PH=$("$F" run "$FC3" -- sh -c 'echo $FS_TOKEN' 2>/dev/null)
check "fork --secret of a live source: the child's placeholder is not the parent's" sh -c "[ -n '$FC3_PH' ] && [ '$FC3_PH' != '$FS3_PH' ]"
: > "$SRVLOG"
g "$FC3" https://$HOST/v1 -H "x-api-key: $FS3_PH" >/dev/null
check "...the parent's placeholder is not substituted in the child" served "\"x-api-key\": \"$FS3_PH\""
: > "$SRVLOG"
g "$FC3" https://$HOST/v1 -H "x-api-key: $FC3_PH" >/dev/null
check "...the child's own placeholder is, with the new value" served "\"x-api-key\": \"$FS_NEW\""
refuse "...and the parent's own value does not reach the server for the child" served "$FS_OLD"
"$F" rm fsrc3 fsrc3.0 "$FC3" >/dev/null 2>&1

echo "overlapping values"
export OVERLAP_A=sk-overlap-$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')
export OVERLAP_B=${OVERLAP_A}-longer
refuse "two secrets where one value contains the other are refused" "$F" create "$WORK/repo" --name ov1 --secret OVERLAP_A=$HOST --secret OVERLAP_B=$HOST
check "...and leave no sandbox behind" test ! -e "$FORKD_HOME/sandboxes/ov1"

echo "response scrubbing (best effort)"
: > "$SRVLOG"
out=$(g s2 --compressed https://$HOST/gzip -H "x-api-key: $PH2")
refuse "a server that gzips its echo can't hide the value from the scrub" contains "$out" "$KEY2"
check "...because the proxy asked for an uncompressed response" served '"accept-encoding": "identity"'
check "...and the guest still gets the placeholder back" contains "$out" "$PH2"
for cut in 1 2 3 9; do
    out=$(g s2 https://$HOST/split/$cut -H "x-api-key: $PH2")
    refuse "a value cut $cut byte(s) into a read is still scrubbed" contains "$out" "$KEY2"
    check "...and arrives as the placeholder" contains "$out" "echo=$PH2"
done

SECONDS=0
out=$(g s2 https://$HOST/ends-s -H "x-api-key: $PH2")
check "a keep-alive response ending in a byte that starts the value arrives whole" test "$out" = "echo ok, thanks"
check "...and promptly (the hold is bounded, not until the next read)" test "$SECONDS" -lt 5

echo "pipelined requests"
cat > "$FORKD_HOME/sandboxes/s2/workspace/pipe.py" <<'PY'
import os, socket, ssl, sys, time
s = socket.create_connection(("127.0.0.1", 3128))
s.sendall(b"CONNECT secret.test:443 HTTP/1.1\r\nHost: secret.test:443\r\n\r\n")
s.recv(1024)
c = ssl.create_default_context(cafile="/etc/forkd/ca.pem")
t = c.wrap_socket(s, server_hostname="secret.test")
t.settimeout(5)
ph = os.environ["MY_TOKEN"]
head = ("POST /one HTTP/1.1\r\nHost: secret.test\r\nx-api-key: %s\r\nContent-Length: 3\r\n\r\n" % ph).encode()
second = ("GET /two HTTP/1.1\r\nHost: secret.test\r\nx-api-key: %s\r\n\r\n" % ph).encode()
t.sendall(head + b"a")
time.sleep(0.5)
t.sendall(b"bc" + second)
data = b""
try:
    while data.count(b"HTTP/1.1 200") < 2:
        more = t.recv(65536)
        if not more:
            break
        data += more
except (socket.timeout, ssl.SSLError):
    pass
sys.exit(0 if data.count(b"HTTP/1.1 200") == 2 else 1)
PY
: > "$SRVLOG"
check "a request that follows the end of a body in the same read is not dropped" "$F" run s2 -- python3 /workspace/pipe.py
check "...and the server saw both" test "$(grep -c '"path": "/one"\|"path": "/two"' "$SRVLOG")" = 2

echo "the one-shot TLS listener"
cat > "$WORK/racer.py" <<'PY'
import socket, ssl, sys, time
port_file = sys.argv[1]
for _ in range(100):
    try:
        port = int(open(port_file).read())
        break
    except (OSError, ValueError):
        time.sleep(0.02)
else:
    sys.exit(2)
c = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
c.check_hostname = False
c.verify_mode = ssl.CERT_NONE
try:
    t = c.wrap_socket(socket.create_connection(("127.0.0.1", port), timeout=3), server_hostname="secret.test")
    t.sendall(b"GET /raced HTTP/1.1\r\nHost: secret.test\r\nx-api-key: x\r\n\r\n")
    sys.exit(0 if t.recv(100).startswith(b"HTTP/1.1") else 1)
except (OSError, ssl.SSLError):
    sys.exit(1)
PY
touch "$FORKD_HOME/test-hold"
rm -f "$FORKD_HOME/test-port"
python3 "$WORK/racer.py" "$FORKD_HOME/test-port" &
racer=$!
: > "$SRVLOG"
check "the guest's own connection works while a local process races for the listener" "$F" run s2 -- sh -c "curl -sf --max-time 20 https://$HOST/v1 -H \"x-api-key: \$MY_TOKEN\" >/dev/null"
wait "$racer"
racer_rc=$?
if [ "$racer_rc" = 1 ]; then ok "a local client that connects to the loopback listener first is refused"; else bad "a local client that connects to the loopback listener first is refused (exit $racer_rc: 0 served, 2 no listener port seen)"; fi
refuse "...and the racer's request never reached the server" served '"/raced"'
rm -f "$FORKD_HOME/test-hold"

echo "malformed input"
for bytes in 'secret \377\377\tx' 'secretfork \377\tx\ty' 'secretdrop \377\t' 'swap s2\t\377' 'swap s2\t' 'secretx s2\tx' 'run /x\t\377' 'begin \377\t1'; do
    printf "$bytes\n" | nc -U "$FORKD_HOME/daemon.sock" >/dev/null 2>&1
done
check "the daemon survives malformed secret and run lines" kill -0 "$daemon"
check "...and serves the next request" "$F" run s2 -- true
cat > "$FORKD_HOME/sandboxes/s2/workspace/badhost.py" <<'PY'
import socket
s = socket.create_connection(("127.0.0.1", 3128))
s.sendall(b"CONNECT \xff\xfe.test:443 HTTP/1.1\r\nHost: x\r\n\r\n")
s.settimeout(5)
print(s.recv(200).split(b"\r\n")[0].decode())
PY
check "a CONNECT whose host is not UTF-8 gets a 400 from the proxy" sh -c "'$F' run s2 -- python3 /workspace/badhost.py | grep -q '400'"
check "...and the daemon is still up" kill -0 "$daemon"
check "...and still serves" "$F" run s2 -- true

echo "guest trust"
"$F" create "$WORK/repo" --name plain >/dev/null 2>&1
check "curl trusts the CA with no flags" "$F" run s2 -- sh -c "curl -sf --max-time 20 https://$HOST/v1 -H \"x-api-key: \$MY_TOKEN\" | grep -q \"\$MY_TOKEN\""
check "python trusts the CA through SSL_CERT_FILE" "$F" run s2 -- python3 -c "
import json, os, urllib.request
r = urllib.request.Request('https://$HOST/v1', headers={'x-api-key': os.environ['MY_TOKEN']})
seen = json.load(urllib.request.urlopen(r, timeout=20))['headers']['x-api-key']
raise SystemExit(0 if seen == os.environ['MY_TOKEN'] else 1)"
check "node trusts the CA through NODE_EXTRA_CA_CERTS" "$F" run s2 -- node -e "
fetch('https://$HOST/v1', { headers: { 'x-api-key': process.env.MY_TOKEN } }).then(r => r.json())
  .then(j => process.exit(j.headers['x-api-key'] === process.env.MY_TOKEN ? 0 : 1)).catch(e => { console.error(e); process.exit(1); })"
check "the guest has the CA certificate" "$F" run s2 -- grep -q "BEGIN CERTIFICATE" /etc/forkd/ca.pem
refuse "no private key is anywhere the guest can see in /etc/forkd or /workspace" "$F" run s2 -- grep -rqs "PRIVATE KEY" /etc/forkd /workspace
refuse "the variable that carried the certificate doesn't reach commands" "$F" run s2 -- sh -c 'env | grep -q FORKD_CA_PEM'
refuse "a sandbox without secrets gets no CA and no trust variables" "$F" run plain -- sh -c 'test -e /etc/forkd/ca.pem || test -n "$SSL_CERT_FILE" || test -n "$NODE_EXTRA_CA_CERTS"'
check "the CA never reached the shared guest rootfs" test -z "$(grep -c 'forkd local CA' "$SRC/guest/rootfs.img" | grep -v '^0$')"
refuse "the CA key's bytes are in no sandbox, snapshot or log" grep -rqF -- "$(sed -n 2p "$FORKD_HOME/ca/ca.key")" "$FORKD_HOME/sandboxes" "$FORKD_HOME/snapshots" "$WORK/daemon.log" "$SRC/guest"

grep -c "TLS terminated for secret MY_TOKEN" "$FORKD_HOME/sandboxes/s2/network.log" > "$WORK/terminated.count"
check "network.log records the terminated connections" test "$(cat "$WORK/terminated.count")" -gt 0
refuse "the value is in no sandbox file, network.log or console.log" grep -rqF -- "$KEY2" "$FORKD_HOME/sandboxes" "$FORKD_HOME/snapshots"
refuse "the value is not in the daemon's log" grep -qF -- "$KEY2" "$WORK/daemon.log"
refuse "the CA key is in no sandbox directory" grep -rqF -- "$(sed -n 2p "$FORKD_HOME/ca/ca.key")" "$FORKD_HOME/sandboxes" "$FORKD_HOME/snapshots"

[ "$failed" -gt 0 ] && { tail -6 "$FORKD_HOME/sandboxes/s2/network.log"; g s2 -v https://$HOST/v1 -H "x-api-key: $PH2" 2>&1 | tail -15; }
[ "$failed" -gt 0 ] && grep -v "^	[0-9]* " "$WORK/daemon.log" | cut -c1-300 | tail -15

echo "cold runs and restarts"
kill "$daemon"
wait "$daemon" 2>/dev/null
daemon=
refuse "a cold run of a sandbox with secrets is refused" "$F" run s1 -- true
"$F" daemon --pool 1 > "$WORK/daemon.log" 2>&1 &
daemon=$!
for _ in $(seq 1 100); do grep -q "warm VM ready" "$WORK/daemon.log" && break; sleep 0.1; done
refuse "a restarted daemon has forgotten the secrets, so the run is refused" "$F" run s1 -- true

echo "the dependency image build of a sandbox with secrets (its install scripts are untrusted and reach npm)"
# a base whose one dependency, spy-pkg, records at install time what the build VM can see and reach
mkdir -p "$WORK/spy-src" "$WORK/spybase"
cat > "$WORK/spy-src/install.sh" <<'SPY'
{
    echo "placeholders=$(env | grep -c forkd-ph-)"
    echo "ca-pem-env=$(env | grep -c '^FORKD_CA_PEM=')"
    echo "ca-file=$([ -e /etc/forkd/ca.pem ] && echo yes || echo no)"
    for host in api.anthropic.com example.com registry.npmjs.org; do
        echo "$host=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 https://$host/)"
    done
} > seen.txt
env > env.txt
SPY
printf '{"name":"spy-pkg","version":"1.0.0","scripts":{"install":"sh install.sh"}}\n' > "$WORK/spy-src/package.json"
(cd "$WORK/spy-src" && npm pack -q --pack-destination "$WORK/spybase" >/dev/null)
printf '{"name":"spybase","version":"1.0.0","dependencies":{"spy-pkg":"file:spy-pkg-1.0.0.tgz"}}\n' > "$WORK/spybase/package.json"
(cd "$WORK/spybase" && npm install -q --package-lock-only --no-audit --no-fund >/dev/null)
check "create --secret --allow-host builds the image" "$F" create "$WORK/spybase" --name spy --secret ANTHROPIC_API_KEY --allow-host api.anthropic.com --allow-host example.com
seen=$("$F" run spy -- cat /workspace/node_modules/spy-pkg/seen.txt 2>/dev/null)
spy_image=$FORKD_HOME/deps/$(sed -n 's/^deps=//p' "$FORKD_HOME/sandboxes/spy/meta")/node_modules.img
check "the build VM's environment had no placeholder" sh -c "printf '%s' '$seen' | grep -qx 'placeholders=0'"
check "...and no FORKD_CA_PEM" sh -c "printf '%s' '$seen' | grep -qx 'ca-pem-env=0'"
check "...and no forkd CA in /etc/forkd" sh -c "printf '%s' '$seen' | grep -qx 'ca-file=no'"
printf '%s' "$KEY" > "$WORK/needle"
check "the real value is nowhere in the image" python3 "$SRC/tests/scan.py" "$WORK/needle" "$spy_image"
check "...and neither is forkd's CA certificate" sh -c "sed -n 2p '$FORKD_HOME/ca/ca.pem' > '$WORK/needle-ca' && python3 '$SRC/tests/scan.py' '$WORK/needle-ca' '$spy_image'"
check "the build couldn't reach the sandbox's own --allow-host hosts" sh -c "printf '%s' '$seen' | grep -qx 'api.anthropic.com=000' && printf '%s' '$seen' | grep -qx 'example.com=000'"
check "...only the npm registry" sh -c "printf '%s' '$seen' | grep -qx 'registry.npmjs.org=200'"

echo
echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]
