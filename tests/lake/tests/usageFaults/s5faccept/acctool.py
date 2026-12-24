#!/usr/bin/env python3
"""Plants of S5f's acceptance cases (`../cases-s5f-accept.sh`), beside `../uftool.py`, whose store readers it uses.

`refield-trace STORE MODULE KIND FIELD`: in the trace of every entry of MODULE in the local store, sets the field byte of
the first question whose kind tag is KIND to FIELD, writes the question table's SHA-256 in the header again, and stores
the result as a store would have written it: the trace blob under its new SHA-256, the entry naming it under its new
SHA-256, and each index of the identity naming that entry instead of the old one. Only that question's field is then
wrong. Each failure to find what it changes prints `UNKNOWN: ...` and exits 1."""
import hashlib
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
from uftool import entries_of, unknown  # noqa: E402


class Reader:
    """Reads a `.qtrace` (C2, `Trace.encode`) as `Enc` wrote it: `u64` eight bytes little-endian, `uvar` LEB128, `str`
    a `u64` length and the bytes, `name` its component count as a `str` then each component's tag and `str`."""

    def __init__(self, data):
        self.d, self.i = data, 0

    def take(self, n):
        if self.i + n > len(self.d):
            unknown(f"the trace ends at {len(self.d)} bytes, at offset {self.i} wanting {n} more")
        self.i += n
        return self.d[self.i - n:self.i]

    def u8(self):
        return self.take(1)[0]

    def u64(self):
        return int.from_bytes(self.take(8), "little")

    def uvar(self):
        v = 0
        for k in range(10):
            b = self.u8()
            v |= (b & 0x7f) << (7 * k)
            if b < 0x80:
                return v
        unknown("a varint of the trace is 2^64 or more")

    def string(self):
        return self.take(self.u64())

    def name(self):
        for _ in range(int(self.string())):
            tag = self.u8()
            if tag not in (1, 2):
                unknown(f"unknown name component tag {tag} at offset {self.i - 1}")
            self.string()

    def header(self):
        """The offset of the question table's SHA-256, the offset of the table's first byte, and the question count."""
        if self.take(4) != b"QTRC":
            unknown("not a .qtrace: wrong magic")
        version = self.uvar()
        if version != 1:
            unknown(f".qtrace version {version}, not 1")
        count = self.uvar()
        digest_at = self.i
        self.take(32)
        self.name()
        self.take(self.uvar())
        self.string()
        if self.u8() == 1:
            self.take(self.uvar())
        for _ in range(self.uvar()):
            self.u8()
            self.string()
        for _ in range(self.uvar()):
            self.name()
        for _ in range(self.uvar()):
            self.name()
        return digest_at, self.i, count

    def question(self):
        """One question of the table: its kind tag, and the offset of its field byte."""
        kind = self.u8()
        for _ in range(self.uvar()):
            self.uvar()
        self.take(8 * self.uvar())
        self.u8()
        field_at = self.i
        self.u8()
        self.take(16)
        return kind, field_at


def cmd_refield_trace(store, module, kind, field):
    kind, field = int(kind), int(field)
    found, all_blobs = entries_of(store, module)
    cas = os.path.join(store, "cas")
    for name, e in found:
        old = e["trace"]
        path = all_blobs.get(old)
        if path is None:
            unknown(f"entry {name} of {module} names trace {old}, which is not among the store's blobs")
        data = bytearray(open(path, "rb").read())
        r = Reader(bytes(data))
        digest_at, table_at, count = r.header()
        at, index, kinds = None, None, []
        for i in range(count):
            k, f_at = r.question()
            kinds.append(k)
            if k == kind and at is None:
                at, index = f_at, i
        table_end = r.i
        if at is None:
            unknown(f"trace {old} of entry {name} ({module}) asks no question of kind {kind} among its {count} "
                    f"(kinds {sorted(set(kinds))})")
        was = data[at]
        data[at] = field
        data[digest_at:digest_at + 32] = hashlib.sha256(bytes(data[table_at:table_end])).digest()
        new = hashlib.sha256(data).hexdigest()
        open(os.path.join(cas, new), "wb").write(data)
        entry = open(all_blobs[name], "rb").read()
        if entry.count(old.encode()) != 1:
            unknown(f"entry {name} names trace {old} {entry.count(old.encode())} times, not once")
        entry = entry.replace(old.encode(), new.encode())
        new_name = hashlib.sha256(entry).hexdigest()
        open(os.path.join(cas, new_name), "wb").write(entry)
        idx = os.path.join(store, "idx")
        renamed = 0
        for f in sorted(os.listdir(idx)) if os.path.isdir(idx) else []:
            p = os.path.join(idx, f)
            text = open(p, encoding="utf-8").read()
            if name in text:
                open(p, "w", encoding="utf-8").write(text.replace(name, new_name))
                renamed += 1
        if renamed == 0 and new_name != name:
            unknown(f"no index of {store}/idx names entry {name}")
        print(f"trace {old} of entry {name} ({module}): question {index} of {count} (kind {kind}) field {was} -> "
              f"{field} at offset {at}, table digest rewritten; trace {new}, entry {new_name}, {renamed} index(es)")


def main(argv):
    cmds = {"refield-trace": (cmd_refield_trace, 4)}
    if len(argv) < 2 or argv[1] not in cmds or len(argv) - 2 != cmds[argv[1]][1]:
        unknown(f"usage: acctool.py {'|'.join(cmds)} ARGS (got {argv[1:]})")
    fn, _ = cmds[argv[1]]
    fn(*argv[2:])


if __name__ == "__main__":
    main(sys.argv)
