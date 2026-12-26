#!/usr/bin/env python3
# Copyright (c) 2026 Lean FRO. All rights reserved.
from difflib import unified_diff
from hashlib import sha1, sha256
from pathlib import Path
from stat import S_IMODE

root = Path(__file__).resolve().parent
model = root.parent
pcode = model.parent
qualification = model / "layerqual-entry-source.lFFh3a"
source = "tests/lake/tests/storeOnceModel/Test.lean"
target = "tests/lake/tests/storeOnceModel/keptown/Test.lean"
base_path = model / "livebelow-entry-source.XnVf49/base" / source
qualification_path = qualification / "overlay/tests/lake/tests/storeOnceModel/layerqual/Test.lean"
main_path = root / "main.lean"
output_path = root / "overlay" / target
log = []
artifacts = [main_path, Path(__file__).resolve()]

def emit(line):
    log.append(line)
    print(line)

def digest(data):
    return sha256(data).hexdigest()

def gitblob(data):
    return sha1(f"blob {len(data)}\0".encode() + data).hexdigest()

def create(relative, data, mode=0o644):
    path = root / relative
    path.parent.mkdir(parents=True, exist_ok=True)
    content = data.encode() if isinstance(data, str) else data
    if not path.exists() or path.read_bytes() != content:
        with path.open("wb") as stream:
            stream.write(content)
    path.chmod(mode)
    artifacts.append(path)
    return path

inputs = {
    base_path: "a3b3a5382fe9da200b7b58fb55e4489c755e7eb3790718262655ddff63fd7497",
    pcode.parent.parent / "final-stack-diff.patch": "09c60f5df6ae60209202383c36c31029669d119f6840e62614c7a5fb952014d2",
    pcode / "runtime/patches/patch-02-runtime-v8.patch": "f3fc4d8258cc5fdc896a4f26523a631ccc02e112b39b3b171e3ca2e5ddf58817",
    model / "patches-v/patch-03-model-v8-55b189bf.patch": "55b189bfd6abdf1f2044bf6c5bb259b9bb327633a962f6f1b62503336ab792bb",
    qualification_path: "d3cb8944ab6599e42e711155b9aad9985dd7c46db2b063fcef290f7fbfec7003",
    qualification / "main.lean": "02ab8e83c3641c66343764c6e41042ec4cb8ad983a976b427b5f0cd21b2aa3b1",
    qualification / "construct.py": "619ae6cdbbefbde1a7086ad0290409415574e0192f5a927ba8949139d19e6135",
    qualification / "source-report.md": "c126e2b6535dc56a5cbb48bb45e2518a8526accfdae199eb4f64d5f447596a6f",
    qualification / "main-only.diff": "3428aad8d6d6e583bfa25620ce3ec2d1a2657a26a5b775453b6fd8f0a40f303b",
    qualification / "overlay/tests/lake/tests/storeOnceModel/layerqual/test.sh": "c0ce85a70fd60d52dc6dc7065d156751a6b72a02a86c5faf47e456ebfe02ecd7",
    qualification / "overlay/tests/lake/tests/storeOnceModel/layerqual/clean.sh": "3e8a4ee55d8b3c8f7fd246e3cacfd8249741ea78c4bd49848b8df7f69f2b014e",
}
for path, expected in inputs.items():
    actual = digest(path.read_bytes())
    assert actual == expected, (str(path), expected, actual)
    emit(f"input-sha256 {actual} {path}")
emit("brief-input-paths match previously verified qualification construction; no substitutions")

base = base_path.read_bytes()
qualified = qualification_path.read_bytes()
main = main_path.read_bytes()
marker = b"def main : IO Unit := do\n"
assert base.count(marker) == qualified.count(marker) == main.count(marker) == 1
assert main.startswith(marker)
boundary = base.index(marker)
assert boundary == qualified.index(marker) == 401882
prefix = base[:boundary]
assert prefix == qualified[:boundary]
assert prefix.count(b"\n") == 7007
assert digest(prefix) == "cf13416df43ba9d52d7136d6d8555e3230775ec795ece40c67d79aad74b98cf6"
create("overlay/" + target, prefix + main)
overlay = output_path.read_bytes()
assert overlay[:boundary] == base[:boundary] == qualified[:boundary]
assert overlay[boundary:] == main
assert overlay.count(marker) == 1
assert b"#eval" not in overlay
base_blob = gitblob(base)
overlay_blob = gitblob(overlay)
assert base_blob == "1c6bdec31a955a42cc7b2fa7e079f1b4369521e3"
emit(f"base-gitblob {base_blob}")
emit(f"overlay-gitblob {overlay_blob}")
emit(f"base-bytes {len(base)} overlay-bytes {len(overlay)}")
emit(f"prefix-bytes {boundary} main-line=7008 prefix-sha256={digest(prefix)}")
emit("prefix-byte-equality base=qualification=keptown true")
emit("suffix-byte-equality-to-main.lean true; main-declarations base=1 qualification=1 keptown=1")

system = (b'  {name := "holdCloseKeptOwn", programs := #[#[], #[], #[]], continuations := #[#[.fetch 1], #[.fetch 0], #[]],\n'
          b'    roots := #[0, 1, 2],\n'
          b'    cells := #[{key := 0, slot := 2}, {key := 2, inputs := [0]}, {key := 0}, {key := 0, inputs := [0]}],\n'
          b'    prune := false}')
assert base.count(system) == 1
system_start = base.index(system)
assert base[system_start + len(system):system_start + len(system) + 2] == b"]\n"
create("original-system.txt", base[system_start:system_start + len(system)])
emit(f"original-system source-lines=5125-5128 byte-offset={system_start} bytes={len(system)} sha256={digest(system)} gitblob={gitblob(system)}")
emit("literal-source-entry holdCloseKeptOwn=1; fixedItems runtime uniqueness guards present but NOT EXECUTED")

main_diff = "".join(unified_diff(base.decode().splitlines(keepends=True),
                                  overlay.decode().splitlines(keepends=True),
                                  fromfile="a/" + source, tofile="b/" + target))
assert main_diff.count("\n@@") == 1
create("main-only.diff", main_diff)
source_patch = (f"diff --git a/{source} b/{target}\ncopy from {source}\ncopy to {target}\n"
                f"index {base_blob}..{overlay_blob} 100644\n" + main_diff)
create("patch-04-keptown-main-only.patch", source_patch)

qualification_dir = qualification_path.parent
harness_patch = ""
harness_diff = ""
for name in ("test.sh", "clean.sh"):
    previous = (qualification_dir / name).read_text()
    content = previous.replace("layerqual", "keptown").replace("holdReadMark", "holdCloseKeptOwn")
    if name == "test.sh":
        executable_boundary = "executable_start_ms=$(date +%s%3N)\n"
        storage = ('printf \'keptown-harness-storage TMPDIR=%s\\n\' "$TMPDIR"\n'
                   'run_phase report-temp-storage df -B1 --output=source,fstype,size,used,avail,target "$TMPDIR"\n')
        assert content.count(executable_boundary) == 1
        content = content.replace(executable_boundary, storage + executable_boundary)
        assert "TMPDIR=" not in content.replace("TMPDIR=%s", "")
    relative = "tests/lake/tests/storeOnceModel/keptown/" + name
    path = create("overlay/" + relative, content, 0o755)
    assert S_IMODE(path.stat().st_mode) == 0o755
    assert path.read_text() == content
    new_diff = "".join(unified_diff([], content.splitlines(keepends=True),
                                     fromfile="/dev/null", tofile="b/" + relative))
    harness_patch += f"diff --git a/{relative} b/{relative}\nnew file mode 100755\n" + new_diff
    harness_diff += "".join(unified_diff(previous.splitlines(keepends=True), content.splitlines(keepends=True),
                                         fromfile="a/tests/lake/tests/storeOnceModel/layerqual/" + name,
                                         tofile="b/" + relative))
create("harness-vs-qualification.diff", harness_diff)
create("patch-05-keptown-harness.patch", harness_patch)
create("overlay.patch", source_patch + harness_patch)
assert (output_path.parent / "clean.sh").read_bytes() == (qualification_dir / "clean.sh").read_bytes()
emit("harness-byte-equality-to-renamed-qualification-plus-storage-report true; clean-byte-equality true; modes=0755")
emit("native-route unchanged; package-less-root unchanged; olean-first-LEAN_PATH unchanged; TMPDIR unchanged")
emit("source-copy patch preserves original default main; PATCH APPLICATION NOT RUN")
for path, expected in inputs.items():
    assert digest(path.read_bytes()) == expected
emit("all-input-hashes-rechecked-unchanged true")
for path in artifacts:
    emit(f"artifact mode={S_IMODE(path.stat().st_mode):04o} sha256={digest(path.read_bytes())} {path.relative_to(root)}")
emit("UNCOMPILED / UNEXECUTED / FIT UNASSESSED: source/data construction and mechanical checks only")
evidence = (f"Command: python3 {Path(__file__).resolve()}\nWorking directory: {root}\n"
            "This file is written by that source/data command after its mechanical assertions.\n"
            "No compiler, shell syntax check, patch application, harness or model execution.\n\n" + "\n".join(log) + "\n")
create("mechanical-evidence.txt", evidence)

rows = "\n".join(f"| `{path.relative_to(root)}` | {S_IMODE(path.stat().st_mode):04o} | `{digest(path.read_bytes())}` |"
                 for path in artifacts)
report = f'''# Original KeptOwn layered entry — UNCOMPILED / UNEXECUTED

Artifact root: `{root}`.

This is one disposable source overlay for architect decision `dispatch://LINUX-3839/comment/d74333e8-ce56-4e95-b608-5961b99408c9`, under plan v457 plus recorded decisions, not draft v458. Only new files inside this fresh mktemp directory were written. No prior qualification artifact, immutable input, repository file, runtime/model definition, resource setting or queue was changed.

## Source identity

Immutable base: `{base_path}`. Base SHA256 `{digest(base)}`, Git blob `{base_blob}`, {len(base)} bytes.

KeptOwn overlay: `overlay/{target}`. Full SHA256 `{digest(overlay)}`, Git blob `{overlay_blob}`, {len(overlay)} bytes. Original main starts at line 7008, byte offset {boundary}. All preceding {boundary} bytes, including the module docstring, remain byte-identical to both the immutable base and qualification file `{qualification_path}`. Prefix SHA256 `{digest(prefix)}`. The overlay suffix equals `main.lean` exactly. There is one main declaration in each full file. The main-only unified diff has one hunk, entirely at the original main; the two preceding context lines are unchanged.

The source patch has explicit `copy from {source}` and `copy to {target}` headers and full old/new Git blobs. It does not rename, overwrite or remove the permanent main. `overlay.patch` combines the main-copy patch and both new executable harness files. No patch application was attempted.

## Exact original System

`original-system.txt` is an exact slice of the immutable source, base lines 5125-5128, byte offset {system_start}, {len(system)} bytes. Its last byte is the System's closing brace, before the fixed array's closing bracket. SHA256 `{digest(system)}`; Git blob `{gitblob(system)}`. No newline was appended to this exact slice.

```lean
{system.decode()}
```

There is exactly one matching source entry. The entrypoint selects that unchanged System through `fixedItems`, rather than rebuilding the literal above. It filters the fixed items to `impl.name == repaired.name`, requires one result, and requires `!context`, `!sys.prune`, `property.isNone` and `impl.propertyOnly.isNone`. Base `repaired` is the unchanged empty/default Impl at line 1303; unchanged `fixedItems` lines 6459-6469 supply it. No control name designates this System, and no control invocation or new flag is introduced. Runtime selection guards are source only and were not executed.

## Fixed inputs

All brief input path spellings match the previously verified qualification construction. There was no substitution or path discrepancy to report.

- Source cut `962f2b9574e95ec25ad0ef4ccc6fc2abb4454598` is the supplied immutable revision pin.
- Stack `{pcode.parent.parent / "final-stack-diff.patch"}`: SHA256 `09c60f5df6ae60209202383c36c31029669d119f6840e62614c7a5fb952014d2`.
- Runtime-v8 `{pcode / "runtime/patches/patch-02-runtime-v8.patch"}`: SHA256 `f3fc4d8258cc5fdc896a4f26523a631ccc02e112b39b3b171e3ca2e5ddf58817`.
- Model-v8 `{model / "patches-v/patch-03-model-v8-55b189bf.patch"}`: SHA256 `55b189bfd6abdf1f2044bf6c5bb259b9bb327633a962f6f1b62503336ab792bb`.
- Required toolchain `v4.36-machcsl-r24`, commit `2a14131aee4428ebb5fa4265d3249ddd21b29f72`, release SHA256 `10eae74a681e6349d2ac039cbee698002a3c8582449f9b6c405b7770f6e038b3`. No toolchain executable or release binary was checked or invoked.

Construction hashes the actual stack/runtime/model patch files, immutable model and all qualification inputs used as references. It rehashes every input unchanged at the end. The emitted main lines say `required-input-pins` and `required-toolchain`: they are required identities, not an attestation of a later integration. The unchanged harness pattern prints actual Test/harness/runtime source SHA256s. Main owns exact-stack integration. No runtime-v9 source or patch was substituted.

## Main contract in source

`STORE_ONCE_MODEL_SEARCH` must be exactly `layered`. No default, DFS rerun, parallel fallback or control arm exists. `STORE_ONCE_MODEL_TASKS` may be unset or exactly `1`; `STORE_ONCE_MODEL_SYSTEMS` may be unset or exactly `holdCloseKeptOwn`.

The main rejects any present `STORE_ONCE_MODEL_QUALIFY`, `FULL`, `TWO_BOUND`, `BOUND`, `SHARD`, `SET_ASIDE`, `RUN`, `REPLAY`, `COUNT_LIMBS`, `TRACE_SYSTEMS`, `DECODE_CHECK`, `RANK_CHECK`, and both unchanged `loweringSettings`. Empty values are still present and rejected. It prints effective `decodeCheck=false rankCheck=true`, with diagnostic settings unset, `bound=none` and `controls=0`. The unchanged layered search passes strict rank checking as true at base lines 4119 and 4046.

The main prints the actual full System and Impl, setup time and search start. It retains the qualification entry's one progress ref, one Stats pulse, refs/pulses arrays, charge ref, done flag and unchanged monitor call. It calls exactly `runSystem item.sys item.impl (some pulse)`, leaving the parallel array empty and bound absent. The finally block sets done and waits for the reporter. No exception is caught or swallowed, no monitor/guard threshold changes, and no TMPDIR change occurs.

After the call it prints actual `result.search` and search elapsed time. Every Counterexample goes to unchanged `printCounterexample`, which prints the actual property/message, System, trace Steps and State. The main then throws, including for property-0 trace reconstruction fallback. It labels counterexample Stats unavailable rather than printing unchanged runSystem's empty error Stats as measured search totals. Existing rank-file replay/reconstruction behavior is preserved byte-for-byte.

Only a repaired return without a counterexample adds final Stats to Totals, after runSystem resets its pulse, avoiding double counting. It prints progress, full actual Stats, exact Nat paths and interleavings, complete/stuck ends, differential counts and nanoseconds/milliseconds, secondNames, all writes and named setter counts, timing and observed memory charge/limit. Its terminal limits completion to `scope=original-system-only systems=1`; omitted global checks remain not run and `whole-issue-pass=false`. It makes no general layered/DFS equivalence or family-completion claim.

## Harness identity

`harness-vs-qualification.diff` is the exact unified comparison to the qualification harness. `test.sh` retains the `layerqual` to `keptown` and `holdReadMark` to `holdCloseKeptOwn` replacements and adds the source-only storage-reporting clarification from Main. Immediately after native link, before executable-start, it prints the inherited TMPDIR value and calls `run_phase report-temp-storage df -B1 --output=source,fstype,size,used,avail,target "$TMPDIR"`. This read-only command reports filesystem source/type, size, used and available bytes, and mount target on a later authorized run. It is not a guard, and it does not create a trial directory or assign TMPDIR. A df failure exits through the unchanged phase helper before the executable starts. `clean.sh` remains byte-identical. Both scripts have mode 0755.

From `tests/lake/tests/storeOnceModel/keptown`, `../../common.sh` names `tests/lake/tests/common.sh`, and `../../../../../src/lake` names the package-less runtime root. The retained route compiles runtime olean/C under `work/`, puts arm-local `work/lean` first in LEAN_PATH, compiles Test olean/C, and links `leanc -O3 -o work/keptown work/Test.c work/ReservationTable.c`. No compiler/linker flags, source order, native mode, retry, timeout, monitor or TMPDIR setting changes. Phase/start/end timestamps, terminal exit status, signal handling and fail-fast propagation remain the qualification pattern. All generated compile/link outputs are under that test directory's `work/`; clean only removes its own `work`, `produced.out` and `produced.expected`.

## Mechanical evidence and limits

`mechanical-evidence.txt` preserves the exact construction command and the output of its source/data assertions. Construction checked full input hashes, exact prefix equality against both base and qualification, suffix identity, one main per full file, exact original System slice, one main-diff hunk, harness derivation including the exact storage-reporting insertion, no TMPDIR assignment, modes and unchanged inputs. Git blobs are computed from the exact Git blob header plus content without writing objects. Manifest files record every payload artifact with SHA256; `artifact-manifest.tsv` also records modes. Manifests cannot include their own content hash; their hashes are returned separately.

UNCOMPILED / UNEXECUTED / FIT UNASSESSED. No Lean elaboration, compiler/linker, shell syntax check, patch application, harness/test/wrong-input invocation, model search, df/storage-report execution, render, queue/Job operation, live cluster read, CI/status read, commit, push or subagent occurred. The only program run constructs source/data and checks bytes, hashes and modes. This is not runtime evidence.

Residual concerns: compilation, shell syntax, patch applicability, exact rejection status, storage-report command behavior and actual original-system completion remain unverified because execution is forbidden. The overlay is not standalone: it depends on Main integrating the required stack/runtime-v8/model-v8 and unchanged common harness helper with the pinned toolchain. The storage report requires inherited TMPDIR and df support for the requested flags; no fallback or assignment is added. No resource-fit, setup-only disk measurement or temp-volume claim is made; Main prepares those separately. No unexpected source concern was found by these mechanical checks, which are not an independent semantic source review.

## Artifact hashes and modes

Paths are relative to the artifact root. This table covers artifacts already present when the report is written; the final `SHA256SUMS` and `artifact-manifest.tsv` additionally cover this report.

| Artifact | Mode | SHA256 |
| --- | --- | --- |
{rows}
'''
create("source-report.md", report)
manifest = []
modes = ["mode\tsha256\tpath\n"]
for path in artifacts:
    relative = path.relative_to(root)
    hashed = digest(path.read_bytes())
    manifest.append(f"{hashed}  {relative}\n")
    modes.append(f"{S_IMODE(path.stat().st_mode):04o}\t{hashed}\t{relative}\n")
create("SHA256SUMS", "".join(manifest))
create("artifact-manifest.tsv", "".join(modes))
print("source-report source-report.md")
print("manifest SHA256SUMS artifact-manifest.tsv")
