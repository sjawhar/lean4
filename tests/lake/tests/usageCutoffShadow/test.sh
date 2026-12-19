#!/usr/bin/env bash
source ../common.sh

# With `LAKE_USAGE_CUTOFF_SHADOW_LOG`, each decision of the usage cutoff appends one JSON line to that file
# (`Module.logUsageShadow`): the module, its verdict and reason, and every check that fails, not only the first
# (`Module.usageChecks` with `all`). The decisions themselves are those of a build without the variable.
#
# The package `p`: `P.B` imports `P.A` and uses `a`; `P.C` defines `c`. The closure edit gives `a` another value and
# makes `P.A` import `P.C`, so that `P.B`'s first failing check is its closure and a later one is the constant `a`; the
# unrelated edit gives `u`, which nothing uses, another value, so that `P.B` is decided and kept.
./clean.sh
mkdir -p work && cd work
unset LAKE_ARTIFACT_CACHE LAKE_RESTORE_ARTIFACTS LAKE_USAGE_CUTOFF_SHADOW_LOG
export LAKE_USAGE_CUTOFF=1 LAKE_CACHE_DIR= LAKE_USAGE_CUTOFF_TRACE=1

# seta IMPORT A U -- replace `P/A.lean` (a new file, as a checkout writes it), importing `P.C` if IMPORT is 1
seta() {
  rm -f P/A.lean
  { if [ "$1" = 1 ]; then printf 'import P.C\n'; fi
    printf 'def a : Nat := %s\ndef u : Nat := %s\n' "$2" "$3"; } > P/A.lean
}
# decisions OUT -- the decision lines of OUT, sorted: jobs finish in no fixed order
decisions() {
  grep -E 'usage cutoff: decision [^ ]+: |(Built|Replayed) P' "$1" | sed -E 's/^.*(usage cutoff|Built|Replayed)/\1/; s/ \([0-9.]+m?s\)$//' | sort
}
mkdir -p P
printf 'name = "p"\n[[lean_lib]]\nname = "P"\n' > lakefile.toml
printf 'import P.B\n' > P.lean
printf 'import P.A\ndef b : Nat := a + 1\n' > P/B.lean
printf 'def c : Nat := 5\n' > P/C.lean
seta 0 1 0
test_run build P P.C

echo "# TEST: without the variable no decision writes a shadow line"
seta 0 1 1
test_out 'usage cutoff: decision P.B: upToDate' build -v P
test_exp ! -e shadow.jsonl

echo "# TEST: an unrelated edit: P.B's line says upToDate and lists no failure"
export LAKE_USAGE_CUTOFF_SHADOW_LOG=$PWD/shadow.jsonl
seta 0 1 2
test_out 'usage cutoff: decision P.B: upToDate' build -v P
test_cmd grep -F '"module":"P.B"' shadow.jsonl
grep -F '"module":"P.B"' shadow.jsonl > b.jsonl
test_cmd test "$(wc -l < b.jsonl)" -eq 1
match_text '"failures":[]' b.jsonl
match_text '"real":"upToDate"' b.jsonl
# P.A's own edit: its line names its local inputs, the first and the only check about it that can fail here
grep -F '"module":"P.A"' shadow.jsonl > a.jsonl
match_text '"real":"compile"' a.jsonl
match_text '["localInputs","its local inputs changed"]' a.jsonl
rm shadow.jsonl

echo "# TEST: the closure edit: P.B's line names the closure first and also the changed constant"
seta 1 2 2
lake_out build -v P
decisions produced.out > shadowed.out
match_text 'usage cutoff: decision P.B: compile: its import closure changed' produced.out
grep -F '"module":"P.B"' shadow.jsonl > b.jsonl
test_cmd test "$(wc -l < b.jsonl)" -eq 1
match_text '"real":"compile"' b.jsonl
match_text '"reason":"its import closure changed' b.jsonl
match_text '"complete":true' b.jsonl
match_text '["used","a constant it used, a, changed meaning"]' b.jsonl
# the reason the build gives is the first failure the line lists
match_pat '"failures":\[\["(directImport|closureHash)","its import closure changed' b.jsonl
rm shadow.jsonl

echo "# TEST: the same edit without the variable makes the same decisions"
unset LAKE_USAGE_CUTOFF_SHADOW_LOG
seta 0 1 2
test_run build P
seta 1 2 2
lake_out build -v P
decisions produced.out > unshadowed.out
test_cmd diff -u unshadowed.out shadowed.out
test_exp ! -e shadow.jsonl

cd ..
rm -rf work produced.out
