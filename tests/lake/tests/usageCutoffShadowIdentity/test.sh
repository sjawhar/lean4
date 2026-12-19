#!/usr/bin/env bash
source ../common.sh

# With `LEAN_USAGE_SHADOW`, each compile also writes a `.shadow` beside its `.usage` and records, while it elaborates,
# the reads that the shadow records hold (`ModuleUsage.Shadow`): instance queries by their keys, reads of the module
# list and of modules' presence. None of that may change what a build does: the same sources built with the variable
# and without it give the same `.olean`, `.ilean`, `.c` and usage records (`.usepack`) byte for byte, the same
# heartbeat reports (`LEAN_HEARTBEAT_REPORT`: the heartbeats each command used, which decide where a command near its
# `maxHeartbeats` stops, and with it what the command produces), and the same decisions after an edit. The shadow
# records themselves are there and hold the reads.
#
# The package `p`: `P.A` declares a class `C` with an instance and `a`; `P.B` imports `P.A`, synthesizes `C Nat`, proves
# a lemma by `simp` and uses `a`; `P.D` imports `P.A` and `Lean` and builds a declaration from the size of the module
# list. The edit gives `a` another value.
./clean.sh
mkdir -p work && cd work
unset LAKE_ARTIFACT_CACHE LAKE_RESTORE_ARTIFACTS LEAN_USAGE_SHADOW LAKE_USAGE_CUTOFF_SHADOW_LOG
export LAKE_USAGE_CUTOFF=1 LAKE_CACHE_DIR= LAKE_USAGE_CUTOFF_TRACE=1 LEAN_HEARTBEAT_REPORT=1

# seta A -- replace `P/A.lean` (a new file, as a checkout writes it)
seta() {
  rm -f P/A.lean
  printf 'class C (α : Type) where\n  val : Nat\ninstance : C Nat := ⟨1⟩\ndef a : Nat := %s\n' "$1" > P/A.lean
}
# outputs DIR -- copy the build's compared outputs into DIR, keeping their paths
outputs() {
  rm -rf "$1" && mkdir -p "$1"
  (cd .lake/build && find . -type f \( -name '*.olean' -o -name '*.olean.*' -o -name '*.ilean' -o -name '*.c' \
    -o -name '*.ir' -o -name '*.usepack' -o -name '*.hbreport' \) -print0 | xargs -0 -I{} cp --parents {} "../../$1")
}
# decisions OUT -- the decision lines and the built and replayed modules of OUT, sorted
decisions() {
  grep -E 'usage cutoff: decision [^ ]+: |(Built|Replayed) P' "$1" | sed -E 's/^.*(usage cutoff|Built|Replayed)/\1/; s/ \([0-9.]+m?s\)$//' | sort
}
mkdir -p P
printf 'name = "p"\n[[lean_lib]]\nname = "P"\n' > lakefile.toml
printf 'import P.B\nimport P.D\n' > P.lean
printf 'import P.A\ndef b : Nat := C.val Nat + a\ntheorem tb (n : Nat) : n + 0 = n := by simp\n' > P/B.lean
printf 'import P.A\nimport Lean\nopen Lean Elab Command in\nrun_cmd do\n  let n := (← getEnv).allImportedModuleNames.size\n  elabCommand (← `(def d : Nat := $(quote n)))\n' > P/D.lean
seta 1

echo "# TEST: a cold build with and without LEAN_USAGE_SHADOW writes the same outputs"
test_run build P
outputs ../off-cold
seta 2
lake_out build -v P
decisions produced.out > ../off-edit.decisions
outputs ../off-edit
rm -rf .lake
seta 1
export LEAN_USAGE_SHADOW=1
test_run build P
outputs ../on-cold
test_cmd diff -r ../off-cold ../on-cold
# the reports were written, so the comparison above covered them exactly: each command's row, and the `<outside>` row
# (the check with the largest used/budget among checks whose ref has no position); P.B synthesizes instances, which the
# shadow records. A stated limit, for larger modules: a realization runs with no ref, under its declaration's options,
# on whichever thread asks first (`Lean.Meta.realizeConst`, `Lean.Environment.realizeValue`, which calls its heartbeat
# count non-deterministic), so a module whose realizations check heartbeats can show another `<outside>` row from run
# to run with the shadow off as well (`LockKitInline` of machcsl-riscv: 24495879, 24495868 and 24495566). There only
# the command rows and the outputs must be equal; here, with no such realization, the whole report must be.
test_exp -s ../off-cold/lib/lean/P/B.hbreport
test_exp -s ../on-cold/lib/lean/P/B.hbreport
match_text '<outside>' ../off-cold/lib/lean/P/B.hbreport
match_text '<outside>' ../on-cold/lib/lean/P/B.hbreport

echo "# TEST: the shadow records are written and hold the reads"
test_exp -s .lake/build/lib/lean/P/B.shadow
test_exp -s .lake/build/lib/lean/P/D.shadow
test_exp -s .lake/build/lib/lean/P/A.shadow
match_text '"version":1' .lake/build/lib/lean/P/B.shadow
# P.B synthesized `C Nat`: a query of class `C`; it read no module list
match_text '[["C"],"' .lake/build/lib/lean/P/B.shadow
match_text '"moduleList":false' .lake/build/lib/lean/P/B.shadow
# P.D read the module list
match_text '"moduleList":true' .lake/build/lib/lean/P/D.shadow
# P.A's own instance of `C`, for its importers
match_text '"instEntries":[[["C"],"' .lake/build/lib/lean/P/A.shadow

echo "# TEST: the same edit with LEAN_USAGE_SHADOW makes the same decisions and writes the same outputs"
seta 2
lake_out build -v P
decisions produced.out > ../on-edit.decisions
outputs ../on-edit
test_cmd diff -u ../off-edit.decisions ../on-edit.decisions
test_cmd diff -r ../off-edit ../on-edit

echo "# TEST (control): the comparison sees a difference between two modules' outputs"
test_cmd_fails cmp ../on-edit/lib/lean/P/A.olean ../on-edit/lib/lean/P/B.olean

cd ..
rm -rf work produced.out off-cold on-cold off-edit on-edit off-edit.decisions on-edit.decisions
