module

meta import Lean.Compiler.LCNF.Main
meta import Lean.Elab.Command

/-!
An evaluation in a module whose code generation is postponed (`compiler.postponeCompile`, as in a
split module) compiles the postponed declarations it uses for good, so that later evaluations do not
compile them again: `#guard` (`Lean.Meta.evalExpr`) and `#eval` compile their auxiliary definition
inside `withoutModifyingEnv`, which drops what that compile resumed.
-/

set_option compiler.postponeCompile true

def viaGuard (n : Nat) : Nat := n + 1
def viaEval (n : Nat) : Nat := n + 2

/-- Whether the compilation of each of `names` is still postponed. -/
meta def postponed (names : List Lean.Name) : Lean.CoreM (List Bool) := do
  let s := Lean.Compiler.LCNF.postponedCompileDeclsExt.getState (← Lean.getEnv)
  return names.map s.contains

/-- info: [true, true] -/
#guard_msgs in
run_meta Lean.logInfo m!"{← postponed [``viaGuard, ``viaEval]}"

#guard viaGuard 1 == 2

/-- info: 3 -/
#guard_msgs in
#eval viaEval 1

/-- info: [false, false] -/
#guard_msgs in
run_meta Lean.logInfo m!"{← postponed [``viaGuard, ``viaEval]}"
