set -x
D=bench/results/depsdio-2026-12-28
for v in b0-u0 b1-u0 b0-u1 b1-u1; do cp /tmp/claude-initrd/initrd-$v guest/initrd && python3 bench/depsmem.py $D/$v.json 3; done
cp /tmp/claude-initrd/initrd-head guest/initrd
