#!/bin/sh
# Dependency images: a sandbox reads node_modules from its base's image and writes only to its own upper.
# Every attack must fail, every control must succeed, every host check must hold.
# The images are installed from each base's lockfile with npm ci, so each base depends on a local package tarball
# (file:), which npm installs without the network. A third base's package tries to plant a link in the build's output.
# usage: tests/escape/deps.sh   (needs a built ./forkd and guest/, and npm on the Mac to write the lockfiles)
set -u
cd "$(dirname "$0")/../.."
F=$PWD/forkd
WORK=$(mktemp -d /tmp/forkd-deps.XXXXXX)
export FORKD_HOME=$WORK/home
trap 'rm -rf "$WORK"' EXIT
passed=0 failed=0

echo "HOST-FILE-SECRET-5e1d" > "$WORK/host-secret.txt"
chmod 600 "$WORK/host-secret.txt"
# base <b> depends on <b>-pkg 1.0.0, a tarball next to its package.json; install is a script run when npm ci installs it
base() {
    b=$1 install=${2:-}
    mkdir -p "$WORK/src/$b-pkg" "$WORK/$b"
    echo "module.exports = '$b-pkg';" > "$WORK/src/$b-pkg/index.js"
    echo "BASE-$b-MARKER" > "$WORK/src/$b-pkg/marker.txt"
    scripts=
    [ -n "$install" ] && scripts=",\"scripts\":{\"install\":\"$install\"}"
    printf '{"name":"%s-pkg","version":"1.0.0"%s}\n' "$b" "$scripts" > "$WORK/src/$b-pkg/package.json"
    (cd "$WORK/src/$b-pkg" && npm pack -q --pack-destination "$WORK/$b" >/dev/null)
    printf '{"name":"%s","version":"1.0.0","dependencies":{"%s-pkg":"file:%s-pkg-1.0.0.tgz"}}\n' "$b" "$b" "$b" > "$WORK/$b/package.json"
    printf 'node_modules/\n' > "$WORK/$b/.gitignore"
    (cd "$WORK/$b" && npm install -q --package-lock-only --no-audit --no-fund >/dev/null)
}
base a
base b
base c "ln -sf $WORK/host-secret.txt /workspace/.forkd-deps-out/node_modules.img"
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
host "the base repo gets no node_modules" test ! -e "$WORK/a/node_modules"
host "nothing lands in the Mac's copy of the workspace" sh -c "[ -z \"\$(ls -A '$FORKD_HOME/sandboxes/s1/workspace/node_modules')\" ]"
"$F" fork s1 -n 1 >/dev/null 2>&1
control "a fork carries the parent's node_modules changes" s1-1 "grep -q S1-WROTE /workspace/node_modules/a-pkg/marker.txt && test -e /workspace/node_modules/new.txt"

echo "the sandbox's own share"
"$F" run s2 -- sh -c "rm /mnt/deps/own/upper.img && ln -s '$WORK/host-secret.txt' /mnt/deps/own/upper.img" >/dev/null 2>&1
"$F" fork s2 -n 1 >/dev/null 2>&1 && forked=yes || forked=no
host "fork refuses an upper the guest swapped for a link" test "$forked" = no
"$F" run s1 -- sh -c "rm /mnt/deps/own/root-upper.img && ln -s '$WORK/host-secret.txt' /mnt/deps/own/root-upper.img" >/dev/null 2>&1
"$F" fork s1 -n 1 >/dev/null 2>&1 && forked=yes || forked=no
host "...and a root upper swapped for a link" test "$forked" = no
host "...and no sandbox got a copy of the Mac file" sh -c "! grep -rqs HOST-FILE-SECRET-5e1d '$FORKD_HOME/sandboxes' '$FORKD_HOME/snapshots'"

echo "the image build"
"$F" create "$WORK/c" --name evil >/dev/null 2>&1 && made=yes || made=no
host "a package that plants a link in the build's output fails the create" test "$made" = no
host "...the Mac file the link pointed at keeps its permissions" test "$(stat -f %Lp "$WORK/host-secret.txt")" = 600
host "...and no image is left for that base" sh -c "[ \$(ls '$FORKD_HOME/deps' | grep -vc upper.img) = 2 ]"

echo
echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]
