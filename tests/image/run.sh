#!/bin/sh
# boots a Docker image's own root filesystem in a sandbox, cold and through the daemon
# usage: tests/image/run.sh   (needs a built ./forkd and guest/, Docker running, and ubuntu:24.04 and alpine:3.24 already pulled)

set -u
cd "$(dirname "$0")/../.."
FORKD=$PWD/forkd
WORK=$(mktemp -d /tmp/forkd-image.XXXXXX)
export FORKD_HOME=$WORK/home
passed=0
failed=0
daemon=

cleanup() {
    [ -n "$daemon" ] && kill "$daemon" 2>/dev/null
    docker rmi forkd-image-test forkd-image-test-debian >/dev/null 2>&1
    rm -rf "$WORK"
}
trap cleanup EXIT

check() {
    name=$1
    shift
    if "$@" >/dev/null 2>&1; then
        echo "ok    $name"
        passed=$((passed + 1))
    else
        echo "FAIL  $name"
        failed=$((failed + 1))
    fi
}

# runs a command in a sandbox and passes when its output contains the expected text
says() {
    sandbox=$1
    expected=$2
    command=$3
    shift 3
    "$FORKD" run "$sandbox" "$@" -- sh -c "$command" 2>&1 | grep -q -- "$expected"
}

mkdir -p "$WORK/repo" "$WORK/build"
echo "app" > "$WORK/repo/app.txt"
printf 'FROM ubuntu:24.04\nENV FOO=bar\nWORKDIR /app\nRUN apt-get update -qq && apt-get install -y -qq curl ca-certificates >/dev/null\n' > "$WORK/build/Dockerfile"
docker build -q --pull=false --platform linux/arm64 -t forkd-image-test "$WORK/build" >/dev/null || { echo "docker build failed"; exit 1; }
./image-from-docker.sh forkd-image-test "$WORK/ubuntu.img" 2048 2>&1 || { echo "conversion failed"; exit 1; }
mkdir -p "$WORK/build-debian"
printf 'FROM debian:13.0-slim\nRUN apt-get update -qq && apt-get install -y -qq curl ca-certificates >/dev/null\n' > "$WORK/build-debian/Dockerfile"
docker build -q --pull=false --platform linux/arm64 -t forkd-image-test-debian "$WORK/build-debian" >/dev/null || { echo "docker build (debian) failed"; exit 1; }
./image-from-docker.sh forkd-image-test-debian "$WORK/debian.img" 1536 2>&1 || { echo "conversion (debian) failed"; exit 1; }

"$FORKD" create "$WORK/repo" --name task --image "$WORK/ubuntu.img" >/dev/null 2>&1
"$FORKD" create "$WORK/repo" --name plain >/dev/null 2>&1
"$FORKD" create "$WORK/repo" --name sized --cpus 2 --memory 2048 >/dev/null 2>&1
"$FORKD" create "$WORK/repo" --name aptbox --image "$WORK/ubuntu.img" --allow-host '*' >/dev/null 2>&1

phase() {
    echo "$1"
    check "image root is Ubuntu" says task 'Ubuntu' 'cat /etc/os-release'
    check "image ENV is applied" says task '^bar$' 'echo $FOO'
    check "image WORKDIR is the start directory" says task '^/app$' 'pwd'
    check "workspace is still mounted at /workspace" says task 'app' 'cat /workspace/app.txt'
    check "a write to the root disk is there in the next run" sh -c "
        '$FORKD' run task -- sh -c 'echo $2 > /root/marker' && '$FORKD' run task -- cat /root/marker | grep -q $2"
    check "--cwd beats the image WORKDIR" says task '^/tmp$' 'pwd' --cwd /tmp
    check "--env beats the image ENV" says task '^baz$' 'echo $FOO' --env FOO=baz
    check "--env adds a variable, values may hold =" says task '^a=b$' 'echo $NEW' --env NEW=a=b
    check "a bad --cwd exits 127" sh -c "'$FORKD' run task --cwd /nope -- true 2>&1 >/dev/null; [ \$? -eq 127 ]"
    check "a sandbox sized --cpus 2 sees 2 CPUs" says sized '^2$' 'nproc'
    check "a sandbox sized --memory 2048 sees about 2 GB" says sized 'MemTotal: *[12][0-9]\{6\} kB' 'grep MemTotal /proc/meminfo'
    check "apt-get update works with --allow-host '*'" says aptbox 'Packages' 'apt-get update >/dev/null 2>&1 && ls /var/lib/apt/lists'
    check "an ordinary sandbox still boots the default Debian root" says plain '^12\.' 'cat /etc/debian_version'
    check "an ordinary sandbox does not see the image's files" says plain 'No such file' 'cat /root/marker'
}

phase "cold boot" cold

"$FORKD" daemon --pool 1 > "$WORK/daemon.log" 2>&1 &
daemon=$!
for _ in $(seq 1 100); do grep -q "warm VM ready" "$WORK/daemon.log" && break; sleep 0.1; done
phase "through the daemon" warm
check "the daemon booted the image sandbox its own VM" grep -q "booted a VM for" "$WORK/daemon.log"
kill "$daemon"
wait "$daemon" 2>/dev/null
daemon=

echo "fork and checkpoint"
"$FORKD" daemon --pool 1 > "$WORK/daemon2.log" 2>&1 &
daemon=$!
for _ in $(seq 1 100); do grep -q "warm VM ready" "$WORK/daemon2.log" && break; sleep 0.1; done
"$FORKD" create "$WORK/repo" --name full --image "$WORK/ubuntu.img" --disk 1 >/dev/null 2>&1
"$FORKD" run full -- sh -c 'dd if=/dev/zero of=/root/big bs=1M; echo "dd ended"' > "$WORK/full.out" 2>&1
full_status=$?
check "writing into the root image past the disk limit is stopped" sh -c "[ $full_status -eq 255 ] && ! grep -q 'dd ended' '$WORK/full.out'"
check "...with the line that says why" grep -q "^forkd: the sandbox's VM was stopped: it holds 1\.[0-9]* GB on the Mac's disk and its limit is 1 GB$" "$WORK/full.out"
check "...the workspace holds next to nothing, so it was the image that counted" sh -c "[ \$(du -sm '$FORKD_HOME/sandboxes/full/workspace' | cut -f1) -lt 10 ]"
check "...and the next run is refused until the limit is raised" sh -c "
    '$FORKD' run full -- true 2>/dev/null; [ \$? -eq 255 ] && '$FORKD' disk full 3 && '$FORKD' run full -- true"
"$FORKD" rm full >/dev/null 2>&1
"$FORKD" create "$WORK/repo" --name src --image "$WORK/ubuntu.img" --cpus 2 --memory 1024 --keep-vm >/dev/null 2>&1
"$FORKD" run src -- sh -c 'echo before > /root/marker' >/dev/null 2>&1
"$FORKD" checkpoint src --name cp >/dev/null 2>&1
"$FORKD" run src -- sh -c 'echo after > /root/late' >/dev/null 2>&1
"$FORKD" fork cp -n 2 > "$WORK/forks" 2>/dev/null
fork_a=$(sed -n 1p "$WORK/forks")
fork_b=$(sed -n 2p "$WORK/forks")
check "two forks came out of the checkpoint" test -n "$fork_b"
check "a file outside /workspace is in a fork" says "$fork_a" '^before$' 'cat /root/marker'
check "a file outside /workspace is in the other fork" says "$fork_b" '^before$' 'cat /root/marker'
check "a parent write after the checkpoint is not in a fork" says "$fork_a" 'No such file' 'cat /root/late'
check "a fork keeps --cpus" says "$fork_a" '^2$' 'nproc'
check "a fork keeps --memory" says "$fork_a" 'MemTotal: *[0-9]\{6\} kB' 'grep MemTotal /proc/meminfo'
"$FORKD" run "$fork_a" -- sh -c 'echo a > /root/only-a' >/dev/null 2>&1
check "a write in one fork is not in the other fork" says "$fork_b" 'No such file' 'cat /root/only-a'
check "a write in a fork is not in the parent" says src 'No such file' 'cat /root/only-a'
live=$("$FORKD" fork src 2>/dev/null)
check "a fork straight from a live image sandbox has its files" says "$live" '^before$' 'cat /root/marker'
check "a fork from a live sandbox sees the parent's latest write" says "$live" '^after$' 'cat /root/late'
check "a fork from a live sandbox keeps --cpus" says "$live" '^2$' 'nproc'
kill "$daemon"
wait "$daemon" 2>/dev/null
daemon=
check "a missing --image path is refused" sh -c "! '$FORKD' create '$WORK/repo' --name bad --image '$WORK/nope.img'"

echo "secrets in image sandboxes (api.anthropic.com stands in for a secret host; the fake token is rejected with 401, which proves the real server was reached through forkd's TLS)"
"$FORKD" daemon --pool 1 > "$WORK/daemon3.log" 2>&1 &
daemon=$!
for _ in $(seq 1 100); do grep -q "warm VM ready" "$WORK/daemon3.log" && break; sleep 0.1; done
export GH_TOKEN=ghp_$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')
printf '%s' "$GH_TOKEN" > "$WORK/needle-token"
for flavour in ubuntu debian; do
    "$FORKD" create "$WORK/repo" --name "sec-$flavour" --image "$WORK/$flavour.img" --secret GH_TOKEN=api.anthropic.com --allow-host api.anthropic.com --allow-host example.com >/dev/null 2>&1
    sb=sec-$flavour
    [ -s "$WORK/ca-key.der" ] || /usr/bin/openssl rsa -in "$FORKD_HOME/ca/ca.key" -outform DER -out "$WORK/ca-key.der" 2>/dev/null
    check "$flavour: curl to the secret host works through forkd's certificate" says $sb '^[1-5][0-9][0-9]$' 'curl -s -o /dev/null -w "%{http_code}\n" --max-time 30 https://api.anthropic.com/'
    check "$flavour: the placeholder is sent as the credential and the real server rejects the fake token" says $sb '^401$' 'curl -s -o /dev/null -w "%{http_code}\n" --max-time 30 -H "Authorization: Bearer $GH_TOKEN" https://api.anthropic.com/v1/models'
    check "$flavour: another host is still verified against the system store" says $sb '^200$' 'curl -s -o /dev/null -w "%{http_code}\n" --max-time 30 https://example.com/'
    check "$flavour: the guest's env holds the placeholder, not the token" sh -c "'$FORKD' run $sb -- sh -c 'printf %s \"\$GH_TOKEN\"' | grep -q '^forkd-ph-'"
    "$FORKD" run $sb --env "GH_TOKEN=$GH_TOKEN" -- sh -c 'echo "$GH_TOKEN" > /root/t; echo "$GH_TOKEN" > /workspace/t' >/dev/null 2>&1
    check "$flavour: the token is not in root.img, the workspace, network.log or console.log" python3 tests/scan.py "$WORK/needle-token" "$FORKD_HOME/sandboxes/$sb"
    check "$flavour: the CA private key is not in root.img, the workspace or the logs" python3 tests/scan.py "$WORK/ca-key.der" "$FORKD_HOME/sandboxes/$sb"
    check "$flavour: the CA's PEM key text is not there either" sh -c "sed -n 2p '$FORKD_HOME/ca/ca.key' > '$WORK/needle-pem' && python3 tests/scan.py '$WORK/needle-pem' '$FORKD_HOME/sandboxes/$sb'"
    check "$flavour: the CA certificate is installed in the guest" says $sb 'BEGIN CERTIFICATE' 'cat /etc/forkd/ca.pem'
done
check "the token is in no checkpoint or snapshot either" python3 tests/scan.py "$WORK/needle-token" "$FORKD_HOME/snapshots"
check "network.log records the terminated connection" grep -q "TLS terminated for secret GH_TOKEN" "$FORKD_HOME/sandboxes/sec-ubuntu/network.log"

echo "a system bundle installed after the first command still ends up in the forkd bundle"
"$FORKD" create "$WORK/repo" --name sec-late --image "$WORK/ubuntu.img" --secret GH_TOKEN=api.anthropic.com --allow-host example.com >/dev/null 2>&1
"$FORKD" run sec-late -- sh -c 'mv /etc/ssl/certs/ca-certificates.crt /root/system-bundle && rm /etc/forkd/ca-bundle.pem' >/dev/null 2>&1
"$FORKD" run sec-late -- true >/dev/null 2>&1
check "with no system bundle the forkd bundle holds only forkd's CA" says sec-late '^1$' 'grep -c BEGIN /etc/forkd/ca-bundle.pem'
"$FORKD" run sec-late -- cp /root/system-bundle /etc/ssl/certs/ca-certificates.crt >/dev/null 2>&1
check "once the system bundle is back the forkd bundle has its roots and forkd's CA" sh -c "
    '$FORKD' run sec-late -- sh -c 'test \$(grep -c BEGIN /etc/forkd/ca-bundle.pem) -gt 100 && grep -q -x -f /etc/forkd/ca.pem /etc/forkd/ca-bundle.pem && echo bundle-ok' | grep -q bundle-ok"
check "a host that is not a secret verifies against that bundle alone" says sec-late '^200$' 'curl -s -o /dev/null -w "%{http_code}\n" --cacert "$CURL_CA_BUNDLE" --capath /nonexistent --max-time 30 https://example.com/'
kill "$daemon"
wait "$daemon" 2>/dev/null
daemon=

echo "rm"
# the sandbox disk is deleted by a background sh, so rm returns at once and frees the name
"$FORKD" create "$WORK/repo" --name doomed --image "$WORK/ubuntu.img" >/dev/null 2>&1
"$FORKD" run doomed -- sh -c 'mkdir -p /workspace/ro/sub && echo x > /workspace/ro/sub/f && chmod 555 /workspace/ro/sub /workspace/ro
    for i in $(seq 3000); do echo $i > /root/f$i; done
    for i in $(seq 400); do dd if=/dev/urandom of=/root/big bs=4k count=1 seek=$((i * 997 % 20000)) conv=notrunc 2>/dev/null; done; sync' >/dev/null 2>&1
t0=$(python3 -c 'import time; print(time.monotonic())')
"$FORKD" rm doomed >/dev/null 2>&1
t1=$(python3 -c 'import time; print(time.monotonic())')
ms=$(python3 -c "print(int(($t1 - $t0) * 1000))")
echo "      rm of a written image sandbox took $ms ms"
check "rm of a written image sandbox returns in under 100 ms" test "$ms" -lt 100
check "the sandbox directory is gone at once" test ! -e "$FORKD_HOME/sandboxes/doomed"
# create also made snapshots/doomed.0, which rm has always left for gc; gc skips a tmp entry while its delete runs
"$FORKD" gc >/dev/null 2>&1
check "the name is reusable at once" "$FORKD" create "$WORK/repo" --name doomed
for _ in $(seq 1 100); do [ -z "$(ls "$FORKD_HOME/tmp" 2>/dev/null)" ] && break; sleep 0.1; done
check "the background delete finishes, read-only folder included" test -z "$(ls "$FORKD_HOME/tmp")"
mkdir -p "$FORKD_HOME/tmp/rm-999999/sub" && chmod 555 "$FORKD_HOME/tmp/rm-999999/sub"
check "gc removes a leftover tmp entry whose pid is dead" sh -c "'$FORKD' gc | grep -q rm-999999 && [ ! -e '$FORKD_HOME/tmp/rm-999999' ]"

echo
echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]
