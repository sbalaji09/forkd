#!/bin/sh
# this script first downloads alpine's linux-virt package (the pinned version, checked against its checksum)
# it then unwraps the kernel, but reads the offset and length from the header with od instead of hard-coding the values
# pulls out the kernel modules the guest needs, plus their dependencies, and writes the order to load them in
# then compiles init.c for Linux using Docker
# finally builds rootfs.img: a read-only disk with Debian + Node, npm, git, python, pytest (only when its pinned Dockerfile changes)

set -eu
cd "$(dirname "$0")"

REPO=https://dl-cdn.alpinelinux.org/alpine/v3.24/main/aarch64
WORK=guest/work
mkdir -p guest

# the kernel is pinned like the root disk; Alpine drops old builds from its index, so a fresh clone needs the pin
# bumped (version and checksum) once this one is gone
KERNEL_VERSION=6.18.67-r0
KERNEL_SHA256=868304f84c4a5d2203f9e4d0bbfebc0e1b6a0b9816f3e3e03b23483a173198b2
PKG=linux-virt-$KERNEL_VERSION.apk
if [ ! -f "guest/$PKG" ]; then
    if ! curl -fsSL -o "guest/$PKG.part" "$REPO/$PKG"; then
        rm -f "guest/$PKG.part"
        echo "build-guest: couldn't download $PKG (if Alpine dropped it, bump KERNEL_VERSION and KERNEL_SHA256)" >&2
        exit 1
    fi
    mv "guest/$PKG.part" "guest/$PKG"
fi
if [ "$(shasum -a 256 "guest/$PKG" | cut -d' ' -f1)" != "$KERNEL_SHA256" ]; then
    echo "build-guest: guest/$PKG doesn't match its pinned checksum" >&2
    exit 1
fi
rm -f $(ls guest/linux-virt-*.apk | grep -v "/$PKG$")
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

docker run --rm --platform linux/arm64 -v "$PWD":/src -w /src mirror.gcr.io/library/alpine@sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf \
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

# the root disk: Debian with the official Node build, so native npm packages built for glibc load. Pinned so a fresh
# clone builds the same root: the base image by digest, apt packages by snapshot date, Node by version and checksum.
# Its hash is guest/rootfs.key, which also names the guest in dependency image keys.
# EXTERNALLY-MANAGED makes pip refuse to install outside a venv, to protect a system that outlives the install; a
# sandbox's doesn't.
ROOTFS_DOCKERFILE=$(cat <<'DOCKERFILE'
FROM mirror.gcr.io/library/debian@sha256:e67eeead736ff7bbe258ef088bff683635c561b1fcfefad0806c1df4ab49ce0e
RUN rm -f /etc/apt/sources.list.d/debian.sources \
 && echo 'deb [check-valid-until=no] http://snapshot.debian.org/archive/debian/20261211T000000Z bookworm main' > /etc/apt/sources.list \
 && echo 'deb [check-valid-until=no] http://snapshot.debian.org/archive/debian-security/20261211T000000Z bookworm-security main' >> /etc/apt/sources.list \
 && apt-get update -qq \
 && apt-get install -y -qq --no-install-recommends bash coreutils curl git python3 python3-pip python3-venv python3-pytest python-is-python3 make ca-certificates e2fsprogs xz-utils procps wget unzip less netcat-openbsd file iproute2 >/dev/null \
 && rm -rf /var/lib/apt/lists/*
RUN curl -fsSLo /tmp/node.tar.xz https://nodejs.org/dist/v24.24.0/node-v24.24.0-linux-arm64.tar.xz \
 && echo '1d72b6c0f94bed300f455af7a57c373b1b899cf6768c51176b336a200db5de31  /tmp/node.tar.xz' | sha256sum -c - >/dev/null \
 && tar -xJf /tmp/node.tar.xz -C /usr/local --strip-components=1 --no-same-owner \
 && rm /tmp/node.tar.xz
RUN rm /usr/lib/python3.11/EXTERNALLY-MANAGED
RUN mkdir -p /workspace && printf '[safe]\n\tdirectory = *\n' > /etc/gitconfig
DOCKERFILE
)
ROOTFS_KEY=$(printf '%s' "$ROOTFS_DOCKERFILE" | shasum -a 256 | cut -c1-16)
if [ -f guest/rootfs.img ] && [ "$(cat guest/rootfs.key 2>/dev/null)" = "$ROOTFS_KEY" ]; then
    echo "build-guest: rootfs.img is up to date (delete it to force a rebuild)" >&2
else
    echo "build-guest: building rootfs.img (Debian bookworm, Node 24.24.0), key $ROOTFS_KEY" >&2
    printf '%s\n' "$ROOTFS_DOCKERFILE" | docker build -q --platform linux/arm64 -t "forkd-guest-root:$ROOTFS_KEY" - >/dev/null
    rm -f guest/rootfs.key
    ./image-from-docker.sh "forkd-guest-root:$ROOTFS_KEY" guest/rootfs.img 2048
    echo "$ROOTFS_KEY" > guest/rootfs.key
    rm -f guest/rootfs.packages
fi

# the empty ext4 image each sandbox's root upper is cloned from (init/init.c, switch_to_sandbox_root); sparse, so a
# clone costs nothing until the guest writes to it
if [ ! -f guest/root-upper.img ]; then
    docker run --rm --platform linux/arm64 -v "$PWD":/src -w /src mirror.gcr.io/library/alpine@sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf \
        sh -c 'apk add -q e2fsprogs && mke2fs -q -t ext4 -L forkd-root guest/root-upper.img.part 4G'
    chmod 0444 guest/root-upper.img.part
    mv guest/root-upper.img.part guest/root-upper.img
fi

file guest/Image guest/initrd guest/rootfs.img guest/root-upper.img
