#!/usr/bin/env python3
"""Adds a file at the path given under the toolchain root given (a module file of Lake, which no compile loads) and its
line to the toolchain's manifest (`lib/lean/compiler-digest.manifest`), outside the compiler's identity (`null`), with
its exact SHA-256, in the manifest's order: a change of Lake's files alone, which a check of the toolchain passes."""
import hashlib, os, sys

root, rel = sys.argv[1], sys.argv[2]
data = b"a Lake module file no compile loads\n"
path = os.path.join(root, rel)
assert not os.path.exists(path), f"{rel} exists already"
with open(path, "wb") as f:
    f.write(data)
manifest = os.path.join(root, "lib/lean/compiler-digest.manifest")
lines = open(manifest, "rb").read().split(b"\n")
assert lines[-1] == b"", "the manifest ends in a newline"
head, body = lines[:3], lines[3:-1]
assert head[0] == b"lean-compiler-digest-manifest 1" and head[1].startswith(b"githash\t") and \
    head[2].startswith(b"digest\t"), "a manifest of format 1"
body.append(b"null\t" + hashlib.sha256(data).hexdigest().encode() + b"\t" + rel.encode())
body.sort(key=lambda line: line.split(b"\t", 2)[2])
# Written in place of the old file, so that the manifest's stamp moves as an install's does
tmp = manifest + ".tmp"
with open(tmp, "wb") as f:
    f.write(b"\n".join(head + body) + b"\n")
os.replace(tmp, manifest)
print(f"added {rel} ({len(data)} bytes) and its manifest line; {len(body)} files listed")
