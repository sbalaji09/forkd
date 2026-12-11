#!/usr/bin/env python3
"""Byte-scans files and directories for secrets. Prints only counts, never the needle.
usage: scan.py NEEDLEFILE PATH...   (NEEDLEFILE holds the exact bytes to look for; a trailing newline is stripped)
Exit status 0 when the needle appears nowhere, 1 when it does, 2 on a usage error."""
import os, sys

if len(sys.argv) < 3:
    sys.exit(2)
needle = open(sys.argv[1], "rb").read().rstrip(b"\n")
if len(needle) < 16:
    sys.exit(2)
found = 0
files = 0
for root in sys.argv[2:]:
    paths = [root]
    if os.path.isdir(root):
        paths = [os.path.join(d, f) for d, _, fs in os.walk(root) for f in fs]
    for path in paths:
        if os.path.islink(path) or not os.path.isfile(path):
            continue
        files += 1
        tail = b""
        with open(path, "rb") as f:
            while chunk := f.read(8 << 20):
                data = tail + chunk
                found += data.count(needle)
                tail = data[-(len(needle) - 1):]
print(f"scanned {files} files, {found} occurrences")
sys.exit(1 if found else 0)
