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
    docker rmi forkd-image-test >/dev/null 2>&1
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
printf 'FROM ubuntu:24.04\nENV FOO=bar\nWORKDIR /app\n' > "$WORK/build/Dockerfile"
docker build -q --pull=false --platform linux/arm64 -t forkd-image-test "$WORK/build" >/dev/null || { echo "docker build failed"; exit 1; }
./image-from-docker.sh forkd-image-test "$WORK/ubuntu.img" 2048 2>&1 || { echo "conversion failed"; exit 1; }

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
    check "an ordinary sandbox still boots Alpine" says plain 'alpinelinux.org' 'cat /etc/apk/repositories'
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
check "fork of an image sandbox is refused" sh -c "! '$FORKD' fork task"
check "checkpoint of an image sandbox is refused" sh -c "! '$FORKD' checkpoint task"
check "a missing --image path is refused" sh -c "! '$FORKD' create '$WORK/repo' --name bad --image '$WORK/nope.img'"

echo
echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]
