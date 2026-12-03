#!/usr/bin/env python3
"""Print symbols the overlay asked to turn off but which are still on.

Usage: still_on.py <installed_fragment> <resolved .config> [limit]
Empty output means the overlay fully landed.
"""
import re
import sys

FRAG, CFG = sys.argv[1], sys.argv[2]
LIMIT = int(sys.argv[3]) if len(sys.argv) > 3 else 12


def wanted(path):
    out = set()
    try:
        for line in open(path, encoding="utf-8", errors="replace"):
            m = re.match(r"^# (CONFIG_[A-Za-z0-9_]+) is not set$", line.strip())
            if m:
                out.add(m.group(1))
    except OSError:
        pass
    return out


def enabled(path):
    out = set()
    try:
        for line in open(path, encoding="utf-8", errors="replace"):
            m = re.match(r"^(CONFIG_[A-Za-z0-9_]+)=(.*)$", line.strip())
            if m and m.group(2) != "n":
                out.add(m.group(1))
    except OSError:
        pass
    return out


print(" ".join(sorted(wanted(FRAG) & enabled(CFG))[:LIMIT]))
