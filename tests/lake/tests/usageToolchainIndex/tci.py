#!/usr/bin/env python3
"""Helpers of usageToolchainIndex's rows: read and write the store's files as Lake lays them out, change a blob the way
a fault would, and read builds' records.

  tci.py pointer FILE                 `<blob name> <stamp|null> <sha256>` of the pointer FILE (the name is its `file`,
                                      else its SHA-256)
  tci.py stamp-is-stat FILE BLOB      exit 0 when the pointer's stamp is BLOB's stat now (device, inode, size, times)
  tci.py stamp-settled FILE           exit 0 when the pointer FILE's stamp has a status-change time more than 2 s before
                                      FILE's own modification time: the hash it stands for began after the stamp settled
  tci.py point FILE SHA               writes the pointer FILE naming blob SHA with no stamp, through a temporary file
  tci.py sha FILE                     the SHA-256 of FILE
  tci.py flip FILE [--keep-mtime]     changes one byte in the middle of FILE in place; with --keep-mtime, sets its
                                      access and modification times back to what they were, to the nanosecond, and
                                      prints `ctime moved` when only the status-change time differs from before
  tci.py setbyte FILE OFFSET VALUE    sets one byte of FILE in place
  tci.py rewrite-same FILE            rewrites the first 4096 bytes of FILE in place with the same bytes every 0.1 s,
                                      until killed
  tci.py counts OUT                   `<records> <views>` of the last `toolchain index: saved|mapped` line in OUT
  tci.py decisions FILE               each record of the decision log FILE as one line of its fields that do not
                                      depend on time or on the store's entry names, sorted
  tci.py selfchecks FILE              how many `selfCheck` records (a self-check's difference) FILE holds
  tci.py manifest-set ROOT PATH SHA   ROOT's manifest with PATH's exact SHA-256 set to SHA, through a temporary file
  tci.py fetch URL DEST               downloads gs://BUCKET/OBJECT[#GENERATION] to DEST with the machine's service
                                      account (a Google Cloud metadata server)
"""
import hashlib
import json
import os
import re
import sys
import time
import urllib.parse
import urllib.request

STAMP_KEYS = ("dev", "ino", "size", "mtimeSec", "mtimeNsec", "ctimeSec", "ctimeNsec", "kind")


def sha(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while chunk := f.read(1 << 22):
            h.update(chunk)
    return h.hexdigest()


def stat_stamp(path):
    st = os.stat(path)
    return {"dev": st.st_dev, "ino": st.st_ino, "size": st.st_size, "mtimeSec": st.st_mtime_ns // 10**9,
            "mtimeNsec": st.st_mtime_ns % 10**9, "ctimeSec": st.st_ctime_ns // 10**9,
            "ctimeNsec": st.st_ctime_ns % 10**9, "kind": st.st_mode & 0o170000}


def write_replacing(path, data):
    tmp = f"{path}.{os.getpid()}.tci-test.tmp"
    with open(tmp, "wb") as f:
        f.write(data)
    os.rename(tmp, path)


def main(argv):
    op, args = argv[0], argv[1:]
    if op == "pointer":
        j = json.load(open(args[0]))
        print(j.get("file") or j["sha256"], "null" if j.get("stamp") is None else "stamp", j["sha256"])
    elif op == "stamp-is-stat":
        stamp = json.load(open(args[0])).get("stamp")
        now = stat_stamp(args[1])
        if stamp is None or any(stamp[k] != now[k] for k in STAMP_KEYS):
            print(f"pointer stamp {stamp}, stat {now}")
            return 1
    elif op == "stamp-settled":
        stamp = json.load(open(args[0])).get("stamp")
        if stamp is None:
            print("the pointer holds no stamp")
            return 1
        ctime = stamp["ctimeSec"] * 10**9 + stamp["ctimeNsec"]
        written = os.stat(args[0]).st_mtime_ns
        if written - ctime <= 2 * 10**9:
            print(f"the stamp's status-change time is {(written - ctime) / 1e9:.3f} s before the pointer was written")
            return 1
    elif op == "point":
        write_replacing(args[0], json.dumps({"sha256": args[1], "stamp": None}).encode())
    elif op == "sha":
        print(sha(args[0]))
    elif op == "flip":
        path = args[0]
        before = os.stat(path)
        off = before.st_size // 2
        with open(path, "r+b") as f:
            f.seek(off)
            b = f.read(1)
            f.seek(off)
            f.write(bytes([b[0] ^ 0xff]))
        if "--keep-mtime" in args:
            os.utime(path, ns=(before.st_atime_ns, before.st_mtime_ns))
            after = os.stat(path)
            same = (after.st_dev, after.st_ino, after.st_size, after.st_mtime_ns) == \
                (before.st_dev, before.st_ino, before.st_size, before.st_mtime_ns)
            if same and after.st_ctime_ns != before.st_ctime_ns:
                print("ctime moved")
            else:
                print(f"UNKNOWN: before {before}, after {after}")
                return 1
    elif op == "setbyte":
        with open(args[0], "r+b") as f:
            f.seek(int(args[1]))
            f.write(bytes([int(args[2], 0)]))
    elif op == "rewrite-same":
        with open(args[0], "r+b") as f:
            head = f.read(4096)
            while True:
                f.seek(0)
                f.write(head)
                f.flush()
                os.fsync(f.fileno())
                time.sleep(0.1)
    elif op == "counts":
        found = None
        for line in open(args[0], errors="replace"):
            m = re.search(r"toolchain index: (saved|mapped) \S+ \((\d+) records, (\d+) views\)", line)
            if m:
                found = (m.group(2), m.group(3))
        if not found:
            print("UNKNOWN 0")
            return 1
        print(*found)
    elif op == "decisions":
        keep = ("record", "module", "identity", "verdict", "rule", "flag", "question", "old", "new", "provider",
                "candidates", "questions")
        rows = []
        for line in open(args[0]):
            j = json.loads(line)
            rows.append(json.dumps({k: j.get(k) for k in keep}, sort_keys=True))
        for r in sorted(rows):
            print(r)
    elif op == "selfchecks":
        print(sum(1 for line in open(args[0]) if json.loads(line).get("record") == "selfCheck"))
    elif op == "manifest-set":
        root, rel, new = args
        path = os.path.join(root, "lib/lean/compiler-digest.manifest")
        lines = open(path).read().split("\n")
        hits = 0
        for i, line in enumerate(lines):
            parts = line.split("\t")
            if len(parts) == 3 and parts[2] == rel:
                lines[i] = f"{parts[0]}\t{new}\t{rel}"
                hits += 1
        if hits != 1:
            print(f"UNKNOWN: {rel} is on {hits} lines of {path}")
            return 1
        write_replacing(path, "\n".join(lines).encode())
    elif op == "fetch":
        url, dest = args
        m = re.match(r"gs://([^/]+)/([^#]+)(?:#(\d+))?$", url)
        if not m:
            print(f"not a gs:// URL: {url}")
            return 2
        req = urllib.request.Request(
            "http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/token",
            headers={"Metadata-Flavor": "Google"})
        with urllib.request.urlopen(req, timeout=30) as r:
            token = json.load(r)["access_token"]
        obj = urllib.parse.quote(m.group(2), safe="")
        src = f"https://storage.googleapis.com/storage/v1/b/{m.group(1)}/o/{obj}?alt=media"
        if m.group(3):
            src += f"&generation={m.group(3)}"
        with urllib.request.urlopen(urllib.request.Request(src, headers={"Authorization": "Bearer " + token}),
                                    timeout=180) as r, open(dest, "wb") as f:
            while chunk := r.read(1 << 22):
                f.write(chunk)
    else:
        print(__doc__)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
