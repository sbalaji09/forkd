#!/bin/sh
# A repo whose node_modules was installed on the Mac (macOS builds of native packages) still gets a working native
# package in a sandbox, because the dependency image is installed from package-lock.json inside the guest. And a repo
# with node_modules but no package-lock.json is refused rather than copied.
# Needs ./forkd built, guest/, npm on the Mac, and the npm registry reachable from the Mac and from the image build.
set -u
cd "$(dirname "$0")/../.."
F=$PWD/forkd
WORK=$(mktemp -d /tmp/forkd-native.XXXXXX)
export FORKD_HOME=$WORK/home
trap 'rm -rf "$WORK"' EXIT
passed=0 failed=0
check() { if [ "$2" = "$3" ]; then echo "ok    $1"; passed=$((passed + 1)); else echo "FAIL  $1 (got '$2', want '$3')"; failed=$((failed + 1)); fi; }

R=$WORK/repo
mkdir -p "$R"
printf '{"name":"native-test","version":"1.0.0","dependencies":{"esbuild":"^0.25.0"}}\n' > "$R/package.json"
printf 'node_modules/\n' > "$R/.gitignore"
(cd "$R" && npm install -q --no-audit --no-fund >/dev/null)
check "the Mac's node_modules has esbuild's macOS binary" "$(ls "$R/node_modules/@esbuild")" darwin-arm64

"$F" create "$R" --name s >/dev/null 2>"$WORK/create.err" && rc=0 || rc=1
check "create builds the dependency image" $rc 0
[ $rc = 0 ] || cat "$WORK/create.err"
check "the sandbox's node_modules has esbuild's Linux binary" "$("$F" run s -- ls /workspace/node_modules/@esbuild)" linux-arm64
check "esbuild runs in the sandbox" \
    "$("$F" run s -- node -e "process.chdir('/workspace'); console.log(require('esbuild').transformSync('let x: number = 1', { loader: 'ts' }).code.trim())")" \
    "let x = 1;"
check "the Mac's node_modules is untouched" "$(ls "$R/node_modules/@esbuild")" darwin-arm64

echo "repos forkd won't copy node_modules from"
U=$WORK/unlocked
mkdir -p "$U/node_modules/x"
"$F" create "$U" --name u >/dev/null 2>"$WORK/u.err" && rc=0 || rc=$?
check "node_modules without package-lock.json is refused" "$rc:$(grep -c 'no package-lock.json' "$WORK/u.err")" 2:1
touch "$U/yarn.lock"
"$F" create "$U" --name u >/dev/null 2>"$WORK/u.err" && rc=0 || rc=$?
check "...and with a yarn.lock it says yarn isn't supported" "$rc:$(grep -c "yarn.lock and pnpm-lock.yaml aren't supported" "$WORK/u.err")" 2:1

echo
echo "$passed passed, $failed failed"
[ "$failed" = 0 ]
