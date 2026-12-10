#!/bin/sh
# usage: aptcache.sh start|stop|stats
# The apt cache container (bench/harbor/aptcache) on 127.0.0.1:3142 only, found by name, cache kept in a volume.
# stats prints cumulative counts from acng's log: fetched from upstream (miss), delivered to clients, and hits (the difference).
set -eu
NAME=${APTCACHE_NAME:-forkd-aptcache}
HERE=$(cd "$(dirname "$0")" && pwd)
case ${1:-} in
  start)
    docker image inspect forkd-aptcache >/dev/null 2>&1 || docker build -q -t forkd-aptcache "$HERE/aptcache" >/dev/null
    if [ "$(docker inspect -f '{{.State.Running}}' "$NAME" 2>/dev/null)" != true ]; then
      docker rm -f "$NAME" >/dev/null 2>&1 || true
      docker run -d --name "$NAME" -p 127.0.0.1:3142:3142 -v "$NAME:/var/cache/apt-cacher-ng" forkd-aptcache >/dev/null
    fi
    ;;
  stop) docker rm -f "$NAME" >/dev/null ;;
  stats)
    docker exec "$NAME" cat /var/log/apt-cacher-ng/apt-cacher.log 2>/dev/null |
      awk -F'|' '$2 == "I" { miss++ } $2 == "O" { out++ } END { printf "miss=%d delivered=%d hit=%d\n", miss, out, out - miss }'
    ;;
  *) echo "usage: $0 start|stop|stats" >&2; exit 2 ;;
esac
