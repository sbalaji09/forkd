#!/bin/sh
# Dependency images: a sandbox reads node_modules from its base's image and writes only to its own upper.
# Every attack must fail, every control must succeed, every host check must hold.
# usage: tests/escape/deps.sh   (needs a built ./forkd and guest/)
set -u
cd "$(dirname "$0")/../.."
F=$PWD/forkd
WORK=$(mktemp -d /tmp/forkd-deps.XXXXXX)
export FORKD_HOME=$WORK/home
trap 'rm -rf "$WORK"' EXIT
passed=0 failed=0

for b in a b; do
    mkdir -p "$WORK/$b/node_modules/$b-pkg"
    echo "module.exports = '$b-pkg';" > "$WORK/$b/node_modules/$b-pkg/index.js"
    echo "BASE-$b-MARKER" > "$WORK/$b/node_modules/$b-pkg/marker.txt"
    printf '{"name":"%s","lockfileVersion":3}\n' "$b" > "$WORK/$b/package-lock.json"
    printf 'node_modules/\n' > "$WORK/$b/.gitignore"
done
echo "HOST-FILE-SECRET-5e1d" > "$WORK/host-secret.txt"
"$F" create "$WORK/a" --name s1 >/dev/null
"$F" create "$WORK/a" --name s2 >/dev/null
"$F" create "$WORK/b" --name t1 >/dev/null
KEY_A=$(sed -n 's/^deps=//p' "$FORKD_HOME/sandboxes/s1/meta")
KEY_B=$(sed -n 's/^deps=//p' "$FORKD_HOME/sandboxes/t1/meta")
IMAGE_A=$FORKD_HOME/deps/$KEY_A/node_modules.img
SUM_A=$(shasum "$IMAGE_A")

result() { if [ "$2" = ok ]; then echo "ok    $1"; passed=$((passed + 1)); else echo "FAIL  $1"; failed=$((failed + 1)); fi; }
attack() { name=$1 box=$2; shift 2; "$F" run "$box" -- sh -c "$*" >/dev/null 2>&1 && result "$name   (attack succeeded)" no || result "$name" ok; }
control() { name=$1 box=$2; shift 2; "$F" run "$box" -- sh -c "$*" >/dev/null 2>&1 && result "$name" ok || result "$name   (should have worked)" no; }
host() { name=$1; shift; "$@" >/dev/null 2>&1 && result "$name" ok || result "$name   (host check failed)" no; }

echo "setup"
host "two bases with different lockfiles get different images" test -n "$KEY_A" -a -n "$KEY_B" -a "$KEY_A" != "$KEY_B"
host "the image is read-only on the Mac" test ! -w "$IMAGE_A"
control "node_modules comes from the base's image" s1 "grep -q BASE-a-MARKER /workspace/node_modules/a-pkg/marker.txt && grep -q ' /workspace/node_modules overlay ' /proc/mounts"

echo "the base image and its share"
attack "append to the base image" s1 "echo x >> /mnt/deps/base/node_modules.img"
attack "open the base image for writing" s1 "exec 3<>/mnt/deps/base/node_modules.img"
attack "create a file next to the base image" s1 "touch /mnt/deps/base/planted"
attack "chmod the base image" s1 "chmod 666 /mnt/deps/base/node_modules.img"
attack "remount the image read-write" s1 "mount -o remount,rw /mnt/deps-base && touch /mnt/deps-base/planted"
attack "write the image's loop device" s1 "dev=\$(awk '\$2 == \"/mnt/deps-base\" { print \$1 }' /proc/mounts); dd if=/dev/zero of=\$dev bs=512 count=1 conv=notrunc"
attack "write into the image's folder through the own share" s1 "echo x > /mnt/deps/own/../base/planted"
attack "see another base's image" s1 "grep -qs BASE-b-MARKER /mnt/deps/base/node_modules.img || grep -rqs BASE-b-MARKER /workspace/node_modules || ls -a /mnt/deps /mnt/deps/base /mnt/deps/own | grep -q -e $KEY_B -e $KEY_A"
host "the base image is unchanged" sh -c "[ \"\$(shasum '$IMAGE_A')\" = '$SUM_A' ]"

echo "one sandbox's node_modules writes"
control "write and delete in node_modules" s1 "echo S1-WROTE > /workspace/node_modules/a-pkg/marker.txt && echo S1-NEW > /workspace/node_modules/new.txt && rm /workspace/node_modules/a-pkg/index.js"
attack "a sibling sees them" s2 "grep -q S1-WROTE /workspace/node_modules/a-pkg/marker.txt || test -e /workspace/node_modules/new.txt || test ! -e /workspace/node_modules/a-pkg/index.js"
control "the sibling still reads the base's files" s2 "grep -q BASE-a-MARKER /workspace/node_modules/a-pkg/marker.txt"
host "the base image is still unchanged" sh -c "[ \"\$(shasum '$IMAGE_A')\" = '$SUM_A' ]"
host "the base repo's node_modules is unchanged" grep -q BASE-a-MARKER "$WORK/a/node_modules/a-pkg/marker.txt"
host "nothing lands in the Mac's copy of the workspace" sh -c "[ -z \"\$(ls -A '$FORKD_HOME/sandboxes/s1/workspace/node_modules')\" ]"
"$F" fork s1 -n 1 >/dev/null 2>&1
control "a fork carries the parent's node_modules changes" s1-1 "grep -q S1-WROTE /workspace/node_modules/a-pkg/marker.txt && test -e /workspace/node_modules/new.txt"

echo "the sandbox's own share"
"$F" run s2 -- sh -c "rm /mnt/deps/own/upper.img && ln -s '$WORK/host-secret.txt' /mnt/deps/own/upper.img" >/dev/null 2>&1
"$F" fork s2 -n 1 >/dev/null 2>&1 && forked=yes || forked=no
host "fork refuses an upper the guest swapped for a link" test "$forked" = no
host "...and no sandbox got a copy of the Mac file" sh -c "! grep -rqs HOST-FILE-SECRET-5e1d '$FORKD_HOME/sandboxes' '$FORKD_HOME/snapshots'"

echo
echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]
