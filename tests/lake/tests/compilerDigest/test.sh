#!/usr/bin/env bash
# The compiler identity of a built toolchain (`script/usage/compiler-digest.py`, C3 of doc/dev/usage-trace.md). On
# synthetic trees (`trees.py`): which differences move `compilerDigest` and which do not, each with a control, and the
# toolchain build's steps 2 to 5 with their checks. On the toolchain this test runs: `lib/lean/compiler-digest` holds
# one line of 64 hex digits, `lean --compiler-digest` prints it, the digest recomputed from the toolchain alone agrees
# with it and with every exact SHA-256 of the manifest, `lean --verify-toolchain` passes, and every `.olean` header,
# the toolchain's and one `lean` writes now, carries its first 40 hex digits. The toolchain this test runs is admitted
# as its build verified it, with no new verification, and so it is again after its configure runs again with no build
# (as a fast-loop try with only tests does, or a developer's `cmake` rerun), which writes no file of the toolchain whose
# bytes it keeps. On copies of a synthetic tree, the admission of a build (`Lean.Toolchain.admitVerifying`): a
# toolchain whose own `.verified` file cannot be written is verified into the fallback directory and admitted, admitted
# again from that file, and not admitted once a listed file is edited in place with its size and modification time
# kept; a writable one gets its own file and none in the fallback directory, and a manifest newer than its `.verified`
# file is verified again; a copy of a verified toolchain (other inodes) is verified again and admitted, and a copy one of
# whose files differs from the manifest is not; a toolchain whose `bin/lean` cannot run (so that verification cannot
# compare its `--usage-slices` with `lib/lean/usage-slices.json`) is not.
source ../common.sh

./clean.sh
trap ./clean.sh EXIT

mkdir -p work
ROOT=$(lean --print-prefix)
VERIFIED=$ROOT/lib/lean/compiler-digest.verified
admit() { lean --run admit.lean "$1" "$2"; }
ino() { stat -c %i "$1"; }
# of_this_copy: the `.verified` file's manifest line names the device and inode the manifest has now (the build that
# verified it wrote these files; a restored or copied tree has other inodes)
of_this_copy() {
  [ "$(sed -n 2p "$VERIFIED" | cut -f1,2 | tr '\t' ' ')" = "$(stat -L -c '%d %i' "$ROOT/lib/lean/compiler-digest.manifest")" ]
}
# admitted_as_built: the toolchain is admitted from the `.verified` file its build wrote, which stays as it was; on a
# tree restored or copied since (another inode of every file), the first admission verifies it again, and the file it
# writes then stays
admitted_as_built() {
  local before
  if ! of_this_copy; then
    echo "the toolchain's .verified file is another copy's: the first admission verifies it again"
    test_exp "$(admit "$ROOT" work/fb-tc)" = admitted
    of_this_copy || { echo "FAILURE: the admission did not verify the copy again"; exit 1; }
  fi
  before=$(ino "$VERIFIED")
  test_exp "$(admit "$ROOT" work/fb-tc)" = admitted
  test_exp "$(ino "$VERIFIED")" = "$before"
}
admitted_as_built
if [ -f "${BUILD_DIR:-}/CMakeCache.txt" ] && [ "$(realpath "$BUILD_DIR")" = "$(realpath "$ROOT")" ]; then
  cmake "$BUILD_DIR" > work/reconfigure.log 2>&1 || { tail -n 40 work/reconfigure.log; exit 1; }
  admitted_as_built
else
  echo "no configure of this toolchain's build in BUILD_DIR: the configure rerun is not checked"
fi

python3 trees.py

SCRIPT=../../../../script/usage/compiler-digest.py
DIGEST_FILE="$ROOT/lib/lean/compiler-digest"
test_exp -f "$DIGEST_FILE"
test_exp "$(wc -l < "$DIGEST_FILE")" = 1
grep -qxE '[0-9a-f]{64}' "$DIGEST_FILE"
DIGEST=$(cat "$DIGEST_FILE")
echo "compilerDigest $DIGEST"
test_exp "$(lean --compiler-digest)" = "$DIGEST"
test_exp "$(head -n1 "$ROOT/lib/lean/compiler-digest.manifest")" = "lean-compiler-digest-manifest 1"
python3 "$SCRIPT" check --run-lean "$ROOT"
lean --verify-toolchain
test_exp -f "$ROOT/lib/lean/compiler-digest.verified"
# C3's slice manifest (task 1.19): S1 registers no slice, the toolchain build wrote what `lean --usage-slices` prints,
# and the manifest lists the file. Control: a copy whose file lists a slice the binary does not register is refused by
# the publish check.
test_exp "$(lean --usage-slices)" = "[]"
test_cmd_eq "[]" cat "$ROOT/lib/lean/usage-slices.json"
grep -qP '\tlib/lean/usage-slices\.json$' "$ROOT/lib/lean/compiler-digest.manifest"
SL=$(mktemp -d "$PWD/work/slices-XXXXXX")
cp -a "$ROOT/bin" "$ROOT/lib" "$SL/"
for d in include share; do if [ -d "$ROOT/$d" ]; then cp -a "$ROOT/$d" "$SL/"; fi; done
printf '["S5a"]\n' > "$SL/lib/lean/usage-slices.json"
OUT=$(python3 "$SCRIPT" check --run-lean "$SL" 2>&1) && rc=0 || rc=$?
echo "$OUT" | grep -F 'usage-slices' || true
test_exp "$rc" = 1
grep -qF 'lib/lean/usage-slices.json holds ["S5a"], but bin/lean --usage-slices prints []' <<<"$OUT"
rm -rf "$SL"

stamp_of() { head -c 80 "$1" | tail -c 40; }
STAMP=${DIGEST:0:40}
test_exp "$(stamp_of "$ROOT/lib/lean/Init/Prelude.olean")" = "$STAMP"
test_exp "$(stamp_of "$ROOT/lib/lean/Lake.olean")" = "$STAMP"
# Step 4 read every toolchain module back: each `.olean` has its `.qcontrib` (a count over nothing is no pass)
OLEANS=$(find "$ROOT/lib/lean" -name '*.olean' | wc -l)
UNREAD=$(find "$ROOT/lib/lean" -name '*.olean' | while read -r o; do [ -f "${o%.olean}.qcontrib" ] || echo "$o"; done)
echo "toolchain modules: $OLEANS; without a .qcontrib: $(printf '%s' "$UNREAD" | grep -c . || true)"
test_exp "$OLEANS" -gt 100
test_exp -z "$UNREAD"
printf 'def x : Nat := 1\n' > work/X.lean
lean -o work/X.olean work/X.lean
test_exp "$(stamp_of work/X.olean)" = "$STAMP"

# Admission on copies of the synthetic tree `trees.py` built with a `bin/lean` that runs (`work/admit`): full
# verification runs the toolchain's own `bin/lean --usage-slices`
cp -a work/admit work/ro
# The toolchain's own `.verified` cannot be written, by root either: a directory holds its name
mkdir -p work/ro/lib/lean/compiler-digest.verified/x
test_exp "$(admit work/ro work/fb-ro)" = admitted
FALLBACK=$(ls work/fb-ro/*.verified)
test_exp "$(ls work/fb-ro | wc -l)" = 1
BEFORE=$(ino "$FALLBACK")
test_exp "$(admit work/ro work/fb-ro)" = admitted
test_exp "$(ino "$FALLBACK")" = "$BEFORE"
python3 - work/ro/lib/lean/Init/Prelude.olean <<'EOF'
import os, sys
p = sys.argv[1]
st = os.stat(p)
with open(p, "r+b") as f:
    f.seek(-1, 2)
    b = f.read(1)
    f.seek(-1, 2)
    f.write(bytes([b[0] ^ 1]))
os.utime(p, ns=(st.st_atime_ns, st.st_mtime_ns))
EOF
OUT=$(admit work/ro work/fb-ro) && rc=0 || rc=$?
echo "$OUT"
test_exp "$rc" = 1
grep -q 'Init/Prelude.olean: its stamp differs' <<<"$OUT"
cp -a work/admit work/rw
test_exp "$(admit work/rw work/fb-rw)" = admitted
test_exp -f work/rw/lib/lean/compiler-digest.verified
test_exp ! -e work/fb-rw
OWN=$(ino work/rw/lib/lean/compiler-digest.verified)
touch work/rw/lib/lean/compiler-digest.manifest
test_exp "$(admit work/rw work/fb-rw)" = admitted
test_exp "$(ino work/rw/lib/lean/compiler-digest.verified)" != "$OWN"
# A copy of a verified toolchain (`cp -a`, as an unpacked archive or a restored image is) carries the `.verified` file
# of the files it was copied from, with their inodes: it is verified again, as an install is, and admitted (before,
# it stayed `unverified` on the manifest's stamp until `lean --verify-toolchain` ran). A copy whose file differs from
# the manifest is not admitted, on its bytes; an edit in place of a verified copy is not, on its stamp (above).
cp -a work/rw work/rw-copy
COPIED=$(ino work/rw-copy/lib/lean/compiler-digest.verified)
test_exp "$(admit work/rw-copy work/fb-copy)" = admitted
test_exp "$(ino work/rw-copy/lib/lean/compiler-digest.verified)" != "$COPIED"
test_exp "$(admit work/rw-copy work/fb-copy)" = admitted
cp -a work/rw work/rw-bad
python3 - work/rw-bad/lib/lean/Init/Prelude.olean <<'EOF'
import os, sys
p = sys.argv[1]
st = os.stat(p)
with open(p, "r+b") as f:
    f.seek(-1, 2)
    b = f.read(1)
    f.seek(-1, 2)
    f.write(bytes([b[0] ^ 1]))
os.utime(p, ns=(st.st_atime_ns, st.st_mtime_ns))
EOF
OUT=$(admit work/rw-bad work/fb-bad) && rc=0 || rc=$?
echo "$OUT"
test_exp "$rc" = 1
grep -q "Init/Prelude.olean: its bytes differ from the manifest's exact SHA-256" <<<"$OUT"
# A toolchain whose `bin/lean` cannot run is not admitted: its slices cannot be read (the crafted ELF of `work/built`)
cp -a work/built work/norun
OUT=$(admit work/norun work/fb-norun) && rc=0 || rc=$?
echo "$OUT"
test_exp "$rc" = 1
grep -qF 'work/norun/bin/lean: `--usage-slices` did not run' <<<"$OUT"
