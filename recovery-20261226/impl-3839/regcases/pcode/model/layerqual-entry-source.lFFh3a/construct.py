#!/usr/bin/env python3
# Copyright (c) 2026 Lean FRO. All rights reserved.
from difflib import unified_diff
from hashlib import sha1, sha256
from pathlib import Path
import stat

root = Path(__file__).resolve().parent
prior = root.parent / "livebelow-entry-source.XnVf49"
pcode = root.parent.parent
source = "tests/lake/tests/storeOnceModel/Test.lean"
target = "tests/lake/tests/storeOnceModel/layerqual/Test.lean"
base_path = prior / "base" / source
main_path = root / "main.lean"
output_path = root / "overlay" / target
inputs = {
    base_path: "a3b3a5382fe9da200b7b58fb55e4489c755e7eb3790718262655ddff63fd7497",
    pcode.parent.parent / "final-stack-diff.patch": "09c60f5df6ae60209202383c36c31029669d119f6840e62614c7a5fb952014d2",
    pcode / "runtime/patches/patch-02-runtime-v8.patch": "f3fc4d8258cc5fdc896a4f26523a631ccc02e112b39b3b171e3ca2e5ddf58817",
    root.parent / "patches-v/patch-03-model-v8-55b189bf.patch": "55b189bfd6abdf1f2044bf6c5bb259b9bb327633a962f6f1b62503336ab792bb",
}
for path, expected in inputs.items():
    actual = sha256(path.read_bytes()).hexdigest()
    assert actual == expected, (str(path), expected, actual)
    print(f"input-sha256 {actual} {path}")

base = base_path.read_bytes()
main = main_path.read_bytes()
marker = b"def main : IO Unit := do\n"
assert base.count(marker) == main.count(marker) == 1
assert main.startswith(marker)
boundary = base.index(marker)
prefix = base[:boundary]
assert boundary == 401882
assert prefix.count(b"\n") == 7007
assert sha256(prefix).hexdigest() == "cf13416df43ba9d52d7136d6d8555e3230775ec795ece40c67d79aad74b98cf6"
overlay = prefix + main
output_path.parent.mkdir(parents=True, exist_ok=True)
with output_path.open("xb") as stream:
    stream.write(overlay)
output_path.chmod(0o644)
actual_overlay = output_path.read_bytes()
assert actual_overlay[:boundary] == prefix
assert actual_overlay[boundary:] == main
assert actual_overlay.count(marker) == 1

def gitblob(data):
    return sha1(f"blob {len(data)}\0".encode() + data).hexdigest()

base_blob = gitblob(base)
assert base_blob == "1c6bdec31a955a42cc7b2fa7e079f1b4369521e3"
print(f"base-gitblob {base_blob}")
print(f"overlay-gitblob {gitblob(actual_overlay)}")
print(f"base-bytes {len(base)}")
print(f"overlay-bytes {len(actual_overlay)}")
print(f"prefix-bytes {boundary}")
print("main-line 7008")
print(f"prefix-sha256 {sha256(prefix).hexdigest()}")
print("prefix-byte-equality true")
print("suffix-byte-equality-to-main.lean true")
print("main-declarations base=1 overlay=1")

text = base.decode()
control_entry = '({name := "markReadBeforeAdmit", markReadBeforeAdmit := true}, "holdReadMark", [3]),'
assert text.count(control_entry) == 1
fixed_entry = ('{name := "holdReadMark", programs := #[#[], #[]], continuations := #[#[.fetch 1], #[.fetch 0]], roots := #[0, 1],\n'
               '    cells := #[{key := 0, slot := 2}, {key := 0, inputs := [0]}], prune := false},')
assert text.count(fixed_entry) == 1
print("literal-source-entries fixed-holdReadMark=1 designated-control-holdReadMark-property3=1")
print("selection-runtime-uniqueness-guards present; Lean evaluation NOT RUN")

def new_artifact(name, content):
    path = root / name
    with path.open("x") as stream:
        stream.write(content)
    path.chmod(0o644)
    return path

main_diff = "".join(unified_diff(text.splitlines(keepends=True),
                                  actual_overlay.decode().splitlines(keepends=True),
                                  fromfile="a/" + source, tofile="b/" + target))
main_diff_path = new_artifact("main-only.diff", main_diff)
source_patch = (f"diff --git a/{source} b/{target}\n"
                f"copy from {source}\ncopy to {target}\n"
                f"index {base_blob}..{gitblob(actual_overlay)} 100644\n" + main_diff)
source_patch_path = new_artifact("patch-04-layerqual-main-only.patch", source_patch)

harness_patch = ""
for name in ("test.sh", "clean.sh"):
    relative = "tests/lake/tests/storeOnceModel/layerqual/" + name
    path = root / "overlay" / relative
    path.chmod(0o755)
    assert stat.S_IMODE(path.stat().st_mode) == 0o755
    content = path.read_text()
    delta = "".join(unified_diff([], content.splitlines(keepends=True),
                                  fromfile="/dev/null", tofile="b/" + relative))
    harness_patch += f"diff --git a/{relative} b/{relative}\nnew file mode 100755\n" + delta
harness_patch_path = new_artifact("patch-05-layerqual-harness.patch", harness_patch)
new_artifact("overlay.patch", source_patch + harness_patch)

reviewed_dir = prior / "overlay/tests/lake/tests/storeOnceModel/livebelow"
reviewed_harness = (reviewed_dir / "test.sh").read_text()
harness = (output_path.parent / "test.sh").read_text()
expected_harness = reviewed_harness.replace("isolated", "layerqual").replace("holdCloseLiveBelow", "holdReadMark").replace("work/livebelow", "work/layerqual")
assert harness == expected_harness
assert (output_path.parent / "clean.sh").read_bytes() == (reviewed_dir / "clean.sh").read_bytes()
print("harness-reviewed-pattern-equality true (labels/system/binary names only)")
print("clean-reviewed-pattern-byte-equality true")
print("selection-forwarding inherited STORE_ONCE_MODEL_QUALIFY environment; no harness override")
print("relative-source-paths ../../common.sh -> tests/lake/tests/common.sh; ../../../../../src/lake -> src/lake")

artifacts = [output_path, main_path, output_path.parent / "test.sh", output_path.parent / "clean.sh",
             main_diff_path, source_patch_path, harness_patch_path, root / "overlay.patch", Path(__file__).resolve()]
manifest = []
for path in artifacts:
    digest = sha256(path.read_bytes()).hexdigest()
    mode = stat.S_IMODE(path.stat().st_mode)
    manifest.append(f"{digest}  {path.relative_to(root)}\n")
    print(f"artifact mode={mode:04o} sha256={digest} {path.relative_to(root)}")
new_artifact("SHA256SUMS", "".join(manifest))
assert sha256(base_path.read_bytes()).hexdigest() == inputs[base_path]
print("base-source-rechecked-unchanged true")
print("PATCH APPLICATION NOT RUN")
print("UNCOMPILED / UNEXECUTED: source/data construction, hashes and diffs only")
