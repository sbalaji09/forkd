set -x
date; sysctl vm.swapusage
cp /tmp/claude-initrd/initrd-head guest/initrd && python3 bench/scale.py sweep bench/results/depsdio-2026-12-28/race-before /Users/siddharthbalaji/Documents/forkd/bench/results/scale-2026-12-18-real/recording/trajectory.json 32 40 48
cp /tmp/claude-initrd/initrd-new guest/initrd && python3 bench/scale.py sweep bench/results/depsdio-2026-12-28/race-after /Users/siddharthbalaji/Documents/forkd/bench/results/scale-2026-12-18-real/recording/trajectory.json 32 40 48
python3 bench/scale.py mcp-sweep bench/results/depsdio-2026-12-28/mcp-stagger60 /Users/siddharthbalaji/Documents/forkd/bench/results/scale-2026-12-18-real/recording/trajectory.json 48 64 --stagger 60
cmp guest/initrd /tmp/claude-initrd/initrd-new && echo "guest/initrd is the new build"
date
