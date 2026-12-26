#!/usr/bin/env python3
from difflib import unified_diff
from hashlib import sha256
from pathlib import Path
from shutil import copyfile
from subprocess import run

root = Path(__file__).resolve().parent
model_dir = root.parent
pcode = model_dir.parent
impl = pcode.parent.parent
source_path = "tests/lake/tests/storeOnceModel/Test.lean"
target_path = "tests/lake/tests/storeOnceModel/livebelow/Test.lean"
base_path = root / "base" / source_path
isolated_path = root / "overlay" / target_path
base = base_path.read_bytes()
isolated = isolated_path.read_bytes()
inputs = {
    impl / "final-stack-diff.patch": "09c60f5df6ae60209202383c36c31029669d119f6840e62614c7a5fb952014d2",
    pcode / "runtime/patches/patch-02-runtime-v9.patch": "05e156b7ca325bc431d95cd2a3e41e8fc34b65a4c517674c715c5d54831cddfc",
    model_dir / "patches-v/patch-03-model-v8-55b189bf.patch": "55b189bfd6abdf1f2044bf6c5bb259b9bb327633a962f6f1b62503336ab792bb",
    base_path: "a3b3a5382fe9da200b7b58fb55e4489c755e7eb3790718262655ddff63fd7497",
    root / "base/src/lake/Lake/Build/ReservationTable.lean": "1397d515d33c551dd7f6cb1a323334587d0877e789b0246bf4c8df6d0c20853a",
}
for path, expected in inputs.items():
    actual = sha256(path.read_bytes()).hexdigest()
    assert actual == expected, (path, expected, actual)
    print(f"input-sha256 {actual} {path}")

marker = b"def main : IO Unit := do\n"
assert base.count(marker) == isolated.count(marker) == 1
boundary = base.index(marker)
assert boundary == isolated.index(marker)
assert base[:boundary] == isolated[:boundary]
assert base[:boundary].count(b"\n") == 7007
assert base[boundary:].endswith(b"    IO.ofExcept (\xe2\x86\x90 IO.wait reporter)\n")
assert b"/-!\n" in base[:boundary]
assert b"#eval" not in isolated
prefix_hash = sha256(base[:boundary]).hexdigest()
print(f"prefix-bytes {boundary}")
print("main-line 7008")
print(f"prefix-sha256 {prefix_hash}")
print("prefix-byte-equality true")
print("main-declarations base=1 isolated=1")
print(f"base-bytes {len(base)} isolated-bytes {len(isolated)}")

main_diff = "".join(unified_diff(base.decode().splitlines(keepends=True),
                                 isolated.decode().splitlines(keepends=True),
                                 fromfile="a/" + source_path,
                                 tofile="b/" + target_path))
(root / "main-only.diff").write_text(main_diff)
source_patch = (f"diff --git a/{source_path} b/{target_path}\n"
                f"copy from {source_path}\n"
                f"copy to {target_path}\n" + main_diff)
source_patch_path = root / "patch-04-livebelow-main-only.patch"
source_patch_path.write_text(source_patch)

harness_patch = ""
for name in ("test.sh", "clean.sh"):
    relative = "tests/lake/tests/storeOnceModel/livebelow/" + name
    path = root / "overlay" / relative
    assert path.stat().st_mode & 0o777 == 0o755
    content = path.read_text()
    diff = "".join(unified_diff([], content.splitlines(keepends=True),
                                fromfile="/dev/null", tofile="b/" + relative))
    harness_patch += f"diff --git a/{relative} b/{relative}\nnew file mode 100755\n" + diff
harness_patch_path = root / "patch-05-livebelow-harness.patch"
harness_patch_path.write_text(harness_patch)

application = root / "applied"
(application / source_path).parent.mkdir(parents=True, exist_ok=True)
copyfile(base_path, application / source_path)
run(["git", "-C", str(application), "apply", str(source_patch_path)], check=True)
run(["git", "-C", str(application), "apply", str(harness_patch_path)], check=True)
assert (application / source_path).read_bytes() == base
for name in ("Test.lean", "test.sh", "clean.sh"):
    relative = "tests/lake/tests/storeOnceModel/livebelow/" + name
    actual_path = application / relative
    expected_path = root / "overlay" / relative
    assert actual_path.read_bytes() == expected_path.read_bytes()
    assert actual_path.stat().st_mode & 0o777 == expected_path.stat().st_mode & 0o777
print("source-patch-application exit=0 exact-bytes-and-modes=true parent-source-unchanged=true")

artifacts = [base_path, root / "base/src/lake/Lake/Build/ReservationTable.lean",
             isolated_path, isolated_path.parent / "test.sh", isolated_path.parent / "clean.sh",
             root / "main-only.diff", source_patch_path, harness_patch_path, Path(__file__).resolve()]
manifest = []
for path in artifacts:
    digest = sha256(path.read_bytes()).hexdigest()
    mode = path.stat().st_mode & 0o777
    manifest.append(f"{digest}  {path}\n")
    print(f"artifact mode={mode:04o} sha256={digest} {path}")
(root / "SHA256SUMS").write_text("".join(manifest))
print("UNCOMPILED UNEXECUTED: source/data construction and byte/hash/diff checks only")
