#!/bin/sh
# converts a local Docker image into an ext4 disk image forkd can boot: forkd create <base> --image <out.img>
# the image's ENV and WORKDIR don't survive docker export, so they're saved inside as /etc/forkd/env and /etc/forkd/workdir
# usage: image-from-docker.sh <docker-image> <out.img> [size-MB, default 10240]

set -eu
cd "$(dirname "$0")"
[ $# -ge 2 ] || { echo "usage: $0 <docker-image> <out.img> [size-MB]" >&2; exit 2; }
IMAGE=$1
OUT=$2
SIZE=${3:-10240}
case $OUT in /*) ;; *) OUT=$PWD/$OUT ;; esac

ENV_FILE=$(mktemp)
CONTAINER=$(docker create --pull never --platform linux/arm64 "$IMAGE" true)
trap 'docker rm -f "$CONTAINER" >/dev/null 2>&1; rm -f "$ENV_FILE" "$OUT.part"' EXIT
docker image inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$IMAGE" > "$ENV_FILE"
WORKDIR=$(docker image inspect --format '{{.Config.WorkingDir}}' "$IMAGE")

rm -f "$OUT.part"
docker export "$CONTAINER" | docker run --rm -i --platform linux/arm64 \
    -v "$(dirname "$OUT")":/out -v "$ENV_FILE":/env.txt:ro \
    -e WORKDIR="$WORKDIR" -e PART="/out/$(basename "$OUT").part" -e SIZE="$SIZE" \
    mirror.gcr.io/library/alpine@sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf sh -eu -c '
apk add -q e2fsprogs
mkdir /rootfs
tar -xf - -C /rootfs
mkdir -p /rootfs/etc/forkd /rootfs/workspace
grep . /env.txt > /rootfs/etc/forkd/env || true
[ -z "$WORKDIR" ] || echo "$WORKDIR" > /rootfs/etc/forkd/workdir
mke2fs -q -t ext4 -L forkd-root -d /rootfs "$PART" "${SIZE}M"
'
mv "$OUT.part" "$OUT"
echo "image-from-docker: $OUT is $(du -h "$OUT" | cut -f1) on disk, $(ls -l "$OUT" | awk '{print $5}') bytes apparent" >&2
