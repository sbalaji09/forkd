#!/bin/sh
# this script first downloads apline's current linux-virt package (version looked up in alpine's package index)
# it then unwraps the kernel, but reads the offset and length from the header with od instead of hard-coding the values
# pulls out three vsock modules and decompresses them
# then compiles init.c for Linux using Docker

set -eu
cd "$(dirname "$0")"

REPO=https://dl-cdn.alpinelinux.org/alpine/v3.24/main/aarch64
WORK=guest/work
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

for m in net/vmw_vsock/vsock net/vmw_vsock/vmw_vsock_virtio_transport_common net/vmw_vsock/vmw_vsock_virtio_transport \
         fs/fuse/fuse fs/fuse/virtiofs; do
    gunzip -c "$WORK"/pkg/lib/modules/*/kernel/$m.ko.gz > "$WORK/root/modules/$(basename $m).ko"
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

file guest/Image guest/initrd
