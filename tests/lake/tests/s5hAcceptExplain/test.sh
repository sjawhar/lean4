#!/usr/bin/env bash
source ../common.sh

# S5h acceptance, scenario 2: what `lake explain` and the records say about the planted pair. A proof-only edit of
# `T.tA`: `lake explain T.B` keeps B, B's trace asks `const T.tA sig` and no other field of `T.tA`, and A's contribution
# record gives `T.tA` the same `sig` digest before and after the edit and another `value` digest. A body edit of
# `T.myK`, which D unfolds: `lake explain T.D` compiles D on `const T.myK value`.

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
field() { sed -E "s/.* $2 ([0-9a-f]+).*/\1/"; }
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

echo "# a body edit D unfolds: myK"
a 'by decide' 4
test_out_pat '^Compiling T\.D: .*const T\.myK value' explain T.D
