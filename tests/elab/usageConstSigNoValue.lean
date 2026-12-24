import Lean
open Lean

/-! `Environment.findConstSig?`, the public reader of a constant's statement, records a read of the statement alone
(C1 row 1 field `sig`), so its result must hold no value: a metaprogram that calls it cannot name one. Each use of a
value below fails to elaborate. -/

example (env : Environment) : Option Expr := (env.findConstSig? ``Nat.add).bind (·.value?)

example (env : Environment) : Option ConstantInfo := (env.findConstSig? ``Nat.add).map (·.toConstantInfo)

example (env : Environment) : Option Expr := (env.findConstSig? ``Nat.add).bind fun s =>
  match s.data? with
  | some (.defn _ _ _) => some s.toConstantVal.type
  | _ => none

/-- The statement it gives: the type, and a definition's hints. -/
def statementOf (env : Environment) (n : Name) : Option (Expr × Option ReducibilityHints) :=
  (env.findConstSig? n).map fun s => (s.toConstantVal.type, match s.data? with
    | some (.defn hints _ _) => some hints
    | _ => none)

#eval show CoreM Bool from do return (statementOf (← getEnv) ``Nat.add).isSome
