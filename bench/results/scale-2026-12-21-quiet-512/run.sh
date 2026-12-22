set -x
date; sysctl vm.swapusage; ps -axo rss,comm | sort -rn | head -25
python3 bench/scale.py sweep bench/results/scale-2026-12-21-quiet-512/sweep bench/results/scale-2026-12-18-real/recording/trajectory.json 32 40 48
for j in 3 5 10; do python3 bench/scale.py sweep bench/results/scale-2026-12-21-quiet-512/tj$j bench/results/scale-2026-12-18-real/recording/trajectory.json 48 --race-args "--test-jobs $j"; done
date
