module

meta import Lean.Compiler.LCNF.Main
meta import Lean.Elab.Command
meta import Lean.Elab.Tactic.Basic
meta import Lean.Elab.ConfigEval.DeriveEvalExpr

/-!
An evaluation in a module whose code generation is postponed (`compiler.postponeCompile`, as in a
split module) compiles the postponed declarations it uses for good, so that later evaluations do not
compile them again. The compile of the evaluated definition runs inside `withoutModifyingEnv`, in the
evaluation and in its callers, which drops what that compile resumed: `#guard`
(`Lean.Meta.evalExpr`), `#eval` with its formatting (`Repr`), `run_tac` (`Lean.Elab.Term.evalTerm`)
and a configuration that `Lean.Elab.ConfigEval.evalMetaEval` evaluates keep it. An interrupt or a
runtime exception in that compile stops the evaluation; an ordinary failure is left to the
evaluation's own compile.
-/

set_option compiler.postponeCompile true

def viaGuard (n : Nat) : Nat := n + 1
def viaEval (n : Nat) : Nat := n + 2

structure Box where
  n : Nat

@[noinline] def renderBox (b : Box) : Std.Format := s!"Box {b.n}"

instance : Repr Box := ⟨fun b _ => renderBox b⟩

def viaRunTac (n : Nat) : Nat := n + 5
def viaConfig (n : Nat) : Nat := n + 6
def viaResume (n : Nat) : Nat := n + 7

/-- Whether the compilation of each of `names` is still postponed. -/
meta def postponed (names : List Lean.Name) : Lean.CoreM (List Bool) := do
  let s := Lean.Compiler.LCNF.postponedCompileDeclsExt.getState (← Lean.getEnv)
  return names.map s.contains

/-- info: [true, true, true, true, true] -/
#guard_msgs in
run_meta Lean.logInfo m!"{← postponed [``viaGuard, ``viaEval, ``renderBox, ``viaRunTac, ``viaConfig]}"

#guard viaGuard 1 == 2

/-- info: 3 -/
#guard_msgs in
#eval viaEval 1

/-- info: Box 1 -/
#guard_msgs in
#eval Box.mk 1

/-- info: Box 1 -/
#guard_msgs in
#eval Box.mk 1

def usesRunTac : Nat := by
  run_tac do
    if viaRunTac 1 != 6 then Lean.throwError "unexpected"
  run_tac do
    if viaRunTac 2 != 7 then Lean.throwError "unexpected"
  exact 0

/-- `viaConfig i`, evaluated as a configuration value. -/
meta unsafe def evalConfigUnsafe (i : Nat) : Lean.MetaM Nat :=
  Lean.Elab.ConfigEval.evalMetaEval Nat ``Nat none (Lean.mkApp (Lean.mkConst ``viaConfig) (Lean.mkNatLit i))

@[implemented_by evalConfigUnsafe]
meta opaque evalConfig (i : Nat) : Lean.MetaM Nat

run_meta do
  for i in [1, 2] do
    let n ← evalConfig i
    unless n == i + 6 do Lean.throwError m!"unexpected {n}"

/-- info: [false, false, false, false, false] -/
#guard_msgs in
run_meta Lean.logInfo m!"{← postponed [``viaGuard, ``viaEval, ``renderBox, ``viaRunTac, ``viaConfig]}"

/-- info: interrupt, runtime, suppressed -/
#guard_msgs in
run_meta do
  let saved ← Lean.resumePostponedCompilationRef.get
  let failures : List (Lean.CoreM Unit) :=
    [throw (.internal Lean.interruptExceptionId), Lean.throwMaxRecDepthAt .missing,
      Lean.throwError "ordinary"]
  let mut seen := #[]
  for failure in failures do
    Lean.resumePostponedCompilationRef.set fun _ => failure
    let r ← ((Lean.resumePostponedCompilation #[``viaResume]).run (← readThe Lean.Core.Context)
      (← getThe Lean.Core.State)).toBaseIO
    seen := seen.push <| match r with
      | .error ex => if ex.isInterrupt then "interrupt" else if ex.isRuntime then "runtime" else "error"
      | .ok _ => "suppressed"
  Lean.resumePostponedCompilationRef.set saved
  Lean.logInfo (String.intercalate ", " seen.toList)
