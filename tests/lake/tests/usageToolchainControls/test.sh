#!/usr/bin/env bash
# Copyright (c) 2026 Lean FRO. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.
source ../common.sh

./clean.sh

# Task 1.12's controls that need no second toolchain build (the Lake-only pair is usageLakeOnlyPair, the two build
# directories twoDirBuild). Each row builds a small workspace, empties `.lake/build` so that the next build decides
# from the store, and judges the decision records:
#   runtime    a copy of the system `libm.so.6` in a directory on the compile's `LD_LIBRARY_PATH` (`LAKE_LEAN_ENV`): the
#              runtime digest binds its bytes; one byte of its `.comment` section changed in place, path, inode, size and
#              modification time kept: the next compile has another identity, and the entry recorded before is not kept
#   interposer an entry recorded with the system `libm.so.6`, then another `libm.so.6` (other bytes, same soname) first
#              on `LD_LIBRARY_PATH`: another identity, the entry not kept; without it again, the entry kept
#   admission  a copy of the toolchain, verified: a core `.olean` edited in place (size kept, its `.qcontrib` kept), then
#              unchanged sources rebuilt: no module is reused by any route (trace, cache, decision), with reason
#              `toolchain-unverified`; the same after `bin/lean` is replaced with `cp -p` of itself with one byte changed
#   prefixes   the same toolchain copied to two directories: a module that logs `IO.getEnv "LD_LIBRARY_PATH"` compiles
#              under both (uncacheable), and its twin that reads nothing of the environment keeps under the second
#   verify     `lean --verify-toolchain` passes on a copy of the toolchain, and fails once one byte of a core `.qcontrib`
#              changed
#   llvm       the files of a `lean-llvm` archive at the release paths: two archives with other bytes give two compiler
#              digests, one archive in two copies of the toolchain gives one
#   corerecord a copy of the toolchain keeps from the store; a copy whose core `.qcontrib` was edited with its manifest
#              line (the manifest replaced by a rename) is admitted but has another identity, and keeps nothing
#   coreoutput a copy whose core `.olean` was edited with its manifest lines (manifest renamed) is refused by full
#              verification (it derives compilerDigest again); with the digest rewritten too, it keeps nothing
fails=0
fail() { echo "FAILURE: $*"; fails=$((fails + 1)); }
mkdir -p work
WORK=$PWD/work
LEAN_ROOT=$(dirname "$(dirname "$(command -v lean)")")
echo "toolchain under test: $LEAN_ROOT"

pkg() {  # pkg DIR: a workspace whose module K reads nothing of its environment and whose module E logs LD_LIBRARY_PATH
  rm -rf "$1"; mkdir -p "$1/T"
  printf 'name = "t"\ndefaultTargets = ["T"]\n[[lean_lib]]\nname = "T"\nglobs = ["T.+"]\n' > "$1/lakefile.toml"
  printf 'def T.k : Nat := 1\n' > "$1/T/K.lean"
  printf 'import T.K\ndef T.k2 : Nat := T.k + 1\n' > "$1/T/K2.lean"
  printf '#eval show IO Unit from do IO.println (((← IO.getEnv "LD_LIBRARY_PATH").getD "").length != 0)\n' > "$1/T/E.lean"
}
# build TOOLCHAIN DIR CACHE NAME [ENV...]: `lake build -v` with TOOLCHAIN's `lake`, decisions in WORK/NAME.dec
build() {
  local tc=$1 dir=$2 cache=$3 name=$4; shift 4
  rm -f "$WORK/$name.dec"
  (cd "$dir" && env PATH="$tc/bin:$PATH" LAKE_CACHE_DIR="$cache" LAKE_ARTIFACT_CACHE=false \
    LAKE_USAGE_DECISIONS="$WORK/$name.dec" "$@" "$tc/bin/lake" build -v) > "$WORK/$name.log" 2>&1
}
verdict() { usage_decision "$WORK/$1.dec" "$2" verdict 2>/dev/null || echo none; }
rule() { usage_decision "$WORK/$1.dec" "$2" rule 2>/dev/null || echo none; }
expect() {  # expect NAME MODULE keep|compile [RULE]
  local v r; v=$(verdict "$1" "$2"); r=$(rule "$1" "$2")
  if [ "$v" = "$3" ] && { [ -z "${4:-}" ] || [ "$r" = "$4" ]; }; then echo "EXPECT ok: $1: $2 $v $r"
  else fail "$1: $2 is '$v' ($r), not $3${4:+ ($4)}"; fi
}
copy_toolchain() {  # copy_toolchain TO: a copy of the toolchain, its files new (no hard link shares the original's inodes)
  rm -rf "$1"; mkdir -p "$1"
  cp -a "$LEAN_ROOT/bin" "$LEAN_ROOT/lib" "$1/"
  for d in include share; do if [ -d "$LEAN_ROOT/$d" ]; then cp -a "$LEAN_ROOT/$d" "$1/"; fi; done
  "$1/bin/lean" --verify-toolchain > "$WORK/verify-$(basename "$1").log" 2>&1
}
# unloaded_byte FILE: the offset of a byte of the ELF file FILE that the dynamic loader never reads, the last letter of
# the section-header string table's own name (`.shstrtab`, in no loaded segment); -1 when FILE has none
unloaded_byte() {
  python3 -c 'import sys; b = open(sys.argv[1], "rb").read(); i = b.find(b".shstrtab\0"); print(i + 8 if i >= 0 else -1)' "$1"
}

echo "# ROW runtime"
LIBM=$(ldd "$(command -v lean)" | awk '/libm\.so\.6/ {print $3}')
if [ -z "$LIBM" ] || [ ! -f "$LIBM" ]; then fail "runtime: UNKNOWN: lean loads no libm.so.6 ($(ldd "$(command -v lean)" | tr '\n' ' '))"
else
  RT=$WORK/rtlib; mkdir -p "$RT"; cp "$LIBM" "$RT/libm.so.6"
  pkg "$WORK/rt"
  RTENV=(LAKE_LEAN_ENV=LD_LIBRARY_PATH LD_LIBRARY_PATH="$RT")
  build "$LEAN_ROOT" "$WORK/rt" "$WORK/rt-cache" rt0 "${RTENV[@]}" || fail "runtime: the first build failed"
  rm -rf "$WORK/rt/.lake/build"
  build "$LEAN_ROOT" "$WORK/rt" "$WORK/rt-cache" rt1 "${RTENV[@]}" || fail "runtime: the second build failed"
  expect rt1 T.K keep
  # one byte the loader never reads (`unloaded_byte`), changed in place, the modification time put back
  off=$(unloaded_byte "$RT/libm.so.6")
  if [ "$off" -lt 0 ]; then fail "runtime: UNKNOWN: no section-header string table in the copied libm"
  else
    stat -c '%i %s %Y' "$RT/libm.so.6" > "$WORK/rt-before"
    mt=$(stat -c '%y' "$RT/libm.so.6")
    printf '[' | dd of="$RT/libm.so.6" bs=1 seek="$off" conv=notrunc status=none
    touch -d "$mt" "$RT/libm.so.6"
    stat -c '%i %s %Y' "$RT/libm.so.6" > "$WORK/rt-after"
    cmp -s "$WORK/rt-before" "$WORK/rt-after" || fail "runtime: UNKNOWN: the in-place change moved the inode, size or time"
    rm -rf "$WORK/rt/.lake/build"
    build "$LEAN_ROOT" "$WORK/rt" "$WORK/rt-cache" rt2 "${RTENV[@]}" || fail "runtime: the build after the change failed"
    expect rt2 T.K compile no-entry
  fi
fi

echo "# ROW interposer"
# An entry recorded with the system `libm.so.6`; then the same workspace, emptied, built with another `libm.so.6`
# (other bytes, the same soname) first on the compile's `LD_LIBRARY_PATH`: another runtime digest, so another identity,
# and the entry is not kept. Control: emptied again and built without it, the entry is kept.
if [ -z "$LIBM" ] || [ ! -f "$LIBM" ]; then fail "interposer: UNKNOWN: lean loads no libm.so.6"
else
  IP=$WORK/iplib; mkdir -p "$IP"; cp "$LIBM" "$IP/libm.so.6"
  off=$(unloaded_byte "$IP/libm.so.6")
  if [ "$off" -lt 0 ]; then fail "interposer: UNKNOWN: no section-header string table in the copied libm"
  else
    printf '[' | dd of="$IP/libm.so.6" bs=1 seek="$off" conv=notrunc status=none
    cmp -s "$LIBM" "$IP/libm.so.6" && fail "interposer: UNKNOWN: the copy has the system library's bytes"
    pkg "$WORK/ip"
    build "$LEAN_ROOT" "$WORK/ip" "$WORK/ip-cache" ip0 || fail "interposer: the first build failed"
    rm -rf "$WORK/ip/.lake/build"
    build "$LEAN_ROOT" "$WORK/ip" "$WORK/ip-cache" ip1 LAKE_LEAN_ENV=LD_LIBRARY_PATH LD_LIBRARY_PATH="$IP" ||
      fail "interposer: the build with the other libm failed"
    expect ip1 T.K compile no-entry
    rm -rf "$WORK/ip/.lake/build"
    build "$LEAN_ROOT" "$WORK/ip" "$WORK/ip-cache" ip2 || fail "interposer: the build without it failed"
    expect ip2 T.K keep
  fi
fi

echo "# ROW admission"
TA=$WORK/tc-admit
copy_toolchain "$TA" || fail "admission: the copied toolchain does not verify: $(cat "$WORK/verify-tc-admit.log")"
pkg "$WORK/adm"
build "$TA" "$WORK/adm" "$WORK/adm-cache" adm0 || fail "admission: the first build failed: $(tail -n 20 "$WORK/adm0.log")"
CORE=$TA/lib/lean/Init/Core.olean
sz=$(stat -c %s "$CORE")
off=$((sz - 64))
printf '\x01' | dd of="$CORE" bs=1 seek="$off" conv=notrunc status=none
[ "$(stat -c %s "$CORE")" = "$sz" ] || fail "admission: UNKNOWN: the edit changed the size"
build "$TA" "$WORK/adm" "$WORK/adm-cache" adm1
if grep -qE '^(Replayed|Kept|Fetched) T\.' "$WORK/adm1.log"; then fail "admission: a module was reused after the core edit"; fi
grep -q 'toolchain-unverified' "$WORK/adm1.log" "$WORK/adm1.dec" 2>/dev/null ||
  fail "admission: no toolchain-unverified reason after the core edit: $(tail -n 10 "$WORK/adm1.log")"
# bin/lean replaced by a copy with one byte changed, its time kept (`cp -p`)
copy_toolchain "$TA" || fail "admission: the second copy does not verify"
build "$TA" "$WORK/adm" "$WORK/adm-cache" adm2 || fail "admission: the rebuild on a fresh copy failed"
cp -p "$TA/bin/lean" "$WORK/lean.copy"
lsz=$(stat -c %s "$WORK/lean.copy")
printf '\x00' | dd of="$WORK/lean.copy" bs=1 seek=$((lsz - 1)) conv=notrunc status=none
cp -p "$WORK/lean.copy" "$TA/bin/lean"
build "$TA" "$WORK/adm" "$WORK/adm-cache" adm3
if grep -qE '^(Replayed|Kept|Fetched) T\.' "$WORK/adm3.log"; then fail "admission: a module was reused after bin/lean changed"; fi
grep -q 'toolchain-unverified' "$WORK/adm3.log" "$WORK/adm3.dec" 2>/dev/null ||
  fail "admission: no toolchain-unverified reason after bin/lean changed: $(tail -n 10 "$WORK/adm3.log")"

echo "# ROW prefixes"
P1=$WORK/tc-p1 P2=$WORK/tc-p2
copy_toolchain "$P1" || fail "prefixes: the first copy does not verify"
copy_toolchain "$P2" || fail "prefixes: the second copy does not verify"
pkg "$WORK/pre1"
build "$P1" "$WORK/pre1" "$WORK/pre-cache" pre1 || fail "prefixes: the build under the first prefix failed"
pkg "$WORK/pre2"
build "$P2" "$WORK/pre2" "$WORK/pre-cache" pre2 || fail "prefixes: the build under the second prefix failed"
expect pre1 T.E compile
expect pre2 T.E compile
expect pre2 T.K keep
id1=$(usage_decision "$WORK/pre1.dec" T.K identity 2>/dev/null || echo none)
id2=$(usage_decision "$WORK/pre2.dec" T.K identity 2>/dev/null || echo none)
echo "T.K's identity under the two prefixes: $id1 / $id2"
[ "$id1" != none ] && [ "$id1" = "$id2" ] || fail "prefixes: T.K's identity differs between the two prefixes"

echo "# ROW verify"
TV=$WORK/tc-verify
copy_toolchain "$TV" || fail "verify: the copy does not verify: $(cat "$WORK/verify-tc-verify.log")"
# The cost of each path on this toolchain: a full verification (every file hashed, the identity's files normalized and
# compilerDigest derived again) and the stamp comparison a build runs (`admit`, no bytes read)
t0=$(date +%s%N)
"$TV/bin/lean" --verify-toolchain > "$WORK/verify-time.log" 2>&1 || fail "verify: a second full verification failed"
t1=$(date +%s%N)
lean --run ../compilerDigest/admit.lean "$TV" "$WORK/fb-verify" > "$WORK/admit-time.log" 2>&1 ||
  fail "verify: the stamp comparison failed: $(cat "$WORK/admit-time.log")"
t2=$(date +%s%N)
echo "verify: $(du -sh "$TV" | cut -f1) toolchain, $(wc -l < "$TV/lib/lean/compiler-digest.manifest") manifest lines:" \
  "full verification $(( (t1 - t0) / 1000000 )) ms, stamp comparison (lean --run, startup included) $(( (t2 - t1) / 1000000 )) ms"
QC=$TV/lib/lean/Init/Prelude.qcontrib
if [ ! -f "$QC" ]; then fail "verify: UNKNOWN: no core .qcontrib ($QC)"
else
  printf '\xff' | dd of="$QC" bs=1 seek=8 conv=notrunc status=none
  if "$TV/bin/lean" --verify-toolchain > "$WORK/verify-bad.log" 2>&1; then
    fail "verify: verification passed after a core .qcontrib changed"
  else echo "EXPECT ok: verify: refused: $(head -n 2 "$WORK/verify-bad.log")"; fi
fi

echo "# ROW corerecord"
# A copy of the toolchain keeps from the store the toolchain filled (it is verified again and has the same identity);
# a copy whose core contribution record was edited, its manifest line edited with it and the manifest replaced by a
# rename, is admitted (verification checks the files against that manifest) but has another compile identity
# (`coreContribDigest`), so nothing keeps. The edit changes the exact digest of one constant of `Init.Data.Float`, which
# T.K does not ask about, so that without the identity field the decision's answers would hold and it would keep.
TP=$WORK/tc-pristine TF=$WORK/tc-forged REC=lib/lean/Init/Data/Float.qcontrib
copy_toolchain "$TP" || fail "corerecord: the pristine copy does not verify: $(cat "$WORK/verify-tc-pristine.log")"
copy_toolchain "$TF" || fail "corerecord: the copy to forge does not verify: $(cat "$WORK/verify-tc-forged.log")"
pkg "$WORK/cr"
build "$LEAN_ROOT" "$WORK/cr" "$WORK/cr-cache" cr0 || fail "corerecord: the first build failed"
rm -rf "$WORK/cr/.lake/build"
build "$TP" "$WORK/cr" "$WORK/cr-cache" cr1 || fail "corerecord: the pristine copy's build failed"
if grep -q 'toolchain-unverified' "$WORK/cr1.log"; then fail "corerecord: UNKNOWN: the pristine copy was not admitted"; fi
expect cr1 T.K keep
if [ ! -f "$TF/$REC" ]; then fail "corerecord: UNKNOWN: no core record $REC"
else
  lean --run forge.lean "$TF/$REC" || fail "corerecord: the forge failed"
  python3 - "$TF" "$REC" <<'EOF' || fail "corerecord: the manifest edit failed"
import hashlib, os, sys
root, rel = sys.argv[1], sys.argv[2]
man = os.path.join(root, "lib/lean/compiler-digest.manifest")
sha = hashlib.sha256(open(os.path.join(root, rel), "rb").read()).hexdigest()
lines = open(man).read().split("\n")
n = 0
for i, l in enumerate(lines):
    f = l.split("\t")
    if len(f) == 3 and f[2] == rel:
        lines[i] = "\t".join([f[0], sha, f[2]])
        n += 1
assert n == 1, f"{n} manifest lines name {rel}"
tmp = man + ".forge"
open(tmp, "w").write("\n".join(lines))
os.replace(tmp, man)
print(f"manifest: {rel} now {sha[:16]}")
EOF
  rm -rf "$WORK/cr/.lake/build"
  build "$TF" "$WORK/cr" "$WORK/cr-cache" cr2 || fail "corerecord: the forged copy's build failed"
  if grep -q 'toolchain-unverified' "$WORK/cr2.log"; then
    fail "corerecord: UNKNOWN: the forged copy was not admitted, so the row shows nothing of the identity"
  fi
  expect cr2 T.K compile no-entry
fi

echo "# ROW coreoutput"
# A copy whose core output (in compilerDigest's projection) was edited, its manifest's exact and normalized lines
# rewritten to match and the manifest replaced by a rename: (a) with the manifest's digest kept, full verification
# derives compilerDigest from the normalized bytes, finds another digest and refuses the copy (`toolchain-unverified`);
# (b) with the digest line and the digest file rewritten to the new digest too, the copy is admitted but its
# compilerDigest, and so every identity, is another, and nothing keeps. The edited file is `Std.Data.HashMap`'s `.olean`,
# which T.K does not load, so the builds run whatever its bytes are.
DIGEST_PY="$(cd ../../../.. && pwd)/script/usage/compiler-digest.py"
CO=lib/lean/Std/Data/HashMap.olean
# forge_core TOOLCHAIN PATH [digest]: one byte of PATH flipped in place (the size kept), its manifest lines rewritten,
# with `digest` also the manifest's digest line and the digest file; the manifest replaced by a rename
forge_core() {
  python3 - "$DIGEST_PY" "$1" "$2" "${3:-}" <<'EOF'
import importlib.util, os, sys
script, root, rel, also_digest = sys.argv[1:5]
spec = importlib.util.spec_from_file_location("compiler_digest", script)
cd = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cd)
path = os.path.join(root, rel)
with open(path, "r+b") as f:
    f.seek(-1, 2)
    b = f.read(1)
    f.seek(-1, 2)
    f.write(bytes([b[0] ^ 1]))
man = os.path.join(root, cd.MANIFEST_FILE)
lines = open(man).read().split("\n")
githash = next(l.split("\t")[1] for l in lines if l.startswith("githash\t"))
githash = "" if githash == "-" else githash
norm, exact = cd.normalized_sha256(path, githash), cd.exact_sha256(path)
identity = {}
for i, l in enumerate(lines):
    f = l.split("\t")
    if len(f) == 3 and f[2] == rel:
        assert f[0] != "null", f"{rel} is not in the compiler's identity"
        lines[i] = "\t".join([norm, exact, rel])
for l in lines:
    f = l.split("\t")
    if len(f) == 3 and f[0] != "null":
        identity[f[2]] = f[0]
if also_digest:
    d = cd.digest_of(identity)
    lines = [("digest\t" + d if l.startswith("digest\t") else l) for l in lines]
    with open(os.path.join(root, cd.DIGEST_FILE) + ".forge", "w") as f:
        f.write(d + "\n")
    os.replace(os.path.join(root, cd.DIGEST_FILE) + ".forge", os.path.join(root, cd.DIGEST_FILE))
    print(f"digest rewritten to {d[:16]}")
open(man + ".forge", "w").write("\n".join(lines))
os.replace(man + ".forge", man)
print(f"forged {rel}: normalized {norm[:16]}")
EOF
}
TOA=$WORK/tc-core-a TOB=$WORK/tc-core-b
copy_toolchain "$TOA" || fail "coreoutput: copy a does not verify: $(cat "$WORK/verify-tc-core-a.log")"
copy_toolchain "$TOB" || fail "coreoutput: copy b does not verify: $(cat "$WORK/verify-tc-core-b.log")"
pkg "$WORK/co"
build "$LEAN_ROOT" "$WORK/co" "$WORK/co-cache" co0 || fail "coreoutput: the first build failed"
if [ ! -f "$TOA/$CO" ]; then fail "coreoutput: UNKNOWN: no core output $CO"
else
  forge_core "$TOA" "$CO" || fail "coreoutput: the forge (a) failed"
  OUT=$("$TOA/bin/lean" --verify-toolchain 2>&1) && rc=0 || rc=$?
  echo "verify (a): rc=$rc $OUT"
  [ "$rc" != 0 ] && grep -q "is not the compilerDigest of the files' normalized bytes" <<<"$OUT" ||
    fail "coreoutput: (a) verification did not refuse the forged core output: $OUT"
  rm -rf "$WORK/co/.lake/build"
  build "$TOA" "$WORK/co" "$WORK/co-cache" co1 || fail "coreoutput: the build with copy a failed"
  expect co1 T.K compile toolchain-unverified
  forge_core "$TOB" "$CO" digest || fail "coreoutput: the forge (b) failed"
  rm -rf "$WORK/co/.lake/build"
  build "$TOB" "$WORK/co" "$WORK/co-cache" co2 || fail "coreoutput: the build with copy b failed"
  if grep -q 'toolchain-unverified' "$WORK/co2.log"; then fail "coreoutput: UNKNOWN: copy b was not admitted"; fi
  expect co2 T.K compile no-entry
fi

echo "# ROW llvm"
# A release toolchain holds the files of a `lean-llvm` archive (script/prepare-llvm-linux.sh copies clang, ld.lld,
# llvm-ar, libLLVM and clang's headers into stage1's bin, lib and include). Two such archives with other bytes unpacked
# at the same paths give two compiler digests (the digest every stamp is, `compiler-digest.py digest` over the tree);
# the same archive unpacked into a second copy of the toolchain gives the first one's digest (the control).
DIGEST="$(cd ../../../.. && pwd)/script/usage/compiler-digest.py"
llvm_unpack() {  # llvm_unpack TOOLCHAIN VALUE: the files of an archive whose bytes VALUE sets, at the release paths
  mkdir -p "$1/bin" "$1/lib" "$1/include/clang"
  for f in bin/clang bin/ld.lld bin/llvm-ar lib/libLLVM.so.23.1 include/clang/stddef.h; do
    printf 'lean-llvm archive %s: %s\n' "$2" "$f" > "$1/$f"
  done
  chmod +x "$1/bin/clang" "$1/bin/ld.lld" "$1/bin/llvm-ar"
}
TL1=$WORK/tc-llvm1 TL2=$WORK/tc-llvm2
copy_toolchain "$TL1" || true
copy_toolchain "$TL2" || true
llvm_unpack "$TL1" a; llvm_unpack "$TL2" a
la=$(python3 "$DIGEST" digest "$TL1" 2>&1) || fail "llvm: digest failed: $la"
la2=$(python3 "$DIGEST" digest "$TL2" 2>&1) || fail "llvm: digest failed: $la2"
llvm_unpack "$TL1" b
lb=$(python3 "$DIGEST" digest "$TL1" 2>&1) || fail "llvm: digest failed: $lb"
echo "llvm: archive a ${la:0:16} (second copy ${la2:0:16}), archive b at the same paths ${lb:0:16}"
if [ "$la" = "$la2" ]; then echo "EXPECT ok: llvm: one archive in two copies gives one digest"
else fail "llvm: one archive in two copies gives two digests"; fi
if [ "$la" != "$lb" ]; then echo "EXPECT ok: llvm: two archives at the same paths give two digests"
else fail "llvm: two archives at the same paths give one digest"; fi

if [ $fails -gt 0 ]; then echo "FAILURE: $fails checks failed"; exit 1; fi
echo "the toolchain controls hold"
