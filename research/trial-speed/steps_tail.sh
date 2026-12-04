#!/bin/bash
s=$(date +%s%3N)
apt-get -o Debug::Acquire::http=true update 2>&1 | while IFS= read -r l; do printf '%s %s\n' "$(date +%s%3N)" "$l"; done > /workspace/apt-debug.log
echo "net_apt_update $(( $(date +%s%3N) - s ))"
