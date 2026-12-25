#!/usr/bin/env python3
"""Helpers of the fault suite's harness (`harness.sh`): the decision records a build wrote, and the faults it plants
in the local store (`<cache>/usage/v1`) and in a build tree. Each command that finds nothing to read prints
`UNKNOWN: ...`, naming what it could not read, and exits 1, so that no check passes on records that were never
written."""
import hashlib
import json
import os
import sys


def unknown(msg):
    print(f"UNKNOWN: {msg}")
    sys.exit(1)


def read_decisions(path):
    try:
        with open(path, encoding="utf-8") as f:
            lines = [l for l in f.read().splitlines() if l.strip()]
    except OSError as e:
        unknown(f"cannot read {path}: {e}")
    return [json.loads(l) for l in lines]


def rule_label(r):
    """The record's rule as people read it: `uncacheable:<flag>` when its `flag` is set."""
    if r.get("rule") is not None and r.get("flag") is not None:
        return f"{r['rule']}:{r['flag']}"
    return r.get("rule")


def cmd_decisions(path):
    """One line per record, for the log: `DECISION` for a decision, `SELFCHECK` for a self-check's diagnostic."""
    records = read_decisions(path)
    if not records:
        unknown(f"{path} holds no decision record")
    for r in records:
        head = "SELFCHECK" if r.get("record") == "selfCheck" else "DECISION"
        parts = [f"{head} {r.get('module')}" + (f" {r.get('verdict')}" if head == "DECISION" else "")]
        if rule_label(r) is not None:
            parts.append(f"rule={rule_label(r)}")
        for k in ("question", "old", "new", "provider", "generation"):
            if r.get(k) is not None:
                parts.append(f"{k}={r[k]}")
        print(" ".join(parts))


def cmd_verdicts(path):
    """`lines=N keep=K compile=C`: the clean build's own control (it must keep nothing and decide something). N counts
    the decisions, not the self-check's diagnostics."""
    records = [r for r in read_decisions(path) if r.get("record") == "decision"]
    if not records:
        unknown(f"{path} holds no decision record")
    keep = sum(1 for r in records if r.get("verdict") == "keep")
    comp = sum(1 for r in records if r.get("verdict") == "compile")
    print(f"lines={len(records)} keep={keep} compile={comp}")


def cmd_has_v1(path):
    """Exits 0 when the file holds a DECISION.json record of version 1, so that "no record for a module" is read from
    a file the build wrote in that format, not from one of another format or none."""
    records = read_decisions(path)
    if not any(r.get("v") == 1 and r.get("record") in ("decision", "selfCheck") for r in records):
        unknown(f"{path} holds no DECISION.json version 1 record among its {len(records)} records")
    print(f"{path}: version 1 records")


def cmd_ctl(store, enabled, generation, at):
    """Writes the store's `ctl/cutoff` (C4) as canonical JSON."""
    if enabled not in ("true", "false"):
        unknown(f"enabled must be true or false, not {enabled}")
    d = os.path.join(store, "ctl")
    os.makedirs(d, exist_ok=True)
    body = {"at": at, "commit": None, "enabled": enabled == "true", "generation": int(generation),
            "reason": "usageFaults plant", "toolchain": None}
    with open(os.path.join(d, "cutoff"), "w", encoding="utf-8") as f:
        f.write(json.dumps(body, sort_keys=True, separators=(",", ":")))
    print(f"ctl/cutoff: enabled={enabled} generation={generation}")


def blobs(store):
    cas = os.path.join(store, "cas")
    if not os.path.isdir(cas):
        unknown(f"no blob directory {cas}")
    out = {}
    for root, _, files in os.walk(cas):
        for name in files:
            out[name] = os.path.join(root, name)
    if not out:
        unknown(f"{cas} holds no blob")
    return out


def entries_of(store, module):
    """The entries (ENTRY.json, C4) of `module` among the store's blobs, as (blob name, entry)."""
    found = []
    all_blobs = blobs(store)
    for name, path in sorted(all_blobs.items()):
        if os.path.getsize(path) > (1 << 20):
            continue
        try:
            with open(path, encoding="utf-8") as f:
                e = json.load(f)
        except (UnicodeDecodeError, ValueError):
            continue
        if not isinstance(e, dict) or e.get("v") != 1 or "trace" not in e:
            continue
        m = e.get("module")
        if isinstance(m, list):
            m = ".".join(str(c) for c in m)
        if m == module:
            found.append((name, e))
    if not found:
        unknown(f"no entry of {module} among the {len(all_blobs)} blobs of {store}/cas")
    return found, all_blobs


def cmd_entries(store, module):
    """The names of the entries of `module` in the store, one a line."""
    found, _ = entries_of(store, module)
    for name, _ in found:
        print(name)


def cmd_trunc_trace(store, module):
    """Cuts the bytes of the trace blob of every entry of `module`, keeping the blob's name: a truncated trace."""
    found, all_blobs = entries_of(store, module)
    for name, e in found:
        t = e["trace"]
        path = all_blobs.get(t)
        if path is None:
            unknown(f"entry {name} of {module} names trace {t}, which is not among the store's blobs")
        size = os.path.getsize(path)
        if size < 2:
            unknown(f"trace blob {t} has {size} bytes, too few to cut")
        with open(path, "r+b") as f:
            f.truncate(size // 2)
        print(f"truncated trace {t} of entry {name} ({module}) from {size} to {size // 2} bytes")


def cmd_edit_contrib(contrib, olean, name, new, out):
    """Writes to `out` the `.qcontrib` `contrib` with the first occurrence of the name component `name` that follows
    the output binding changed to `new` (same length): one answer section changes, and the output binding, which holds
    `olean`'s SHA-256, stays intact."""
    if len(name) != len(new) or name == new:
        unknown("the new name must differ and have the old one's length")
    try:
        data = bytearray(open(contrib, "rb").read())
        digest = hashlib.sha256(open(olean, "rb").read())
    except OSError as e:
        unknown(f"cannot read the record or its .olean: {e}")
    raw, hexd = digest.digest(), digest.hexdigest().encode()
    at = data.find(raw)
    width = len(raw)
    if at < 0:
        at, width = data.find(hexd), len(hexd)
    if at < 0:
        unknown(f"{contrib} holds no SHA-256 of {olean}: no output binding found")
    start = at + width
    pos = data.find(name.encode(), start)
    if pos < 0:
        unknown(f"{contrib} holds no name component {name} after its output binding (offset {start})")
    data[pos:pos + len(name)] = new.encode()
    open(out, "wb").write(data)
    if data.find(raw if width == len(raw) else hexd) != at:
        unknown("the output binding moved")
    print(f"edited {contrib} into {out}: {name} -> {new} at offset {pos}; output binding at {at} intact")


def lake_hash(data):
    """Lake's hash of a file's bytes (`Hash.ofByteArray` = `Hash.ofHashable`: `mixHash 1723 (hash bytes)`, with Lean's
    `hash` of a `ByteArray`, `lean_byte_array_hash`, MurmurHash64A with seed 11 (src/runtime/hash.cpp), and `mixHash`,
    `lean_uint64_mix_hash` (lean.h)), as 16 lowercase hex digits (`Hash.hex`)."""
    m, r, mask = 0xc6a4a7935bd1e995, 47, (1 << 64) - 1
    n = len(data)
    h = (11 ^ (n * m)) & mask
    end = n - n % 8
    for i in range(0, end, 8):
        k = int.from_bytes(data[i:i + 8], "little")
        k = (k * m) & mask
        k ^= k >> r
        k = (k * m) & mask
        h ^= k
        h = (h * m) & mask
    if n % 8:
        h ^= int.from_bytes(data[end:], "little")
        h = (h * m) & mask
    h ^= h >> r
    h = (h * m) & mask
    h ^= h >> r
    k = (h * m) & mask
    k ^= k >> r
    k ^= m
    return f"{((1723 ^ k) * m) & mask:016x}"


def cmd_plant_traced(trace, key, path, src):
    """Puts the bytes of `src` at `path`, an output of the module whose Lake trace is `trace`, as that output: the
    trace's description `outputs.KEY` (`ModuleOutputDescrs`) and `path`'s `.hash` file name the planted bytes, so that
    the module's replay keeps them (an output whose bytes its trace does not name is removed, and the module compiles).
    The record's SHA-256 the trace gives (`qcs`, what the module's compile wrote) stays. First checks that this tool's
    hash of the current bytes is the one Lake recorded, the trace's and the `.hash` file's, if any: a hash of other bytes
    or by another function cannot be planted."""
    try:
        cur = open(path, "rb").read()
        new = open(src, "rb").read()
        t = json.load(open(trace, encoding="utf-8"))
    except (OSError, ValueError) as e:
        unknown(f"cannot read the output, the planted bytes or the trace: {e}")
    descr = (t.get("outputs") or {}).get(key)
    if not isinstance(descr, str) or "." not in descr:
        unknown(f"{trace} describes no output {key} (outputs: {sorted((t.get('outputs') or {}).keys())})")
    traced, ext = descr.split(".", 1)
    hash_file = path + ".hash"
    recorded = open(hash_file).read().strip() if os.path.exists(hash_file) else None
    mine = lake_hash(cur)
    if mine != traced or recorded not in (None, traced):
        unknown(f"{path}: this tool's hash {mine}, the trace's {traced}, the .hash file's {recorded}: not Lake's hash "
                "of these bytes, so a planted hash would not be either")
    if new == cur:
        unknown(f"{src} holds the bytes of {path}, so planting it changes nothing")
    planted = lake_hash(new)
    for p in (path, hash_file):
        if os.path.exists(p):
            os.remove(p)
    open(path, "wb").write(new)
    open(hash_file, "w").write(planted)
    t["outputs"][key] = f"{planted}.{ext}"
    json.dump(t, open(trace, "w", encoding="utf-8"))
    print(f"planted {src} at {path} as output {key} of {trace}: {traced} -> {planted}")


def cmd_plant_produced(trace, path, src):
    """`plant-traced TRACE qc PATH SRC`, and the record's SHA-256 the trace gives (`qcs`) named the planted bytes too: the
    record is the one the module's compile wrote, as far as every reader can tell, so that the importers' decisions
    decode it instead of refusing it as another record than its producer's."""
    cmd_plant_traced(trace, "qc", path, src)
    t = json.load(open(trace, encoding="utf-8"))
    if not isinstance(t["outputs"].get("qcs"), str):
        unknown(f"{trace} gives no SHA-256 of the record (outputs.qcs)")
    t["outputs"]["qcs"] = hashlib.sha256(open(path, "rb").read()).hexdigest()
    json.dump(t, open(trace, "w", encoding="utf-8"))
    print(f"and its producer's SHA-256 of it, {t['outputs']['qcs']}")


def cmd_plant_hashed(path, src):
    """Puts the bytes of `src` at `path`, an output that the module's trace does not describe, the `.ir.sig`, `.ir` or
    `.c` of a compile whose code generation is postponed (`irArts`, `Module.recBuildIRArts`): that step's replay takes
    the output's hash from its `.hash` file (`computeIRArtifacts`), so the `.hash` file names the planted bytes. First
    checks that this tool's hash of the current bytes is the `.hash` file's."""
    hash_file = path + ".hash"
    try:
        cur = open(path, "rb").read()
        new = open(src, "rb").read()
        recorded = open(hash_file).read().strip()
    except OSError as e:
        unknown(f"cannot read the output, the planted bytes or the output's .hash file: {e}")
    mine = lake_hash(cur)
    if mine != recorded:
        unknown(f"{path}: this tool's hash {mine}, the .hash file's {recorded}: not Lake's hash of these bytes")
    if new == cur:
        unknown(f"{src} holds the bytes of {path}, so planting it changes nothing")
    planted = lake_hash(new)
    for p in (path, hash_file):
        os.remove(p)
    open(path, "wb").write(new)
    open(hash_file, "w").write(planted)
    print(f"planted {src} at {path}, its .hash {recorded} -> {planted}")


def cmd_mask_identity(src, identity, dst):
    """Writes `src` (a `.qtrace`) to `dst` with the 32 bytes of the compile identity `identity` (64 hex) zeroed; the
    identity must occur exactly once."""
    try:
        data = bytearray(open(src, "rb").read())
    except OSError as e:
        unknown(f"cannot read {src}: {e}")
    try:
        raw = bytes.fromhex(identity)
    except ValueError:
        unknown(f"identity {identity!r} is not hex")
    if len(raw) != 32:
        unknown(f"identity {identity!r} is not 32 bytes")
    n = data.count(raw)
    if n != 1:
        unknown(f"{src} holds its identity {n} times, not once")
    at = data.find(raw)
    data[at:at + 32] = bytes(32)
    open(dst, "wb").write(data)
    print(f"{src}: identity at offset {at} zeroed")


def cmd_misses(path):
    """`misses=N of M records`: the file's `selfCheck` records (each a compile whose recorded answers its closure's
    records do not give, rule `selfCheckMiss`) against its decisions, then each miss."""
    records = [r for r in read_decisions(path) if r.get("v") == 1 and r.get("record") in ("decision", "selfCheck")]
    decisions = [r for r in records if r["record"] == "decision"]
    if not decisions:
        unknown(f"{path} holds no DECISION.json version 1 decision")
    misses = [r for r in records if r["record"] == "selfCheck"]
    if any(r.get("rule") != "selfCheckMiss" or r.get("verdict") is not None for r in misses):
        unknown(f"{path}: a selfCheck record without rule selfCheckMiss or with a verdict")
    print(f"misses={len(misses)} of {len(decisions)} records" + "".join(
        f"; {r.get('module')}: {r.get('question')} recorded {r.get('old')}, computed {r.get('new')}" for r in misses))


def cmd_selector_locals(dump, name):
    """Checks the local answers (C1 R4) of the `const NAME` questions in a trace as `qtrace.lean` prints it (one line per
    command and question it asked: index, question, local answer; a question no command asked, index `-`, has none): the
    first command that asked through `publicConst` saw none, a later one saw the declaration's public view, and one that
    asked through `privateConst` (the default, which the rendering leaves out) saw its private view, another digest."""
    try:
        lines = [l.split("\t") for l in open(dump, encoding="utf-8").read().splitlines() if l.strip()]
    except OSError as e:
        unknown(f"cannot read {dump}: {e}")
    asks = [(int(i), q, a) for i, q, a in lines if i != "-" and q.split(" ")[:2] == ["const", name]]
    if not asks:
        unknown(f"{dump}: no command asked a const {name} question among its {len(lines)} lines")
    public = sorted((i, a) for i, q, a in asks if q.endswith(" @publicConst"))
    private = sorted((i, a) for i, q, a in asks if " @" not in q)
    if len(public) < 2 or not private:
        unknown(f"{dump}: const {name} asked through publicConst by {len(public)} commands and through "
                f"privateConst by {len(private)}; the case needs two and one: {asks}")
    first, last = public[0], public[-1]
    between = [p for p in private if first[0] < p[0] < last[0]]
    ok = first[1] == "absent" and last[1] != "absent" and between and all(
        a not in ("absent", last[1]) for _, a in between)
    print(f"publicConst {public}, privateConst {private}")
    if not ok:
        sys.exit(1)


class TraceReader:
    """Reads the header of a `.qtrace` (C2) as `Enc` wrote it, up to its question table."""

    def __init__(self, data):
        self.d, self.i = data, 0

    def take(self, n):
        if self.i + n > len(self.d):
            unknown(f"the trace ends at {len(self.d)} bytes, inside its header")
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
        unknown("a varint of the trace's header is 2^64 or more")

    def string(self):
        return self.take(self.u64())

    def name(self):
        for _ in range(int(self.string())):
            tag = self.u8()
            if tag not in (1, 2):
                unknown(f"unknown name component tag {tag} at offset {self.i - 1}")
            self.string()

    def table_start(self):
        """The offset of the question table's first byte, the first question's kind tag; and the question count."""
        if self.take(4) != b"QTRC":
            unknown("not a .qtrace: wrong magic")
        self.uvar()
        count = self.uvar()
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
        return self.i, count


def cmd_retag_trace(store, module, tag):
    """Sets the kind tag of the first question of the trace of every entry of `module` to `tag`, and stores the result
    as a store would have written it: the trace blob under its new SHA-256, the entry naming it under its new SHA-256,
    and each index of the identity naming that entry instead of the old one. Only the question's kind is then wrong."""
    found, all_blobs = entries_of(store, module)
    cas = os.path.join(store, "cas")
    for name, e in found:
        old = e["trace"]
        path = all_blobs.get(old)
        if path is None:
            unknown(f"entry {name} of {module} names trace {old}, which is not among the store's blobs")
        data = bytearray(open(path, "rb").read())
        at, count = TraceReader(bytes(data)).table_start()
        if count == 0:
            unknown(f"trace {old} of entry {name} asks no question, so no kind tag to change")
        data[at] = int(tag)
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
        if renamed == 0:
            unknown(f"no index of {store}/idx names entry {name}")
        print(f"trace {old} of entry {name} ({module}): question 0's kind tag at offset {at} set to {tag}; "
              f"trace {new}, entry {new_name}, {renamed} index(es) renamed")


def main(argv):
    cmds = {
        "decisions": (cmd_decisions, 1),
        "verdicts": (cmd_verdicts, 1),
        "has-v1": (cmd_has_v1, 1),
        "ctl": (cmd_ctl, 4),
        "entries": (cmd_entries, 2),
        "trunc-trace": (cmd_trunc_trace, 2),
        "edit-contrib": (cmd_edit_contrib, 5),
        "plant-traced": (cmd_plant_traced, 4),
        "plant-produced": (cmd_plant_produced, 3),
        "retag-trace": (cmd_retag_trace, 3),
        "plant-hashed": (cmd_plant_hashed, 2),
        "mask-identity": (cmd_mask_identity, 3),
        "misses": (cmd_misses, 1),
        "selector-locals": (cmd_selector_locals, 2),
    }
    if len(argv) < 2 or argv[1] not in cmds or len(argv) - 2 != cmds[argv[1]][1]:
        unknown(f"usage: uftool.py {'|'.join(cmds)} ARGS (got {argv[1:]})")
    fn, _ = cmds[argv[1]]
    fn(*argv[2:])


if __name__ == "__main__":
    main(sys.argv)
