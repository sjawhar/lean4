#!/usr/bin/env python3
"""The store's write rule for `tci/`, observed from outside Lake with inotify (Linux).

  watch.py run LOG DIR...   records every create, write, close-after-write and rename-into event of each DIR (which must
                            exist) to LOG, one `<dir> <name> <event>` line each, until SIGTERM
  watch.py judge LOG        exit 0 when no file at a final name (a pointer or hash record `<64 hex>.json`, a blob
                            `<64 hex>`) was written in place, and at least one blob and one pointer were renamed into
                            place; else prints each fault (or UNKNOWN when the log shows no save) and exits 1

A file renamed into place shows only as `moved_to` at its final name; a write in place shows `modify` or
`close_write` there. Temporary names (`….tmp`) and the save's marker (`<key>.writing`) are not final names.
"""
import ctypes
import os
import re
import select
import signal
import struct
import sys

IN_MODIFY, IN_CLOSE_WRITE, IN_MOVED_TO, IN_CREATE = 0x2, 0x8, 0x80, 0x100
NAMES = {IN_MODIFY: "modify", IN_CLOSE_WRITE: "close_write", IN_MOVED_TO: "moved_to", IN_CREATE: "create"}
FINAL = re.compile(r"^[0-9a-f]{64}(\.json)?$")


def run(log, dirs):
    libc = ctypes.CDLL(None, use_errno=True)
    fd = libc.inotify_init1(os.O_NONBLOCK | os.O_CLOEXEC)
    if fd < 0:
        sys.exit(f"UNKNOWN: inotify_init1 failed: {os.strerror(ctypes.get_errno())}")
    wds = {}
    for d in dirs:
        wd = libc.inotify_add_watch(fd, d.encode(), IN_MODIFY | IN_CLOSE_WRITE | IN_MOVED_TO | IN_CREATE)
        if wd < 0:
            sys.exit(f"UNKNOWN: cannot watch {d}: {os.strerror(ctypes.get_errno())}")
        wds[wd] = d
    stop = []
    signal.signal(signal.SIGTERM, lambda *_: stop.append(1))
    with open(log, "w") as out:
        # the ready line: the caller starts the builds only after it
        out.write("ready\n")
        out.flush()
        while True:
            r, _, _ = select.select([fd], [], [], 0.05)
            if r:
                try:
                    buf = os.read(fd, 1 << 20)
                except BlockingIOError:
                    buf = b""
                i = 0
                while i < len(buf):
                    wd, mask, _cookie, n = struct.unpack_from("iIII", buf, i)
                    name = buf[i + 16:i + 16 + n].rstrip(b"\0").decode(errors="replace")
                    i += 16 + n
                    for bit, label in NAMES.items():
                        if mask & bit:
                            out.write(f"{wds.get(wd, '?')} {name} {label}\n")
                out.flush()
            elif stop:
                break


def judge(log):
    faults, renamed = [], {"blob": 0, "pointer": 0}
    lines = open(log).read().splitlines()
    if not lines or lines[0] != "ready":
        print(f"UNKNOWN: {log} has no ready line; the watcher never started")
        return 1
    for line in lines[1:]:
        d, name, event = line.rsplit(" ", 2)
        if not FINAL.match(name):
            continue
        if event in ("modify", "close_write"):
            faults.append(f"{d}/{name} was written in place ({event})")
        elif event == "moved_to":
            kind = {"blobs": "blob", "tci": "pointer"}.get(os.path.basename(d))
            if kind:
                renamed[kind] += 1
    for f in faults:
        print(f"write rule: {f}")
    if faults:
        return 1
    if renamed["blob"] == 0 or renamed["pointer"] == 0:
        print(f"UNKNOWN: the watcher saw {renamed['blob']} blobs and {renamed['pointer']} pointers renamed into "
              "place, so it observed no save")
        return 1
    print(f"write rule: {renamed['blob']} blobs and {renamed['pointer']} pointers renamed into place, none written "
          "in place")
    return 0


if __name__ == "__main__":
    if len(sys.argv) >= 4 and sys.argv[1] == "run":
        run(sys.argv[2], sys.argv[3:])
    elif len(sys.argv) == 3 and sys.argv[1] == "judge":
        sys.exit(judge(sys.argv[2]))
    else:
        sys.exit(__doc__)
