set -x
date; sysctl vm.swapusage
build() { clang -fobjc-arc -Wall $1 -framework Foundation -framework Virtualization -framework Network -framework Security forkd.m run.c -o forkd-core && codesign -s - --entitlements forkd.entitlements -f forkd-core; }
(cd /tmp/forkd-before && python3 bench/scale.py mcp-sweep /Users/siddharthbalaji/Documents/forkd/bench/results/idle-2026-12-22/mcp-before /Users/siddharthbalaji/Documents/forkd/bench/results/scale-2026-12-18-real/recording/trajectory.json 32 48 64)
build -DQUIET_IDLE_SECONDS=1 && python3 bench/scale.py mcp-sweep bench/results/idle-2026-12-22/mcp-quiet1 /Users/siddharthbalaji/Documents/forkd/bench/results/scale-2026-12-18-real/recording/trajectory.json 48
build -DQUIET_IDLE_SECONDS=10 && python3 bench/scale.py mcp-sweep bench/results/idle-2026-12-22/mcp-quiet10 /Users/siddharthbalaji/Documents/forkd/bench/results/scale-2026-12-18-real/recording/trajectory.json 48
make -B forkd-core && python3 bench/scale.py mcp-sweep bench/results/idle-2026-12-22/mcp-after /Users/siddharthbalaji/Documents/forkd/bench/results/scale-2026-12-18-real/recording/trajectory.json 32 48 64
python3 bench/scale.py sweep bench/results/idle-2026-12-22/race-after /Users/siddharthbalaji/Documents/forkd/bench/results/scale-2026-12-18-real/recording/trajectory.json 32
date
