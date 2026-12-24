#!/usr/bin/env python3
"""`setfile.py ROOT REL TEXT`: writes TEXT as the file REL under the toolchain root ROOT, a module file of Lake that no
compile imports, through a new file renamed over any old one, and gives it its line in the toolchain's manifest
(`lib/lean/compiler-digest.manifest`), outside the compiler's identity (`null`), with its exact SHA-256, in the
manifest's order: a change of Lake's files alone, which a check of the toolchain passes."""
import hashlib, os, sys

root, rel, text = sys.argv[1], sys.argv[2], sys.argv[3]
data = text.encode()


def replace(path, content):
    tmp = path + ".tmp"
    with open(tmp, "wb") as f:
        f.write(content)
    os.replace(tmp, path)


replace(os.path.join(root, rel), data)
manifest = os.path.join(root, "lib/lean/compiler-digest.manifest")
lines = open(manifest, "rb").read().split(b"\n")
assert lines[-1] == b"", "the manifest ends in a newline"
head, body = lines[:3], lines[3:-1]
assert head[0] == b"lean-compiler-digest-manifest 1" and head[1].startswith(b"githash\t") and \
    head[2].startswith(b"digest\t"), "a manifest of format 1"
body = [line for line in body if line.split(b"\t", 2)[2] != rel.encode()]
body.append(b"null\t" + hashlib.sha256(data).hexdigest().encode() + b"\t" + rel.encode())
body.sort(key=lambda line: line.split(b"\t", 2)[2])
replace(manifest, b"\n".join(head + body) + b"\n")
print(f"wrote {rel} ({len(data)} bytes) and its manifest line; {len(body)} files listed")
