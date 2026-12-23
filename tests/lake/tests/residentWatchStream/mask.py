#!/usr/bin/env python3
"""The watch log of residentWatchStream's `guard` case with what differs between runs of its scenario masked.

mask.py LOG DIR...

Prints LOG with each DIR replaced by `<case>`, the longest first, and the number of each field that a run's clock or
machine gives replaced by `"<field>"`: the times (`at`, `startAt`, `exitAt`, `requestAt`, `stopWaitMs`, `dropMs`,
`carryNs`), a stamp's device, inode and status-change time (`d`, `i`, `c`), and the walk's `lstat` count
(`walkLstats`, which the file system's entry types decide), and each `invocation` id replaced by `"<invocation>"`.
Every other byte stays as it is.
"""

import re
import sys

FIELDS = ("at", "startAt", "exitAt", "requestAt", "stopWaitMs", "dropMs", "carryNs", "d", "i", "c", "walkLstats")
NUMBER = re.compile(rb'"(' + b"|".join(f.encode() for f in FIELDS) + rb')":[0-9]+')
INVOCATION = re.compile(rb'"invocation":"[^"]*"')

log, dirs = sys.argv[1], sorted({d.encode() for d in sys.argv[2:]}, key=len, reverse=True)
with open(log, "rb") as f:
    text = f.read()
for d in dirs:
    text = text.replace(d, b"<case>")
text = NUMBER.sub(lambda m: b'"' + m.group(1) + b'":"<' + m.group(1) + b'>"', text)
text = INVOCATION.sub(b'"invocation":"<invocation>"', text)
sys.stdout.buffer.write(text)
