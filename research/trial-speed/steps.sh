#!/bin/bash
# Verifier-shaped workload, split by what each step waits on. Prints "<step> <ms>".
ms() { date +%s%3N; }
step() { local name=$1; shift; local s=$(ms); "$@" >/dev/null 2>&1 || echo "FAILED $name"; echo "$name $(( $(ms) - s ))"; }
step net_apt_update apt-get update
step net_apt_download apt-get install -y --download-only curl
step disk_apt_unpack apt-get install -y curl
step disk_fsync_200 dd if=/dev/zero of=/tmp/probe bs=4k count=200 oflag=dsync
step cpu_sha_300mb sh -c 'head -c 300000000 /dev/zero | sha256sum'
step net_uv_install sh -c 'curl -LsSf https://astral.sh/uv/0.9.5/install.sh | sh'
. "$HOME/.local/bin/env"
step net_uv_python uv python install 3.13
step mixed_uvx_pytest uvx -p 3.13 -w pytest==8.4.1 -w pytest-json-ctrf==0.3.5 pytest --version
