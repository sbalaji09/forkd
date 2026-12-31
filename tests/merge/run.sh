#!/bin/sh
# forkd merge as a three-way merge (M13-WORKTREES.md step 1). No VM: each check edits sandbox workspaces from the host.
# Builds its own forkd with -DFORKD_TESTING for the check that changes the repo during a merge.
# usage: tests/merge/run.sh
set -u
cd "$(dirname "$0")/../.."
WORK=$(mktemp -d /tmp/fkmerge.XXXXXX)
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin"
clang -O2 -Wall forkd.c run.c -o "$WORK/bin/forkd" || exit 1
clang -fobjc-arc -Wall -DFORKD_TESTING -framework Foundation -framework Virtualization -framework Network -framework Security \
    forkd.m run.c -o "$WORK/bin/forkd-core" || exit 1
codesign -s - --entitlements forkd.entitlements -f "$WORK/bin/forkd-core" 2>/dev/null
ln -s "$PWD/guest" "$WORK/bin/guest"
F=$WORK/bin/forkd
export FORKD_HOME=$WORK/home
S=$FORKD_HOME/sandboxes
passed=0 failed=0
check() { if [ "$2" = "$3" ]; then echo "ok    $1"; passed=$((passed + 1)); else echo "FAIL  $1 (got '$2', want '$3')"; failed=$((failed + 1)); fi; }
lines() { tr '\n' ' ' < "$1"; }
# repo NAME: a fresh committed repo with f (lines 1-6), g and a .gitignore for .env and node_modules
repo() {
    R=$WORK/$1
    mkdir -p "$R"
    printf '1\n2\n3\n4\n5\n6\n' > "$R/f"
    printf 'g\n' > "$R/g"
    printf '.env\nnode_modules/\n' > "$R/.gitignore"
    (cd "$R" && git init -q && git add -A && git -c user.name=t -c user.email=t@localhost commit -qm base)
}
edit() { sed -i '' "$2" "$1"; }

echo "sandbox into sandbox"
repo r1
"$F" create "$WORK/r1" --name p >/dev/null 2>&1
"$F" fork p -n 3 >/dev/null 2>&1
edit "$S/p/workspace/f" 's/^2$/PARENT/'
edit "$S/p-1/workspace/f" 's/^4$/CHILD/'
"$F" merge p-1 > "$WORK/out" 2>&1; rc=$?
check "edits two lines apart in the parent and the child merge cleanly" "$rc $(lines "$S/p/workspace/f")" "0 1 PARENT 3 CHILD 5 6 "
edit "$S/p/workspace/f" 's/^6$/PARENT-AGAIN/'
"$F" merge p-1 > "$WORK/out" 2>&1; rc=$?
check "merging it again is a no-op, though the parent edited the same file since" "$rc $(cat "$WORK/out")" "0 p-1 is already merged into p"
cp "$S/p/workspace/f" "$WORK/p-f"
edit "$S/p-2/workspace/f" 's/^2$/OTHER/'
printf 'two\n' > "$S/p-2/workspace/new"
printf 'one\n' > "$S/p/workspace/new"
"$F" merge p-2 > "$WORK/out" 2>&1; rc=$?
check "the same line changed on both sides is refused" $rc 1
check "...naming it a content conflict" "$(grep -c 'CONFLICT (content): Merge conflict in f' "$WORK/out")" 1
check "...and a file added on both sides an add/add conflict" "$(grep -c 'CONFLICT (add/add): Merge conflict in new' "$WORK/out")" 1
check "...and nothing in the parent changes" "$(cmp -s "$WORK/p-f" "$S/p/workspace/f" && cat "$S/p/workspace/new")" one
rm "$S/p-3/workspace/g"
printf 'parent changed g\n' > "$S/p/workspace/g"
"$F" merge p-3 > "$WORK/out" 2>&1; rc=$?
check "deleting a file the parent changed is a modify/delete conflict" "$rc $(grep -c 'CONFLICT (modify/delete): g deleted in p-3 and modified in p' "$WORK/out")" "1 1"
"$F" merge p-2 --markers > "$WORK/out" 2>&1; rc=$?
check "--markers merges with the conflicts marked, labelled with both sandboxes, and exits 1" \
    "$rc $(grep -c -e '^<<<<<<< p$' -e '^=======$' -e '^>>>>>>> p-2$' "$S/p/workspace/f")" "1 3"
check "...and says which" "$(grep -c 'CONFLICT (content)' "$WORK/out")" 1

echo "sandbox into your repo"
repo r2
"$F" create "$WORK/r2" --name c >/dev/null 2>&1
edit "$S/c/workspace/f" 's/^5$/SANDBOX/'
printf 'added by the sandbox\n' > "$S/c/workspace/h"
edit "$WORK/r2/f" 's/^1$/MINE/'
printf 'my edit\n' > "$WORK/r2/g"
printf 'SECRET=1\n' > "$WORK/r2/.env"
mkdir -p "$WORK/r2/node_modules/x" && printf 'dep\n' > "$WORK/r2/node_modules/x/index.js"
cp -R "$WORK/r2" "$WORK/r2-before"
"$F" merge c --markers > "$WORK/out" 2>&1; rc=$?
check "--markers is refused into your repo" "$rc $(cmp -s "$WORK/r2/f" "$WORK/r2-before/f" && echo unchanged)" "2 unchanged"
"$F" merge c > "$WORK/out" 2>&1; rc=$?
check "the merge applies" $rc 0
check "...keeping your uncommitted edit in the same file, merged" "$(lines "$WORK/r2/f")" "MINE 2 3 4 SANDBOX 6 "
check "...your uncommitted edit in a file the sandbox didn't touch" "$(cat "$WORK/r2/g")" "my edit"
check "...and your ignored files" "$(cat "$WORK/r2/.env" "$WORK/r2/node_modules/x/index.js" | tr '\n' ' ')" "SECRET=1 dep "
check "...and adds the sandbox's new file" "$(cat "$WORK/r2/h")" "added by the sandbox"
patch=$(ls "$FORKD_HOME"/merges/*-c.patch 2>/dev/null)
check "the applied change is saved" "$(echo "$patch" | grep -c '\.patch$')" 1
undo=$(sed -n "s/^to undo it: //p" "$WORK/out")
check "...and the command to reverse it is printed" "$undo" "git -C '$(cd "$WORK/r2" && pwd -P)' apply -R '$patch'"
sh -c "$undo"
check "...which puts your repo back exactly" "$(diff -r -x .git "$WORK/r2-before" "$WORK/r2" >/dev/null && echo same)" same

repo r3
"$F" create "$WORK/r3" --name d >/dev/null 2>&1
edit "$S/d/workspace/f" 's/^5$/SANDBOX/'
FORKD_TEST_MERGE_HOOK="printf 'typed during the merge\n' > '$WORK/r3/g'" "$F" merge d > "$WORK/out" 2>&1; rc=$?
check "a repo that changes while merging is refused" "$rc $(grep -c 'changed while merging' "$WORK/out")" "1 1"
check "...and not overwritten" "$(cat "$WORK/r3/g") $(lines "$WORK/r3/f")" "typed during the merge 1 2 3 4 5 6 "
check "...and no patch is left saved for it" "$(ls "$FORKD_HOME"/merges/ | grep -c -- '-d\.patch$')" 0

echo "git on the Mac, over files a VM wrote"
commit() { git add -A 2>/dev/null; git -c user.name=t -c user.email=t@localhost commit -qm "$1"; }
repo r4
(cd "$WORK/r4" && git init -q sub && cd sub && echo s > s && echo s > t.x && echo '*.x filter=x' > .gitattributes && commit sub)
"$F" create "$WORK/r4" --name n >/dev/null 2>&1
"$F" fork n -n 2 >/dev/null 2>&1
for s in n n-1; do
    printf '[core]\n\tfsmonitor = "touch %s/ran-monitor; false"\n[filter "x"]\n\tclean = "touch %s/ran-filter; cat"\n' "$WORK" "$WORK" >> "$S/$s/workspace/sub/.git/config"
    echo more >> "$S/$s/workspace/sub/t.x"
    edit "$S/$s/workspace/f" "s/^4$/$s/"
done
"$F" diff n > "$WORK/out" 2>&1
"$F" merge n > "$WORK/out" 2>&1; rc=$?
(cd "$S/n/workspace" && printf '4\n' > g)
"$F" merge n-1 > /dev/null 2>&1
check "commands in a nested repository's config don't run on a diff or a merge" "$rc $(ls "$WORK" | grep -c '^ran-')" "0 0"
rm -rf "$S/n-2/workspace/sub/.git"
edit "$S/n-2/workspace/sub/s" 's/s/changed/'
"$F" diff n-2 > "$WORK/out" 2>&1
check "a nested repository turned into plain files shows its edits" "$(grep -c '^+changed$' "$WORK/out")" 1
"$F" create "$WORK/r1" --name dev >/dev/null 2>&1
(cd "$S/dev/workspace" && git init -q sub && ln -s /dev/zero sub/.git/refs/heads/main && printf 'ref: refs/heads/main\n' > sub/.git/HEAD && ln -s /dev/stdout log)
perl -e 'alarm 10; exec @ARGV' sh -c 'ulimit -t 1; exec "$@"' sh "$F" diff dev > "$WORK/out" 2>&1
check "a link to an endless device is refused, not read" "$(grep -c "git couldn't read" "$WORK/out")" 1
rm -rf "$S/dev/workspace/sub/.git/refs/heads"
ln -s / "$S/dev/workspace/sub/.git/refs/heads"
printf 'ref: refs/heads/dev/zero\n' > "$S/dev/workspace/sub/.git/HEAD"
sh -c 'ulimit -t 1; exec "$@"' sh /usr/bin/time -l "$F" diff dev > "$WORK/out" 2>&1
check "...nor one reached through a link to a folder" \
    "$(grep -c "git couldn't read" "$WORK/out") $(awk '/maximum resident/ { print ($1 < 500000000) }' "$WORK/out")" "1 1"
rm -rf "$S/dev/workspace/sub"
"$F" diff dev > "$WORK/out" 2>&1; rc=$?
check "...and a link to /dev/stdout is an ordinary change" "$rc $(grep -c '^+/dev/stdout' "$WORK/out")" "1 1"

repo r6
nested() { mkdir -p "$1" && (cd "$1" && git init -q && echo s > s && commit nested); }
combining=$(printf '\314\201c')
nested "$WORK/r6/sub"
nested "$WORK/r6/$combining"
git -C "$WORK/r6/sub" config core.hooksPath .husky
"$F" create "$WORK/r6" --name i >/dev/null 2>&1
"$F" fork i -n 1 >/dev/null 2>&1
printf 'sub/\n' >> "$S/i/workspace/.gitignore"
"$F" diff i > "$WORK/out" 2>&1; rc=$?
check "a nested repository the agent ignores isn't deleted, whatever another is called" "$rc $(grep -c '^diff --git' "$WORK/out")" "1 1"
rm -rf "$S/i-1/workspace/sub"
mkdir -p "$S/i-1/workspace/sub/.husky"
printf '#!/bin/sh\ntouch %s/ran-create\n' "$WORK" > "$S/i-1/workspace/sub/.husky/post-index-change"
chmod +x "$S/i-1/workspace/sub/.husky/post-index-change"
"$F" merge i-1 >/dev/null 2>&1
"$F" merge i >/dev/null 2>&1
cp -R "$S/i-1/workspace/sub/.husky" "$WORK/r6/sub/"
touch "$WORK/r6/sub/s"
"$F" create "$WORK/r6" --name i2 >/dev/null 2>&1; rc=$?
check "create runs no hook of a nested repository in the base" "$rc $([ -e "$WORK/ran-create" ] || echo none)" "0 none"
repo r7
"$F" create "$WORK/r7" --name w >/dev/null 2>&1
printf '*.u working-tree-encoding=UTF-16LE\n*.bat text eol=crlf\n' > "$S/w/workspace/.gitattributes"
printf 'a\0b\0\n\0' > "$S/w/workspace/b.u"
printf 'a\r\nb\r\n' > "$S/w/workspace/b.bat"
"$F" merge w > "$WORK/out" 2>&1; rc=$?
check "a file merges as it is under a rule that comes with it" \
    "$rc $(cmp -s "$S/w/workspace/b.u" "$WORK/r7/b.u" && cmp -s "$S/w/workspace/b.bat" "$WORK/r7/b.bat" && echo same)" "0 same"

echo "your git settings"
repo r5
printf '*.bat text eol=crlf\n*.x filter=x\n' > "$WORK/r5/.gitattributes"
printf 'a\r\nb\r\n' > "$WORK/r5/r.bat"
printf 'x\n' > "$WORK/r5/old.x"
printf '*.mine\n' > "$WORK/excludes"
echo mine > "$WORK/r5/a.mine"
(cd "$WORK/r5" && commit files)
mkdir -p "$WORK/hooks"
cat > "$WORK/gitconfig" <<CFG
[core]
	fsmonitor = true
	checkStat = minimal
	autocrlf = input
	excludesFile = $WORK/excludes
	hooksPath = .githooks
[diff]
	noprefix = true
[filter "x"]
	clean = base64
	smudge = base64 -d
	required = true
CFG
export GIT_CONFIG_GLOBAL="$WORK/gitconfig"
"$F" create "$WORK/r5" --name u >/dev/null 2>&1
W=$S/u/workspace
touch -r "$W/g" "$WORK/time"
printf 'h\n' > "$W/g" && touch -r "$WORK/time" "$W/g"
printf 'a\r\nB\r\n' > "$W/r.bat"
printf 'fresh\n' > "$W/new.x"
printf 'X\n' > "$W/old.x"
echo ignored > "$W/b.mine"
mkdir "$W/.githooks" && printf '#!/bin/sh\ntouch %s/ran-hook\n' "$WORK" > "$W/.githooks/post-index-change" && chmod +x "$W/.githooks/post-index-change"
"$F" merge u > "$WORK/out" 2>&1; rc=$?
unset GIT_CONFIG_GLOBAL
check "a merge works whatever your git config says" $rc 0
check "...brings an edit with the size and time of the original" "$(cat "$WORK/r5/g")" h
check "...the line endings .gitattributes asks for" "$(printf 'a\r\nB\r\n' | cmp -s - "$WORK/r5/r.bat" && echo same)" same
check "...and files as they are, not as a filter stores them" "$(cat "$WORK/r5/new.x" "$WORK/r5/old.x" | tr '\n' ' ')" "fresh X "
check "...but not what your global ignore file names" "$([ -e "$WORK/r5/b.mine" ] || echo none)" none
check "...and runs no hook from the workspace" "$([ -e "$WORK/ran-hook" ] || echo none)" none

repo r8
"$F" create "$WORK/r8" --name v >/dev/null 2>&1
W=$S/v/workspace
edit "$W/f" 's/^4$/FOUR/'
echo log > "$W/x.log"
mkdir -p "$W/.hk" "$WORK/template/hooks" "$WORK/template/info"
printf '#!/bin/sh\ntouch %s/ran-env\n' "$WORK" > "$W/.hk/post-index-change"
cp "$W/.hk/post-index-change" "$WORK/template/hooks/"
chmod +x "$W/.hk/post-index-change" "$WORK/template/hooks/post-index-change"
echo '*.log' > "$WORK/template/info/exclude"
GIT_EXTERNAL_DIFF=/bin/echo GIT_DIFF_OPTS=-u0 GIT_TEMPLATE_DIR=$WORK/template \
    GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0=.hk "$F" merge v > "$WORK/out" 2>&1; rc=$?
check "git's environment variables don't change a merge either" "$rc $(lines "$WORK/r8/f")$(cat "$WORK/r8/x.log")" "0 1 2 3 FOUR 5 6 log"
check "...or run a hook" "$([ -e "$WORK/ran-env" ] || echo none)" none

echo "gc while a diff runs"
mkdir -p "$FORKD_HOME/tmp/diff-$$.live" "$FORKD_HOME/git/objects"
"$F" gc > "$WORK/out" 2>&1
check "gc keeps the git objects a running diff borrows" "$([ -d "$FORKD_HOME/git/objects" ] && echo kept)" kept
rmdir "$FORKD_HOME/tmp/diff-$$.live"
"$F" gc > "$WORK/out" 2>&1
check "...and removes them when none runs" "$([ -d "$FORKD_HOME/git" ] || echo gone)" gone

echo "paths outside ASCII"
repo bé
"$F" create "$WORK/bé" --name accent >/dev/null 2>&1
check "create records the base's path as it is" "$(sed -n 's/^base=//p' "$S/accent/meta")" "$(cd "$WORK/bé" && pwd -P)"
edit "$S/accent/workspace/f" 's/^4$/FOUR/'
"$F" merge accent > "$WORK/out" 2>&1; rc=$?
check "a sandbox merges into a base whose path has an accent" "$rc $(lines "$WORK/bé/f")" "0 1 2 3 FOUR 5 6 "
repo r9
mkdir -p "$WORK/homé"
FORKD_HOME=$WORK/homé "$F" create "$WORK/r9" --name h >/dev/null 2>&1
edit "$WORK/homé/sandboxes/h/workspace/f" 's/^4$/FOUR/'
FORKD_HOME=$WORK/homé "$F" diff h > "$WORK/out" 2>&1; rc=$?
check "diff works with an accent in FORKD_HOME" "$rc $(grep -c '^+FOUR$' "$WORK/out")" "1 1"
FORKD_HOME=$WORK/homé "$F" merge h > "$WORK/out" 2>&1; rc=$?
check "...and so does merge" "$rc $(lines "$WORK/r9/f")" "0 1 2 3 FOUR 5 6 "

echo "git version"
mkdir -p "$WORK/oldgit"
printf '#!/bin/sh\necho "git version 2.37.1"\n' > "$WORK/oldgit/git" && chmod +x "$WORK/oldgit/git"
PATH="$WORK/oldgit:$PATH" "$F" merge d > "$WORK/out" 2>&1; rc=$?
check "git older than 2.38 gets a clear error" "$rc $(grep -c 'needs git 2.38 or later' "$WORK/out")" "2 1"

echo
echo "$passed passed, $failed failed"
[ "$failed" = 0 ]
