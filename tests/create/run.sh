#!/bin/sh
# create clones once: sandboxes from an unchanged base share its snapshot, a change git sees gets a new one,
# and ignored folders (node_modules) always come fresh from the base. Needs ./forkd built; no VM, no Docker.
set -u
cd "$(dirname "$0")/../.."
WORK=$(mktemp -d /tmp/forkd-create.XXXXXX)
trap 'rm -rf "$WORK"' EXIT
export FORKD_HOME=$WORK/home
F=$PWD/forkd
R=$WORK/repo
mkdir -p "$R/dep"
printf 'dep/\n' > "$R/.gitignore"
echo one > "$R/a.txt"
echo v1 > "$R/dep/x"
passed=0 failed=0
check() { if [ "$2" = "$3" ]; then echo "ok    $1"; passed=$((passed + 1)); else echo "FAIL  $1 (got '$2', want '$3')"; failed=$((failed + 1)); fi; }
snap() { sed -n 's/^snapshot=//p' "$FORKD_HOME/sandboxes/$1/meta"; }

"$F" create "$R" --name s1 >/dev/null
"$F" create "$R" --name s2 >/dev/null
check "a second create from an unchanged base shares the first one's snapshot" "$(snap s2)" "$(snap s1)"
echo v2 > "$R/dep/x"
"$F" create "$R" --name s3 >/dev/null
check "a change only in ignored files still shares the snapshot" "$(snap s3)" "$(snap s1)"
check "...but the workspace gets the base's current ignored files" "$(cat "$FORKD_HOME/sandboxes/s3/workspace/dep/x")" v2
echo two >> "$R/a.txt"
"$F" create "$R" --name s4 >/dev/null
[ "$(snap s4)" != "$(snap s1)" ] && check "a change git sees gets a new snapshot" new new || check "a change git sees gets a new snapshot" shared new
"$F" diff s4 >/dev/null
check "the new sandbox diffs clean against its own snapshot" $? 0
echo agent >> "$FORKD_HOME/sandboxes/s2/workspace/a.txt"
check "a sharing sandbox diffs against the shared snapshot" "$("$F" diff s2 | grep -c '^+agent$')" 1
"$F" rm s1 s2 s3 s4 >/dev/null
"$F" gc >/dev/null
check "gc removes the shared snapshot once no sandbox uses it" "$(ls "$FORKD_HOME/snapshots")" ""
echo
echo "$passed passed, $failed failed"
[ "$failed" = 0 ]
