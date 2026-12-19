#!/usr/bin/env bash
source ../common.sh

# The precise rules of the shadow log (`Lake.Module.shadowVerdicts`): for each case, a package `p` is built with
# `LEAN_USAGE_SHADOW`, so that each compile writes its shadow record, then edited and built again with
# `LAKE_USAGE_CUTOFF_SHADOW_LOG`. Each case checks what the closure rule (`b1`) and it with the instance rule (`b1b2`)
# decide for `P.B`, whose real decision is a compile in every case:
#
# - precision controls, which a rule must keep: a new import of a module whose names `P.B` never looked up
#   (`cl_add_unrelated`, b1), and a new instance of a class `P.B` queried, for another head (`in_other_head`, b1b2);
# - soundness plants, which no rule may keep: a new module providing a name `P.B` looked up and did not find
#   (`cl_add_missed_name`), a new module in a closure whose size `P.B` read (`cl_list_size`), a new instance that a
#   query reached through an outParam (`in_outparam_new`), and a new or changed initializer in a module `P.B` imports
#   and uses nothing of (`init_unused`, `init_body`);
# - the comparison of a kept module's outputs with its compile (`Module.checkShadowSnapshot`): a forced keep of a module
#   whose compile changes its `.olean` (`forced_olean`) or fails (`forced_fails`) must say `shadow_false_keep`, and a
#   forced keep whose compile writes the same outputs (`forced_equal`), and the precision controls, must not.
./clean.sh
unset LAKE_ARTIFACT_CACHE LAKE_RESTORE_ARTIFACTS LAKE_USAGE_CUTOFF_SHADOW_LOG LAKE_USAGE_CUTOFF_SHADOW_FORCE
export LAKE_USAGE_CUTOFF=1 LAKE_CACHE_DIR= LEAN_USAGE_SHADOW=1

# put FILE TEXT -- replace FILE (a new file, as a checkout writes it)
put() { rm -f "$1"; printf '%s' "$2" > "$1"; }

# run_case NAME [FORCE] -- build NAME_s0 cold, apply NAME_s1, build again with the shadow log (and FORCE forced);
# leaves the log in NAME.jsonl and the build's output in produced.out
run_case() {
  echo "# CASE $1"
  rm -rf "work-$1" && mkdir -p "work-$1/P" && pushd "work-$1" > /dev/null
  printf 'name = "p"\n[[lean_lib]]\nname = "P"\n' > lakefile.toml
  "$1_s0"
  test_run build P
  "$1_s1"
  rm -f "../$1.jsonl"
  LAKE_USAGE_CUTOFF_SHADOW_LOG="$PWD/../$1.jsonl" LAKE_USAGE_CUTOFF_SHADOW_FORCE="${2:-}" lake_out build -v P || true
  cp produced.out "../$1.out"
  popd > /dev/null
}
# decision NAME MODULE -- MODULE's decision line in NAME.jsonl
decision() { grep -F "\"module\":\"$2\"" "$1.jsonl" | grep -vF '"oracle"' > "$1.$2.decision"; echo "$1.$2.decision"; }
# oracle NAME MODULE -- MODULE's comparison line in NAME.jsonl
oracle() { grep -F "\"module\":\"$2\"" "$1.jsonl" | grep -F '"oracle"' > "$1.$2.oracle"; echo "$1.$2.oracle"; }

cl_add_unrelated_s0() {
  put P.lean $'import P.B\nimport P.C\n'
  put P/A.lean $'def a : Nat := 1\n'
  put P/B.lean $'import P.A\ndef b : Nat := a + 1\n'
  put P/C.lean $'def cUnrelated : Nat := 5\n'
}
cl_add_unrelated_s1() { put P/A.lean $'import P.C\ndef a : Nat := 1\n'; }

cl_add_missed_name_s0() {
  put P.lean $'import P.B\nimport P.C\n'
  put P/A.lean $'def a : Nat := 1\n'
  put P/B.lean $'import P.A\nimport Lean\nopen Lean Elab Command in\nrun_cmd do\n  let v := if (← getEnv).contains `cMissed then 2 else 1\n  elabCommand (← `(def b : Nat := $(quote v)))\n'
  put P/C.lean $'def cMissed : Nat := 5\n'
}
cl_add_missed_name_s1() { put P/A.lean $'import P.C\ndef a : Nat := 1\n'; }

cl_list_size_s0() {
  put P.lean $'import P.B\nimport P.C\n'
  put P/A.lean $'def a : Nat := 1\n'
  put P/B.lean $'import P.A\nimport Lean\nopen Lean Elab Command in\nrun_cmd do\n  let n := (← getEnv).allImportedModuleNames.size\n  elabCommand (← `(def b : Nat := $(quote n)))\n'
  put P/C.lean $'def cUnrelated : Nat := 5\n'
}
cl_list_size_s1() { put P/A.lean $'import P.C\ndef a : Nat := 1\n'; }

in_other_head_s0() {
  put P.lean $'import P.B\n'
  put P/A.lean $'class C (α : Type) where\n  val : Nat\ninstance : C Nat := ⟨1⟩\n'
  put P/B.lean $'import P.A\ndef b : Nat := C.val Nat\n'
}
in_other_head_s1() { put P/A.lean $'class C (α : Type) where\n  val : Nat\ninstance : C Nat := ⟨1⟩\ninstance : C String := ⟨2⟩\n'; }

in_outparam_new_s0() {
  put P.lean $'import P.B\n'
  put P/A.lean $'class D (α : Type) (β : outParam Type) where\n  val : β\ninstance : D Nat Nat := ⟨1⟩\n'
  put P/B.lean $'import P.A\ndef b := D.val Nat\n#eval b\n'
}
in_outparam_new_s1() {
  put P/A.lean $'class D (α : Type) (β : outParam Type) where\n  val : β\ninstance : D Nat Nat := ⟨1⟩\n@[instance 2000] def dHigh : D Nat Nat := ⟨5⟩\n'
}

init_files() {
  put P.lean $'import P.B\n'
  put P/X.lean $'import Lean\nopen Lean Elab Term\ninitialize hookRef : IO.Ref Nat ← IO.mkRef 0\nelab "readref" : term => do return toExpr (← hookRef.get)\n'
  put P/B.lean $'import P.X\nimport P.S\ndef n : Nat := readref\n#eval n\n'
}
init_unused_s0() { init_files; put P/S.lean $'import P.X\ndef s : Nat := 0\n'; }
init_unused_s1() { put P/S.lean $'import P.X\ndef s : Nat := 0\ninitialize hookRef.set 2\n'; }
init_body_s0() { init_files; put P/S.lean $'import P.X\ndef s : Nat := 0\ninitialize hookRef.set 2\n'; }
init_body_s1() { put P/S.lean $'import P.X\ndef s : Nat := 0\ninitialize hookRef.set 3\n'; }

forced_olean_s0() {
  put P.lean $'import P.B\n'
  put P/A.lean $'def a : Nat := 1\n'
  put P/B.lean $'import P.A\ndef b : Nat := a + 1\n'
}
forced_olean_s1() { put P/A.lean $'def a : Nat := 2\n'; }
forced_fails_s0() { forced_olean_s0; }
forced_fails_s1() { put P/A.lean $'def a : String := "x"\n'; }
forced_equal_s0() {
  put P.lean $'import P.B\nimport P.C\n'
  put P/A.lean $'def a : Nat := 1\n'
  put P/B.lean $'import P.A\ndef b : Nat := a + 1\n'
  put P/C.lean $'def cUnrelated : Nat := 5\n'
}
forced_equal_s1() { put P/A.lean $'import P.C\ndef a : Nat := 1\n'; }

# drop_key PACK -- PACK without its `.usekey` part, as Lake leaves a module whose key it withheld (`Lake.UsagePack`:
# the header `lake-usepack 1 k=SIZE:DIGEST u=... v=...`, then the key, the `.usage` and the `.resolved`)
drop_key() {
  local header k
  header=$(head -n 1 "$1")
  k=${header#* k=}; k=${k%% *}
  [ "$k" = - ] && return 0
  { printf '%s\n' "${header/ k=$k / k=- }"; tail -c +$(( ${#header} + 2 + ${k%%:*} )) "$1"; } > "$1.tmp"
  mv "$1.tmp" "$1"
}
cl_add_unrelated_modsys_s0() {
  put P.lean $'import P.B\nimport P.D\n'
  put P/A.lean $'import P.C\ndef a : Nat := 1\n'
  put P/B.lean $'import P.A\ndef b : Nat := a + 1\n'
  put P/C.lean $'module\n\npublic def cUnrelated : Nat := 5\n'
  put P/D.lean $'def dUnrelated : Nat := 6\n'
}
cl_add_unrelated_modsys_s1() {
  drop_key .lake/build/lib/lean/P/C.usepack
  put P/A.lean $'import P.C\nimport P.D\ndef a : Nat := 1\n'
}

echo "# TEST: precision controls: the rules keep what they replace"
run_case cl_add_unrelated
d=$(decision cl_add_unrelated P.B)
match_text '"real":"compile"' "$d"
match_text '"b1":{"keep":true' "$d"
o=$(oracle cl_add_unrelated P.B)
match_text '"shadow_false_keep":false' "$o"
match_text '"forced":false' "$o"

# A module-system file's record is its own `.usage`, which its importers read without a key. `P.C` is one, in `P.B`'s
# closure from the start and unchanged, with its key withheld (as Lake withheld the keys of machcsl-riscv's Batteries
# modules); the edit adds an unrelated module. The closure rule binds `P.C`'s shadow record to its `.usage` as importers
# do, so `P.C` is no reason to compile.
run_case cl_add_unrelated_modsys
match_text 'k=-' <(head -n 1 work-cl_add_unrelated_modsys/.lake/build/lib/lean/P/C.usepack)
d=$(decision cl_add_unrelated_modsys P.B)
match_text '"real":"compile"' "$d"
match_text '"b1":{"keep":true' "$d"
o=$(oracle cl_add_unrelated_modsys P.B)
match_text '"shadow_false_keep":false' "$o"

run_case in_other_head
d=$(decision in_other_head P.B)
match_text '"real":"compile"' "$d"
match_text '["instances","the instances of C in its closure changed"]' "$d"
match_text '"b1":{"keep":false' "$d"
match_text '"b1b2":{"keep":true' "$d"
o=$(oracle in_other_head P.B)
match_text '"shadow_false_keep":false' "$o"

echo "# TEST: soundness plants: no rule keeps them"
for c in cl_add_missed_name cl_list_size in_outparam_new init_unused init_body; do
  run_case "$c"
  d=$(decision "$c" P.B)
  match_text '"real":"compile"' "$d"
  match_text '"b1":{"keep":false' "$d"
  match_text '"b1b2":{"keep":false' "$d"
  test_cmd test ! -s "$(oracle "$c" P.B)"
done

echo "# TEST: the comparison reports a forced keep whose compile changes the .olean or fails"
run_case forced_olean P.B
o=$(oracle forced_olean P.B)
match_text '"forced":true' "$o"
match_text '"shadow_false_keep":true' "$o"
match_text '"olean"' "$o"
run_case forced_fails P.B
o=$(oracle forced_fails P.B)
match_text '"shadow_false_keep":true' "$o"
match_text '"outcome":"the compile failed"' "$o"

echo "# TEST: the comparison stays quiet on a forced keep whose compile writes the same outputs"
run_case forced_equal P.B
o=$(oracle forced_equal P.B)
match_text '"forced":true' "$o"
match_text '"shadow_false_keep":false' "$o"
match_text '"diffs":[]' "$o"

rm -rf work-* ./*.jsonl ./*.out ./*.decision ./*.oracle produced.out
