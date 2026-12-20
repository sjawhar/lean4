#!/usr/bin/env bash
# LINUX-2693, seal hardening: the planted control of the log-only design B′1 prototype (src/Lean/Elab/SealProto.lean).
# A compile counts only declarations it runs: `#eval`'s declaration, imported initializers, and the code-bearing names
# it used (the interpreter's resolutions, which include the handlers an import registers). Prints one
# `CASE <name>: PASS|FAIL` line per check; exits 1 if any fails.
#
# - K holds an `unsafe def` that `unsafeCast`s, behind a safe `@[implemented_by]` wrapper, and runs nothing: flagged=0.
#   N runs it with `#eval`: flagged=1, with K's declaration as the source. M imports K and runs nothing: flagged=0.
# - E evaluates with a witness that denotes its result type (`evalExpr Nat (mkConst ``Nat)`): flagged=0. F references
#   one whose witness does not (`let _f := @T.badImpl`), which reaches it without running it: flagged=1.
# - H runs G's `g2` with `#eval!`; `g2`'s value depends on a sorried theorem: the whole-value rule names `T.g2`.
# - Rule 4 (a) and (b): `T.endpoint` casts by a field of its argument (`cast b.h b.d`) and holds no sorry. P1 runs it on
#   `T.mkBad`, whose field is `sorry`: flagged=1, source `T.mkBad`, not `T.endpoint`. P2 runs it on `T.mkGood`: flagged=0.
# - Rule 4 (c): X adds an entry to the extension of X0 with `#eval!` of code that runs `T.endpoint T.mkBad`, so X's
#   compile is flagged and its marker is 1. N3 reads the extension's state, which holds X's entry: composed=1 with
#   stored=T.X, while its own run is clean (own=0). X2 adds an entry through clean code; N4 reads the extension with X2
#   alone imported: composed=0.
# - A registered handler counts as run in each importer: Xh declares a command elaborator whose closure holds
#   `T.mkBad`; N5 imports Xh and runs nothing else, and its run names Xh's handler.
unset LAKE_USAGE_CUTOFF_KEEP LAKE_USAGE_CUTOFF_TRACE
# the prototype reports only for a compile that writes a usage record, which the cutoff asks for
export LAKE_USAGE_CUTOFF=1
export LAKE_CACHE_DIR= LAKE_ARTIFACT_CACHE=false
rm -rf work && mkdir -p work/T && cd work
printf 'name = "t"\ndefaultTargets = ["T"]\n\n[[lean_lib]]\nname = "T"\n' > lakefile.toml
printf '%s\n' 'import T.K' 'import T.N' 'import T.M' 'import T.C' 'import T.E' 'import T.F' 'import T.G' 'import T.H' \
  'import T.A' 'import T.P1' 'import T.P2' 'import T.X0' 'import T.X' 'import T.X2' 'import T.N3' 'import T.N4' \
  'import T.Xh' 'import T.N5' > T.lean
printf 'unsafe def T.leakImpl (x : Nat) : Nat := unsafeCast x\n@[implemented_by T.leakImpl] opaque T.leak (x : Nat) : Nat\n' > T/K.lean
printf 'import T.K\n#eval T.leak 1\n' > T/N.lean
printf 'import T.K\ndef T.m : Nat := 2\n' > T/M.lean
printf 'def T.c : Nat := 3\n' > T/C.lean
printf 'theorem T.bad : False := sorry\ndef T.g2 (x : Nat) : Nat := (fun (_ : False) => x) T.bad\n' > T/G.lean
printf 'import T.G\n#eval! T.g2 1\n' > T/H.lean
printf 'import Lean\nopen Lean Meta\nunsafe def T.okImpl (e : Expr) : MetaM Nat := evalExpr Nat (mkConst ``Nat) e\n#eval T.okImpl (mkNatLit 1)\n' > T/E.lean
printf 'import Lean\nopen Lean Meta\nunsafe def T.badImpl (e : Expr) : MetaM String := evalExpr String (mkConst ``Nat) e\n#eval let _f := @T.badImpl; (0 : Nat)\n' > T/F.lean
cat > T/A.lean <<'LEAN'
structure T.Box where
  D : Type
  d : D
  h : D = Nat
def T.endpoint (b : T.Box) : Nat := cast b.h b.d
def T.mkBad : T.Box := ⟨Nat, 4, sorry⟩
def T.mkGood : T.Box := ⟨Nat, 5, rfl⟩
LEAN
printf 'import T.A\n#eval! T.endpoint T.mkBad\n' > T/P1.lean
printf 'import T.A\n#eval T.endpoint T.mkGood\n' > T/P2.lean
cat > T/X0.lean <<'LEAN'
import Lean
open Lean
initialize T.boxExt : SimplePersistentEnvExtension Nat (Array Nat) ←
  registerSimplePersistentEnvExtension { addEntryFn := Array.push, addImportedFn := fun as => as.foldl (· ++ ·) #[] }
LEAN
cat > T/X.lean <<'LEAN'
import T.X0
import T.A
open Lean Elab Command
#eval! show CommandElabM Unit from modifyEnv (T.boxExt.addEntry · (T.endpoint T.mkBad))
LEAN
cat > T/X2.lean <<'LEAN'
import T.X0
import T.A
open Lean Elab Command
#eval show CommandElabM Unit from modifyEnv (T.boxExt.addEntry · (T.endpoint T.mkGood))
LEAN
cat > T/Xh.lean <<'LEAN'
import T.X0
import T.A
open Lean Elab Command
elab "add_bad_h" : command => modifyEnv (T.boxExt.addEntry · (T.endpoint T.mkBad))
LEAN
printf 'import T.X0\nimport T.X\nopen Lean Elab Command\n#eval show CommandElabM Unit from do logInfo m!"{(T.boxExt.getState (← getEnv)).size}"\n' > T/N3.lean
printf 'import T.X0\nimport T.X2\nopen Lean Elab Command\n#eval show CommandElabM Unit from do logInfo m!"{(T.boxExt.getState (← getEnv)).size}"\n' > T/N4.lean
printf 'import T.Xh\ndef T.n5 : Nat := 1\n' > T/N5.lean
"${LAKE:-lake}" build -v > build.log 2>&1; rc=$?
echo "build exit $rc"
grep -E 'SEAL-B1( |-SRC|-STORED|-ERROR)' build.log || echo "no SEAL-B1 line in the build log"
grep -E '^error|: error' build.log | head -20
failed=0
check() { # NAME PATTERN
  if grep -qE "$2" build.log; then echo "CASE $1: PASS"; else echo "CASE $1: FAIL"; failed=1; fi
}
check n_flagged 'SEAL-B1 module=T\.N .*flagged=1 '
check n_source 'SEAL-B1-SRC module=T\.N src=T\.leakImpl .*why=uses unsafeCast'
check k_holds_not_run 'SEAL-B1 module=T\.K .*flagged=0 '
check m_clean 'SEAL-B1 module=T\.M .*flagged=0 '
check c_clean 'SEAL-B1 module=T\.C .*flagged=0 '
check e_checked_eval_clean 'SEAL-B1 module=T\.E .*flagged=0 '
check f_mismatched_eval 'SEAL-B1-SRC module=T\.F src=T\.badImpl .*evalExpr with a witness that does not denote'
check h_axiom_value 'SEAL-B1-SRC module=T\.H src=T\.g2 .*whole value depends on sorry'
check g_holds_not_run 'SEAL-B1 module=T\.G .*flagged=0 '
check p1_caller_value 'SEAL-B1-SRC module=T\.P1 src=T\.mkBad .*whole value depends on sorry'
if grep -qE 'SEAL-B1-SRC module=T\.P1 src=T\.endpoint ' build.log; then echo "CASE p1_endpoint_not_source: FAIL"; failed=1
else echo "CASE p1_endpoint_not_source: PASS"; fi
check p2_good_clean 'SEAL-B1 module=T\.P2 .*flagged=0 '
check x_marker 'SEAL-B1-STORED module=T\.X own=1 composed=1 '
check n3_stored 'SEAL-B1-STORED module=T\.N3 own=0 composed=1 .*stored=T\.X '
check x2_marker 'SEAL-B1-STORED module=T\.X2 own=0 composed=0 '
check n4_clean 'SEAL-B1-STORED module=T\.N4 own=0 composed=0 '
check n5_handler_runs 'SEAL-B1-SRC module=T\.N5 src=_aux_T_Xh_.* why=whole value depends on sorry'
exit $failed
