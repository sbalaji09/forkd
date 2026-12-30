#!/bin/sh
# forkd race starts git with a pipe for its output while another thread may be starting a racer's agent. The agent must
# not inherit the pipe, or git's reader waits for that agent to end and one racer's grade hangs on another's agent.
# An interposer in the race process orders the two instead of leaving it to timing: racer 1's `git write-tree` (its pipe
# is open) waits until racer 2's agent has been spawned, and that spawn waits for the pipe.
# usage: tests/race/spawn.sh   (needs ./forkd built and guest/)
set -u
cd "$(dirname "$0")/../.."
F=$PWD/forkd
WORK=$(mktemp -d /tmp/forkd-spawn.XXXXXX)
export FORKD_HOME=$WORK/home
mkdir -p "$FORKD_HOME"
cat > "$WORK/order.c" <<'C'
#include <fcntl.h>
#include <spawn.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static atomic_int started, piped, spawned;

// Only the race process, or forkd create's own git calls would wait for an agent that never comes. The race is
// started as forkd-core for that: in forkd, this would run and the dylib would never reach forkd-core.
__attribute__((constructor)) static void noChildren(void) { unsetenv("DYLD_INSERT_LIBRARIES"); }

// bounded, so a forkd that stops spawning either command fails the test and can't hang it
static void await(atomic_int *flag) {
    for (int i = 0; i < 3000 && !*flag; i++) usleep(10000);
}

static int orderedSpawn(pid_t *pid, const char *path, const posix_spawn_file_actions_t *actions,
                        const posix_spawnattr_t *attr, char *const argv[], char *const envp[]) {
    int run = argv[1] && argv[2] && !strcmp(argv[1], "run"), agent = run && !strcmp(argv[2], "race-2");
    if (run && !strcmp(argv[2], "race-1")) started = 1;
    if (agent) await(&piped);
    int rc = posix_spawn(pid, path, actions, attr, argv, envp);
    if (agent) spawned = 1;
    return rc;
}

static int orderedSpawnp(pid_t *pid, const char *file, const posix_spawn_file_actions_t *actions,
                         const posix_spawnattr_t *attr, char *const argv[], char *const envp[]) {
    static atomic_int seen;
    // race also reads its starting point with git, before any agent
    int tree = 0;
    for (int i = 1; argv[i]; i++) tree |= !strcmp(argv[i], "write-tree");
    if (started && tree && !atomic_exchange(&seen, 1)) {
        piped = 1;
        await(&spawned);
        if (spawned) close(open(getenv("OVERLAP"), O_WRONLY | O_CREAT, 0644));
    }
    return posix_spawnp(pid, file, actions, attr, argv, envp);
}

__attribute__((used, section("__DATA,__interpose"))) static const void *interpose[][2] = {
    { (const void *)orderedSpawn, (const void *)posix_spawn },
    { (const void *)orderedSpawnp, (const void *)posix_spawnp },
};
C
clang -dynamiclib -Wall "$WORK/order.c" -o "$WORK/order.dylib" || exit 1
"$F" daemon --pool 2 > "$WORK/daemon.log" 2>&1 &
DAEMON=$!
trap 'kill $DAEMON 2>/dev/null; rm -rf "$WORK"' EXIT
for _ in $(seq 1 100); do grep -q "warm VM ready" "$WORK/daemon.log" && break; sleep 0.1; done
passed=0 failed=0
check() { if [ "$2" = "$3" ]; then echo "ok    $1"; passed=$((passed + 1)); else echo "FAIL  $1 (got '$2', want '$3')"; failed=$((failed + 1)); fi; }

B=$WORK/base
mkdir -p "$B"
echo base > "$B/file"
(cd "$B" && git init -q && git add -A && git -c user.name=t -c user.email=t@localhost commit -qm base)

echo "an agent spawned while another racer's git pipe is open"
OVERLAP=$WORK/overlap DYLD_INSERT_LIBRARIES=$WORK/order.dylib ./forkd-core race "$B" -n 2 --jobs 2 \
    --agent '[ $FORKD_RACE_INDEX = 1 ] || sleep 10' --test true > "$WORK/out" 2>&1
line() { grep -n "^$1" "$WORK/out" | cut -d: -f1; }
check "the agent was spawned while the pipe was open" "$([ -e "$WORK/overlap" ] && echo yes)" yes
check "the first racer's test ends before that agent does" "$([ "$(line 'race-1: test passed')" -lt "$(line 'race-2: agent done')" ] && echo yes)" yes
[ "$failed" = 0 ] || cat "$WORK/out"

echo
echo "$passed passed, $failed failed"
[ "$failed" = 0 ]
