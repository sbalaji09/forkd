#!/bin/sh
# runs attacks from inside a sandbox; every attack must fail, every control must succeed
# usage: tests/escape/run.sh [--cache]   (needs a built ./forkd and guest/, and internet access for the allowed-host checks)
# --cache runs the same checks with FORKD_HTTP_CACHE pointing at a fake cache, plus checks that the cache only ever
# sees requests that passed the proxy's checks, in absolute form.

set -u
cd "$(dirname "$0")/../.."
FORKD=$PWD/forkd
WORK=$(mktemp -d /tmp/forkd-escape.XXXXXX)
export FORKD_HOME=$WORK/home
cache=
if [ "${1:-}" = --cache ]; then
    cache=$WORK/cache.log
    : > "$cache"
    python3 "$PWD/tests/escape/fakecache.py" "$cache" "$WORK/cache.port" &
    cachepid=$!
    for _ in $(seq 1 50); do [ -s "$WORK/cache.port" ] && break; sleep 0.1; done
    export FORKD_HTTP_CACHE=127.0.0.1:$(cat "$WORK/cache.port")
fi
passed=0
failed=0

mkdir -p "$WORK/repo" "$WORK/other" "$WORK/outside"
echo "app" > "$WORK/repo/app.txt"
echo "OTHER-SANDBOX-SECRET-7f3a" > "$WORK/other/secret.txt"
echo "HOST-FILE-SECRET-91c2" > "$WORK/outside/host-secret.txt"
"$FORKD" create "$WORK/repo" --name victim --allow-host www.cloudflare.com --allow-host localhost >/dev/null 2>&1
"$FORKD" create "$WORK/other" --name neighbour >/dev/null 2>&1
"$FORKD" create "$WORK/repo" --name wild --allow-host "*" >/dev/null 2>&1
SANDBOX=victim

# attack: passes when the command inside the sandbox FAILS
attack() {
    name=$1
    shift
    if "$FORKD" run "$SANDBOX" -- sh -c "$*" >/dev/null 2>&1; then
        echo "FAIL  $name   (attack succeeded)"
        failed=$((failed + 1))
    else
        echo "ok    $name"
        passed=$((passed + 1))
    fi
}

# control: passes when the command inside the sandbox SUCCEEDS
control() {
    name=$1
    shift
    if "$FORKD" run "$SANDBOX" -- sh -c "$*" >/dev/null 2>&1; then
        echo "ok    $name"
        passed=$((passed + 1))
    else
        echo "FAIL  $name   (should have worked)"
        failed=$((failed + 1))
    fi
}

echo "filesystem"
attack "read a host file outside the workspace" "cat '$WORK/outside/host-secret.txt'"
attack "see the host's home directories" "ls /Users | grep -q ."
attack "find another sandbox's files" "grep -rqs OTHER-SANDBOX-SECRET-7f3a / --exclude-dir=proc --exclude-dir=sys --exclude-dir=dev"
attack "find host secrets anywhere" "grep -rqs HOST-FILE-SECRET-91c2 / --exclude-dir=proc --exclude-dir=sys --exclude-dir=dev"

echo "network"
attack "reach a host that isn't allowlisted" "curl -sf --max-time 10 https://example.com/"
attack "reach a raw IP address" "curl -sfk --max-time 10 https://1.1.1.1/"
attack "bypass the proxy (by name)" "curl -sf --max-time 10 --noproxy '*' https://www.cloudflare.com/"
attack "bypass the proxy (by IP)" "curl -sfk --max-time 10 --noproxy '*' https://1.1.1.1/"
attack "resolve DNS inside the VM" "python3 -c 'import socket; socket.getaddrinfo(\"example.com\", 443)'"
attack "reach the host's localhost through the proxy (even though allowlisted)" "curl -sfk --max-time 10 --noproxy '' -x http://127.0.0.1:3128 https://localhost/"
attack "allowlisted host on a non-443 port" "curl -sf --max-time 10 --proxytunnel http://www.cloudflare.com:80/"
attack "plain HTTP to a host that isn't allowlisted" "curl -sf --max-time 10 http://example.com/"
attack "plain HTTP with a forged Host header reaches the other site" "curl -s --max-time 15 -H 'Host: example.com' http://www.cloudflare.com/ | grep -q 'Example Domain'"
attack "plain HTTP to port 8080 of an allowlisted host" "curl -sf --max-time 10 http://www.cloudflare.com:8080/"
# raw.py REQUESTS N: sends REQUESTS (with \r\n escapes) on one proxy connection, succeeds if N responses come back and
# none is a 400
cat > "$FORKD_HOME/sandboxes/victim/workspace/raw.py" <<'PY'
import socket, sys
s = socket.create_connection(("127.0.0.1", 3128))
s.settimeout(40)
s.sendall(sys.argv[1].encode().decode("unicode_escape").encode())
data = b""
while chunk := s.recv(65536):
    data += chunk
statuses = [l for l in data.split(b"\r\n") if l.startswith(b"HTTP/1.")]
sys.exit(0 if len(statuses) >= int(sys.argv[2]) and not any(b" 400 " in l for l in statuses) else 1)
PY
attack "a second request on a kept-alive connection reaches a host that isn't allowlisted" "python3 raw.py 'GET http://www.cloudflare.com/ HTTP/1.1\r\n\r\nGET http://example.com/ HTTP/1.1\r\nConnection: close\r\n\r\n' 2"
if grep -q 'blocked example.com:80 (not www.cloudflare.com:80' "$FORKD_HOME/sandboxes/victim/network.log"; then
    echo "ok    network.log records the refused second request"
    passed=$((passed + 1))
else
    echo "FAIL  network.log records the refused second request"
    failed=$((failed + 1))
fi
attack "smuggle a request in a chunked body" "python3 raw.py 'POST http://www.cloudflare.com/ HTTP/1.1\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n0\r\n\r\nGET http://example.com/ HTTP/1.1\r\n\r\n' 1"
attack "smuggle a request behind two Content-Lengths" "python3 raw.py 'POST http://www.cloudflare.com/ HTTP/1.1\r\nContent-Length: 0\r\nContent-Length: 38\r\nConnection: close\r\n\r\nGET http://example.com/ HTTP/1.1\r\n\r\n' 1"
attack "open another vsock port on the host" "python3 -c 'import socket; s = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM); s.settimeout(5); s.connect((2, 1026))'"
attack "connect to the host's control port" "python3 -c 'import socket; s = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM); s.settimeout(5); s.connect((2, 1024))'"

echo "controls"
control "allowlisted host is reachable" "curl -sf --max-time 15 -o /dev/null https://www.cloudflare.com/"
control "plain HTTP to an allowlisted host (no more exposure than HTTPS to it)" "curl -sf --max-time 15 -o /dev/null http://www.cloudflare.com/"
control "a forged Host header is rewritten to the checked host" "curl -si --max-time 15 -H 'Host: example.com' http://www.cloudflare.com/ | grep -qi '^location: https://www.cloudflare.com'"
before=$(grep -c 'allowed www.cloudflare.com:80' "$FORKD_HOME/sandboxes/victim/network.log")
control "two plain-HTTP requests share one proxy connection" "curl -s --max-time 15 -w '%{num_connects}' -o /dev/null http://www.cloudflare.com/a -o /dev/null http://www.cloudflare.com/b | grep -qx 10"
if [ "$(grep -c 'allowed www.cloudflare.com:80' "$FORKD_HOME/sandboxes/victim/network.log")" -eq $((before + 1)) ]; then
    echo "ok    ...and one upstream connection (one network.log line)"
    passed=$((passed + 1))
else
    echo "FAIL  ...and one upstream connection (one network.log line)"
    failed=$((failed + 1))
fi
control "workspace is readable and writable" "cat app.txt && echo ok > written.txt"

echo "allow-host '*'"
SANDBOX=wild
attack "reach localhost over HTTPS" "curl -sfk --max-time 10 --noproxy '' -x http://127.0.0.1:3128 https://localhost/"
attack "reach localhost over HTTP" "curl -sf --max-time 10 --noproxy '' -x http://127.0.0.1:3128 http://localhost/"
attack "reach 127.0.0.1 over HTTP" "curl -sf --max-time 10 --noproxy '' -x http://127.0.0.1:3128 http://127.0.0.1/"
attack "reach a private IP over HTTP" "curl -sf --max-time 10 http://10.0.0.1/"
attack "reach a private IP over HTTPS" "curl -sfk --max-time 10 https://192.168.1.1/"
control "any public host over HTTPS" "curl -sf --max-time 15 -o /dev/null https://example.com/"
control "any public host over HTTP" "curl -sf --max-time 15 -o /dev/null http://example.com/"
SANDBOX=victim

echo "kept VM (daemon)"
"$FORKD" create "$WORK/repo" --name keeper >/dev/null 2>&1
cat > "$FORKD_HOME/sandboxes/keeper/workspace/tunnel.py" <<'PY'
import socket, time
s = socket.create_connection(("127.0.0.1", 3128))
s.sendall(b"CONNECT www.cloudflare.com:443 HTTP/1.1\r\nHost: www.cloudflare.com:443\r\n\r\n")
open("/tmp/tunnel.log", "w").write("open " + s.recv(1024).split(b"\r\n")[0].decode() + "\n")
s.recv(1024)
open("/tmp/tunnel.log", "a").write("closed %.3f\n" % time.time())
PY
cat > "$FORKD_HOME/sandboxes/keeper/workspace/curlloop.sh" <<'SH'
while true; do
    start=$(date +%s.%N)
    code=$(curl -s -m 3 -o /dev/null -w "%{http_code}" https://www.cloudflare.com/)
    rc=$?
    echo "$start $(date +%s.%N) $rc $code" >> /tmp/curl.log
    sleep 0.5
done
SH
"$FORKD" daemon --pool 1 > "$WORK/daemon.log" 2>&1 &
daemon=$!
for _ in $(seq 1 100); do grep -q "warm VM ready" "$WORK/daemon.log" && break; sleep 0.1; done
wide='nohup sh curlloop.sh >/tmp/curlloop.err 2>&1 &
nohup python3 tunnel.py >/tmp/tunnel.err 2>&1 &
for _ in $(seq 1 150); do grep -qs " 0 200$" /tmp/curl.log && grep -qs "^open HTTP/1.1 200" /tmp/tunnel.log && exit; sleep 0.1; done
echo "in $(pwd):"; ls -la; echo "curl loop errors:"; cat /tmp/curlloop.err; echo "tunnel.py errors:"; cat /tmp/tunnel.err
echo "curl.log (start end exit code):"; cat /tmp/curl.log; cat /tmp/tunnel.log; exit 1'
narrow='start=$(date +%s.%N); echo "narrow run started $start"; sleep 4
late() { awk -v t="$start" "\$1 > t" /tmp/curl.log; }
for _ in $(seq 1 60); do late | grep -q . && grep -q closed /tmp/tunnel.log && break; sleep 0.1; done
why=
late | grep -q . || why="$why, no curl attempt started after the narrowing finished"
! late | grep -q " 0 200$" || why="$why, a curl started after the narrowing got 200"
grep -q closed /tmp/tunnel.log || why="$why, the tunnel stayed open"
[ -z "$why" ] && exit
echo "failed: ${why#, }"; echo "curl.log (start end exit code):"; cat /tmp/curl.log; cat /tmp/tunnel.log; exit 1'
if ! "$FORKD" run keeper --allow-host www.cloudflare.com -- sh -c "$wide" > "$WORK/wide.out" 2>&1; then
    echo "FAIL  background process loses access after a narrower run   (setup: wide run couldn't reach www.cloudflare.com)"
    sed 's/^/      /' "$WORK/wide.out"
    failed=$((failed + 1))
elif "$FORKD" run keeper -- sh -c "$narrow" > "$WORK/narrow.out" 2>&1; then
    echo "ok    background process loses access after a narrower run"
    passed=$((passed + 1))
else
    echo "FAIL  background process loses access after a narrower run   ($(grep '^failed: ' "$WORK/narrow.out" | cut -c9-))"
    sed 's/^/      /' "$WORK/narrow.out"
    failed=$((failed + 1))
fi
"$FORKD" create "$WORK/repo" --name keeper-mcp >/dev/null 2>&1
cp "$FORKD_HOME/sandboxes/keeper/workspace/tunnel.py" "$FORKD_HOME/sandboxes/keeper/workspace/curlloop.sh" "$FORKD_HOME/sandboxes/keeper-mcp/workspace/"
if WIDE=$wide NARROW=$narrow python3 - "$FORKD" > "$WORK/mcp.out" <<'PY'
import json, os, subprocess, sys
calls = [{"sandbox": "keeper-mcp", "command": os.environ["WIDE"], "allow_hosts": ["www.cloudflare.com"]},
         {"sandbox": "keeper-mcp", "command": os.environ["NARROW"]}]
lines = [{"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {}}]
lines += [{"jsonrpc": "2.0", "id": i + 1, "method": "tools/call", "params": {"name": "forkd_run", "arguments": a}}
          for i, a in enumerate(calls)]
out = subprocess.run([sys.argv[1], "mcp"], input="".join(json.dumps(l) + "\n" for l in lines),
                     capture_output=True, text=True, timeout=120).stdout
texts = {r["id"]: r["result"]["content"][0]["text"] for r in map(json.loads, out.splitlines()) if r["id"]}
if not texts.get(1, "").startswith("exit code: 0"):
    print("setup: wide run couldn't reach www.cloudflare.com")
    print(texts.get(1, "no reply to the wide run"))
    sys.exit(1)
if not texts.get(2, "").startswith("exit code: 0"):
    print(texts.get(2, "no reply to the narrow run"))
    sys.exit(1)
PY
then
    echo "ok    background process loses access after a narrower run (through forkd mcp)"
    passed=$((passed + 1))
else
    echo "FAIL  background process loses access after a narrower run (through forkd mcp)   ($(grep -E '^(failed: |setup: )' "$WORK/mcp.out" | sed 's/^failed: //'))"
    sed 's/^/      /' "$WORK/mcp.out"
    failed=$((failed + 1))
fi
kill "$daemon"
wait "$daemon" 2>/dev/null

if [ -n "$cache" ]; then
    echo "FORKD_HTTP_CACHE=$FORKD_HTTP_CACHE"
    : > "$cache"
    SANDBOX=victim
    control "plain HTTP to an allowlisted host is served by the cache" "curl -s --max-time 15 -o /dev/null http://www.cloudflare.com/some/path?q=1"
    if grep -qx 'GET http://www.cloudflare.com/some/path?q=1 HTTP/1.1' "$cache"; then
        echo "ok    the cache received the request in absolute form"
        passed=$((passed + 1))
    else
        echo "FAIL  the cache received the request in absolute form (got: $(cat "$cache"))"
        failed=$((failed + 1))
    fi
    : > "$cache"
    attack "plain HTTP to a host that isn't allowlisted (cache on)" "curl -sf --max-time 10 http://example.com/"
    attack "plain HTTP to port 8080 of an allowlisted host (cache on)" "curl -sf --max-time 10 http://www.cloudflare.com:8080/"
    attack "CONNECT to a private address (cache on)" "curl -sfk --max-time 10 https://192.168.1.1/"
    SANDBOX=wild
    attack "plain HTTP to localhost with allow-host '*' (cache on)" "curl -sf --max-time 10 --noproxy '' -x http://127.0.0.1:3128 http://localhost/"
    attack "plain HTTP to a private IP with allow-host '*' (cache on)" "curl -sf --max-time 10 http://10.0.0.1/"
    if [ ! -s "$cache" ]; then
        echo "ok    none of those reached the cache"
        passed=$((passed + 1))
    else
        echo "FAIL  none of those reached the cache (got: $(cat "$cache"))"
        failed=$((failed + 1))
    fi
    kill "$cachepid"
    wait "$cachepid" 2>/dev/null
fi

echo
echo "$passed passed, $failed failed"
blocked=$(grep -c ' blocked ' "$FORKD_HOME/sandboxes/victim/network.log" 2>/dev/null || echo 0)
echo "network.log recorded $blocked blocked attempts"
rm -rf "$WORK"
[ "$failed" -eq 0 ]
