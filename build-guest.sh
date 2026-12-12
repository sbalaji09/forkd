#!/bin/sh
# this script first downloads apline's current linux-virt package (version looked up in alpine's package index)
# it then unwraps the kernel, but reads the offset and length from the header with od instead of hard-coding the values
# pulls out the kernel modules the guest needs, plus their dependencies, and writes the order to load them in
# then compiles init.c for Linux using Docker
# finally builds rootfs.img: a read-only disk with alpine + node, npm, git, python (only when the package list changes)

set -eu
cd "$(dirname "$0")"

REPO=https://dl-cdn.alpinelinux.org/alpine/v3.24/main/aarch64
WORK=guest/work
ROOTFS_PACKAGES="alpine-baselayout busybox busybox-binsh bash coreutils curl git nodejs npm python3 py3-pip make ca-certificates e2fsprogs"
mkdir -p guest

VERSION=${KERNEL_VERSION:-$(curl -fsSL "$REPO/APKINDEX.tar.gz" | tar -xzOf - APKINDEX 2>/dev/null \
    | awk '/^P:linux-virt$/ { found = 1 } found && /^V:/ { print substr($0, 3); exit }')}

if [ -n "$VERSION" ]; then
    PKG=linux-virt-$VERSION.apk
else
    CACHED=$(ls guest/linux-virt-*.apk 2>/dev/null | tail -1)
    if [ -z "$CACHED" ]; then
        echo "build-guest: can't reach Alpine to look up the kernel version, and no kernel package is cached" >&2
        exit 1
    fi
    PKG=$(basename "$CACHED")
    echo "build-guest: offline, using cached $PKG" >&2
fi

if [ ! -f "guest/$PKG" ]; then
    if ! curl -fsSL -o "guest/$PKG.part" "$REPO/$PKG"; then
        rm -f "guest/$PKG.part"
        echo "build-guest: couldn't download $PKG" >&2
        exit 1
    fi
    rm -f guest/linux-virt-*.apk
    mv "guest/$PKG.part" "guest/$PKG"
fi
echo "build-guest: kernel package $PKG" >&2

rm -rf "$WORK"
mkdir -p "$WORK/pkg" "$WORK/root/dev" "$WORK/root/proc" "$WORK/root/bin" "$WORK/root/workspace" "$WORK/root/modules"
tar -xzf "guest/$PKG" -C "$WORK/pkg" 2>/dev/null || true

ZBOOT=$WORK/pkg/boot/vmlinuz-virt
OFFSET=$(od -An -tu4 -j8 -N4 "$ZBOOT" | tr -d ' ')
LENGTH=$(od -An -tu4 -j12 -N4 "$ZBOOT" | tr -d ' ')
tail -c +$((OFFSET + 1)) "$ZBOOT" | head -c "$LENGTH" | gunzip > guest/Image

MODDIR=$(echo "$WORK"/pkg/lib/modules/*)
# a module only loads into the kernel build it came from, so Image and initrd must come from this one package
if ! strings guest/Image | grep -q "^Linux version $(basename "$MODDIR") "; then
    echo "build-guest: guest/Image is not kernel $(basename "$MODDIR") from $PKG" >&2
    exit 1
fi
echo "$PKG" > guest/kernel.package
: > "$WORK/root/modules/order"
for m in net/vmw_vsock/vmw_vsock_virtio_transport fs/fuse/virtiofs drivers/block/virtio_blk fs/ext4/ext4 fs/overlayfs/overlay drivers/char/hw_random/virtio-rng drivers/block/loop; do
    deps=$(awk -v want="kernel/$m.ko.gz:" '$1 == want { for (i = NF; i > 1; i--) print $i }' "$MODDIR/modules.dep")
    for dep in $deps "kernel/$m.ko.gz"; do
        name=$(basename "$dep" .ko.gz)
        grep -qx "$name" "$WORK/root/modules/order" && continue
        gunzip -c "$MODDIR/$dep" > "$WORK/root/modules/$name.ko"
        echo "$name" >> "$WORK/root/modules/order"
    done
done

docker run --rm --platform linux/arm64 -v "$PWD":/src -w /src alpine:3.24 \
    sh -c 'apk add -q build-base linux-headers busybox-static && gcc -static -O2 -Wall -o guest/work/root/init init/init.c \
           && cp /bin/busybox.static guest/work/root/bin/busybox \
           && for a in $(/bin/busybox.static --list); do [ "$a" = busybox ] || ln -s busybox "guest/work/root/bin/$a"; done \
           && rm -rf guest/sysroot && mkdir -p guest/sysroot && cp -r /usr/include guest/sysroot/'

cat > compile_commands.json <<EOF
[
  { "directory": "$PWD", "file": "init/init.c",
    "arguments": ["clang", "--target=aarch64-linux-musl", "-nostdinc", "-isystem", "$PWD/guest/sysroot/include", "-c", "init/init.c"] },
  { "directory": "$PWD", "file": "forkd.m",
    "arguments": ["clang", "-fobjc-arc", "-c", "forkd.m"] }
]
EOF

(cd "$WORK/root" && find . | cpio -o -H newc 2>/dev/null) | gzip > guest/initrd

if [ -f guest/rootfs.img ] && [ "$(cat guest/rootfs.packages 2>/dev/null)" = "$ROOTFS_PACKAGES" ]; then
    echo "build-guest: rootfs.img is up to date (delete it to force a rebuild)" >&2
else
    echo "build-guest: building rootfs.img with: $ROOTFS_PACKAGES" >&2
    docker run --rm -i --platform linux/arm64 -v "$PWD":/src -w /src -e PACKAGES="$ROOTFS_PACKAGES" alpine:3.24 sh -eu <<'INSIDE'
apk add -q e2fsprogs
mkdir -p /rootfs/etc/apk
cp -r /etc/apk/keys /rootfs/etc/apk/
cp /etc/apk/repositories /rootfs/etc/apk/
apk add -q --root /rootfs --initdb $PACKAGES
mkdir -p /rootfs/workspace
printf '[safe]\n\tdirectory = *\n' > /rootfs/etc/gitconfig
size=$(( $(du -sm /rootfs | cut -f1) * 12 / 10 + 64 ))
rm -f guest/rootfs.img.part
mke2fs -q -t ext4 -O ^has_journal -L forkd-root -d /rootfs guest/rootfs.img.part "${size}M"
mv guest/rootfs.img.part guest/rootfs.img
INSIDE
    echo "$ROOTFS_PACKAGES" > guest/rootfs.packages
fi

file guest/Image guest/initrd guest/rootfs.img
