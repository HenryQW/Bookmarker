#!/usr/bin/env python3
"""Choose Latest using published, stable release tags from standard input."""
import re
import sys

pattern = re.compile(r"^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$")
tag = sys.argv[1]
if not pattern.fullmatch(tag):
    raise SystemExit("Invalid release tag")
current = tuple(map(int, tag.split('.')))
published = [tuple(map(int, line.strip().split('.'))) for line in sys.stdin if pattern.fullmatch(line.strip())]
print('false' if any(version > current for version in published) else 'true')
