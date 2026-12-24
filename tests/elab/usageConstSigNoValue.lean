import Lean
open Lean

/-! `Environment.findConstSig?`, the public reader of a constant's statement, records a read of the statement alone
(C1 row 1 field `sig`), so its result must hold no value: a metaprogram that calls it cannot name one. Each use of a
value below fails to elaborate. -/

/--
error: Invalid field `value?`: The environment does not contain `Lean.ConstSig.value?`, so it is not possible to project the field `value?` from an expression
  x✝
of type `ConstSig`
-/
#guard_msgs in
example (env : Environment) : Option Expr := (env.findConstSig? ``Nat.add).bind (·.value?)

/--
error: Invalid field `toConstantInfo`: The environment does not contain `Lean.ConstSig.toConstantInfo`, so it is not possible to project the field `toConstantInfo` from an expression
  x✝
of type `ConstSig`
-/
#guard_msgs in
example (env : Environment) : Option ConstantInfo := (env.findConstSig? ``Nat.add).map (·.toConstantInfo)

/-- The statement it gives: the type, and a definition's hints. -/
def statementOf (env : Environment) (n : Name) : Option (Expr × Option ReducibilityHints) :=
  (env.findConstSig? n).map fun s => (s.toConstantVal.type, match s.data? with
    | some (.defn hints _ _) => some hints
    | _ => none)

/-- info: true -/
#guard_msgs in
#eval show CoreM Bool from do return (statementOf (← getEnv) ``Nat.add).isSome
