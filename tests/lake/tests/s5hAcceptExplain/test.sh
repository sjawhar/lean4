#!/usr/bin/env bash
source ../common.sh

# S5h acceptance, scenarios 2 and 4: what `lake explain` and the records say about the planted pair, and the audit of
# its kept set. A proof-only edit of `T.tA`: `lake explain T.B` keeps B, B's trace asks `const T.tA sig` and no other
# field of `T.tA`, and A's contribution record gives `T.tA` the same `sig` digest before and after the edit and another
# `value` digest. `lake usage audit sample` compiles every kept module again and finds no part that differs; its
# control, one byte appended to B's kept `.ilean`, makes it report B as differing. A body edit of `T.myK`, which D
# unfolds: `lake explain T.D` compiles D on `const T.myK value`.

export LAKE_ARTIFACT_CACHE=false
rm -rf work
mkdir -p work
cd work
export LAKE_CACHE_DIR=$PWD/cache

cat > lakefile.toml <<'EOF'
name = "test"
defaultTargets = ["T"]
[[lean_lib]]
name = "T"
EOF
mkdir -p T
printf 'import T.B\nimport T.D\n' > T.lean
a() { printf 'namespace T\ntheorem tA : 2 + 2 = 4 := %s\ndef myK : Nat := %s\nend T\n' "$1" "$2" > T/A.lean; }
a rfl 3
printf 'import T.A\nnamespace T\ntheorem tB : 2 + 2 = 4 := tA\nend T\n' > T/B.lean
printf 'import T.A\nnamespace T\nexample : myK < 10 := by decide\n#reduce myK\nend T\n' > T/D.lean

lib=.lake/build/lib/lean/T
test_run build
test_run usage dump $lib/A.qcontrib > a0.dump
test_run usage dump $lib/B.qtrace > b0.dump

echo "# the planted edit: tA's proof"
a 'by decide' 3
test_out 'Kept T.B' explain T.B
test_run explain T.B --json
test_run build -v
test_run usage dump $lib/A.qcontrib > a1.dump
row() { grep -E "^const \[[a-z]+\] T\.$2 " "$1"; }
field() { sed -E "s/.* $1 ([0-9a-f]+).*/\1/"; }
echo "A's T.tA before: $(row a0.dump tA)"
echo "A's T.tA after:  $(row a1.dump tA)"
s0=$(row a0.dump tA | field sig); s1=$(row a1.dump tA | field sig)
v0=$(row a0.dump tA | field value); v1=$(row a1.dump tA | field value)
[ -n "$s0" ] && [ -n "$v0" ] || { echo "UNKNOWN: no T.tA row in A's record"; exit 1; }
test_exp "$s0" = "$s1"
test_exp "$v0" != "$v1"
echo "B's questions of T.tA:"
grep -E '^question [0-9]+: const T\.tA ' b0.dump
match_pat '^question [0-9]+: const T\.tA sig ' b0.dump
no_match_pat '^question [0-9]+: const T\.tA (semantic|exact|value) ' b0.dump

echo "# scenario 4: the audit of the kept set"
audit=$("$LAKE" usage audit sample --n 10 --seed 1 --json) || { echo "FAILURE: audit exits non-zero: $audit"; exit 1; }
echo "audit: $audit"
printf '%s' "$audit" | python3 -c 'import json, sys
a = json.load(sys.stdin)
sys.exit(0 if a["kept"] >= 2 and a["sampled"] == a["kept"] and a["differ"] == 0 else 1)' ||
  { echo "FAILURE: the audit sampled too few kept modules or found a difference"; exit 1; }
echo "# its control: B's kept .ilean with one byte more"
cp $lib/B.ilean B.ilean.saved
printf 'x' >> $lib/B.ilean
if "$LAKE" usage audit sample --n 10 --seed 1 > audit-control.out 2>&1; then
  cat audit-control.out; echo "FAILURE: the audit exits 0 with B's .ilean changed"; exit 1
fi
cat audit-control.out
match_pat '^audit: T\.B: differs: .*ilean' audit-control.out
cp B.ilean.saved $lib/B.ilean

echo "# a body edit D unfolds: myK"
a 'by decide' 4
test_out_pat '^Compiling T\.D: .*const T\.myK value' explain T.D
