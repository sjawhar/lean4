#!/usr/bin/env bash
# The compiler identity of a built toolchain (`script/usage/compiler-digest.py`, C3 of doc/dev/usage-trace.md). On
# synthetic trees (`trees.py`): which differences move `compilerDigest` and which do not, each with a control, and the
# toolchain build's steps 2 to 5 with their checks. On the toolchain this test runs: `lib/lean/compiler-digest` holds
# one line of 64 hex digits, `lean --compiler-digest` prints it, the digest recomputed from the toolchain alone agrees
# with it and with every exact SHA-256 of the manifest, `lean --verify-toolchain` passes, and every `.olean` header,
# the toolchain's and one `lean` writes now, carries its first 40 hex digits.
source ../common.sh

./clean.sh
trap ./clean.sh EXIT

python3 trees.py

ROOT=$(lean --print-prefix)
SCRIPT=../../../../script/usage/compiler-digest.py
DIGEST_FILE="$ROOT/lib/lean/compiler-digest"
test_exp -f "$DIGEST_FILE"
test_exp "$(wc -l < "$DIGEST_FILE")" = 1
grep -qxE '[0-9a-f]{64}' "$DIGEST_FILE"
DIGEST=$(cat "$DIGEST_FILE")
echo "compilerDigest $DIGEST"
test_exp "$(lean --compiler-digest)" = "$DIGEST"
test_exp "$(head -n1 "$ROOT/lib/lean/compiler-digest.manifest")" = "lean-compiler-digest-manifest 1"
python3 "$SCRIPT" check "$ROOT"
lean --verify-toolchain
test_exp -f "$ROOT/lib/lean/compiler-digest.verified"

stamp_of() { head -c 80 "$1" | tail -c 40; }
STAMP=${DIGEST:0:40}
test_exp "$(stamp_of "$ROOT/lib/lean/Init/Prelude.olean")" = "$STAMP"
test_exp "$(stamp_of "$ROOT/lib/lean/Lake.olean")" = "$STAMP"
mkdir -p work
printf 'def x : Nat := 1\n' > work/X.lean
lean -o work/X.olean work/X.lean
test_exp "$(stamp_of work/X.olean)" = "$STAMP"
