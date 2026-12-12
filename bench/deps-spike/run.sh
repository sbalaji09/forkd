#!/bin/sh
# Reproduces the dependency-image spike in PERF.md (2026-12-11). Needs Docker, ./guest built, and the benchmark repo
# from `make bench` at /tmp/forkd-bench/repo. Everything goes into $OUT (default /tmp/forkd-deps-spike).
# usage: bench/deps-spike/run.sh [rounds]
set -eu
cd "$(dirname "$0")/../.."
R=$PWD
OUT=${OUT:-/tmp/forkd-deps-spike}
ROUNDS=${1:-6}
REPO=/tmp/forkd-bench/repo
mkdir -p "$OUT/bin/guest"
export FORKD_HOME=$OUT/home

# images: node_modules read-only, an empty upper; timed mke2fs
docker run --rm -v "$REPO":/r:ro -v "$OUT":/out alpine:3.24 sh -c '
apk add -q e2fsprogs >/dev/null
time mke2fs -q -F -t ext4 -O ^has_journal -L nm -d /r/node_modules /out/nm.img 640M
mke2fs -q -F -t ext4 -L up /out/upper0.img 256M'

# initrd: guest/initrd plus loop and USB storage modules from the kernel package matching guest/Image
cp guest/initrd "$OUT/initrd.orig"
ln -sf "$R/guest/Image" "$OUT/bin/guest/Image"
ln -sf "$R/guest/rootfs.img" "$OUT/bin/guest/rootfs.img"
docker run --rm -v "$OUT":/s alpine:3.24 sh -c '
set -e; apk fetch -q -o /tmp linux-virt >/dev/null; mkdir /k; tar -xzf /tmp/linux-virt-*.apk -C /k 2>/dev/null
mkdir /x; cd /x; gunzip -c /s/initrd.orig | cpio -idm 2>/dev/null
M=$(echo /k/lib/modules/*)/kernel/drivers
for m in usb/common/usb-common usb/core/usbcore usb/host/xhci-hcd usb/host/xhci-pci scsi/scsi_common scsi/scsi_mod scsi/sd_mod usb/storage/usb-storage block/loop; do
  n=$(basename $m); gunzip -c $M/$m.ko.gz > modules/$n.ko; echo $n >> modules/order; done
find . | cpio -o -H newc 2>/dev/null | gzip > /s/bin/guest/initrd'

# forkd with FORKD_SPIKE_DISKS (extra virtio-blk disks, path:ro|rw,...) and FORKD_SPIKE_USB (hot-plug an image)
git show abd947c:forkd.m > "$OUT/forkd.m"
patch -s "$OUT/forkd.m" bench/deps-spike/forkd-spike.patch
clang -O2 -Wall forkd.c run.c -o "$OUT/bin/forkd"
clang -fobjc-arc -Wall -I. -framework Foundation -framework Virtualization -framework Network -framework Security "$OUT/forkd.m" run.c -o "$OUT/bin/forkd-core"
codesign -s - --entitlements forkd.entitlements -f "$OUT/bin/forkd-core" 2>/dev/null
F=$OUT/bin/forkd

mkdir -p "$OUT/src/node_modules"
(cd "$REPO" && cp -R app package.json package-lock.json .gitignore "$OUT/src/")
"$F" create "$OUT/src" --name lean >/dev/null
"$F" create "$REPO" --name full >/dev/null
W=$FORKD_HOME/sandboxes/lean/workspace
mkdir -p "$W/.spike"
cp -c "$OUT/nm.img" "$W/.spike/nm.img"

REQ='node -e "require(\"next\");require(\"react-dom\");require(\"typescript\")"'
OVL='mkdir -p /mnt/up/upper /mnt/up/work; mount -t overlay overlay -o lowerdir=$LOWER,upperdir=/mnt/up/upper,workdir=/mnt/up/work /workspace/node_modules'
T='s=$(date +%s%N)'
E='e=$(date +%s%N); echo $(( (e-s)/1000000 ))'
BLK="$T; mkdir -p /mnt/nm /mnt/up; mount -o ro /dev/vdb /mnt/nm; mount /dev/vdc /mnt/up; LOWER=/mnt/nm; $OVL; cd /workspace && $REQ; $E"
VFS="$T; mkdir -p /mnt/up; mount /dev/vdb /mnt/up; LOWER=/workspace/node_modules; $OVL; cd /workspace && $REQ; $E"
LOOP="$T; mkdir -p /mnt/nm /mnt/up; mount -o loop,ro /workspace/.spike/nm.img /mnt/nm; mount -o loop /workspace/.spike/up.img /mnt/up; LOWER=/mnt/nm; $OVL; cd /workspace && $REQ; $E"
PLAIN="$T; cd /workspace && $REQ; $E"

echo "first command, ms in the guest including mounts ($ROUNDS rounds, rotated)"
r=0
while [ $r -lt "$ROUNDS" ]; do
    for v in $(echo "blk vfs loop plain" | awk -v r=$r '{for (i = 0; i < NF; i++) printf "%s ", $((i + r) % NF + 1)}'); do
        cp -c "$OUT/upper0.img" "$OUT/up.img"
        cp -c "$OUT/upper0.img" "$W/.spike/up.img"
        case $v in
            blk) echo "image on virtio-blk: $(FORKD_SPIKE_DISKS="$OUT/nm.img:ro,$OUT/up.img:rw" "$F" run lean -- sh -c "$BLK")" ;;
            vfs) echo "overlay on virtio-fs lower: $(FORKD_SPIKE_DISKS="$OUT/up.img:rw" "$F" run full -- sh -c "$VFS")" ;;
            loop) echo "image loop-mounted from virtio-fs: $("$F" run lean -- sh -c "$LOOP")" ;;
            plain) echo "virtio-fs workspace: $("$F" run full -- sh -c "$PLAIN")" ;;
        esac
    done
    r=$((r + 1))
done

echo "USB hot-plug of the image 1 s after boot (usb_storage.delay_use=0)"
FORKD_SPIKE_USB=$OUT/nm.img FORKD_SPIKE_USB_DELAY=1 "$F" run lean -- sh -c '
echo 0 > /sys/module/usb_storage/parameters/delay_use
while [ ! -b /dev/sda ]; do sleep 0.001; done; read up _ < /proc/uptime; echo "guest uptime at /dev/sda: $up s"'
