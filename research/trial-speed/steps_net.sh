#!/bin/bash
apt-get update >/dev/null 2>&1; apt-get install -y curl >/dev/null 2>&1
ms() { date +%s%3N; }
s=$(ms); for i in $(seq 20); do curl -so /dev/null https://pypi.org/simple/pytest/; done; echo "https_20_fresh $(( $(ms) - s ))"
curl -so /dev/null -w 'connect_ms %{time_connect}\ntls_ms %{time_appconnect}\nfirstbyte_ms %{time_starttransfer}\n' https://pypi.org/simple/pytest/ | awk '{printf "%s %d\n", $1, $2*1000}'
s=$(ms); curl -so /dev/null https://files.pythonhosted.org/packages/source/n/numpy/numpy-2.3.3.tar.gz; echo "https_numpy_20mb $(( $(ms) - s ))"
