import Std.Tactic.BVDecide
import Lean

/-!
The axioms of `native_decide` and `bv_decide` are named by their statements (`nativeEqTrue`), and
the definitions in a `bv_decide` statement by their values, not by counters: another native proof
before one in the same declaration leaves its axiom's name as it was, and two native proofs of one
statement in a declaration share one axiom.
-/

open Lean Elab Command Meta

set_option Elab.async false

/--
Elaborates `cmd`, which declares `t`, in a copy of the environment, and returns each native axiom
of `t` with its statement, the `bv_decide` definitions of `t` in it unfolded.
-/
def nativeAxiomsOf (cmd : TSyntax `command) : CommandElabM (Array (Name × Expr)) :=
  withoutModifyingEnv do
    elabCommand cmd
    liftTermElabM do
      let axs ← collectAxioms `t
      axs.filterMapM fun a => do
        unless a.getPrefix.getPrefix == `t._native do return none
        let ty := (← getConstInfo a).type
        return some (a, ← deltaExpand ty (·.getPrefix == `t))

/--
Checks that `two`'s `t`, which has another native proof before the one of `one`'s `t`, gives the
latter's axiom the same name.
-/
def checkKept (one two : TSyntax `command) : CommandElabM Unit := do
  let #[(a, ty)] ← nativeAxiomsOf one | throwError "expected one native axiom"
  let axs ← nativeAxiomsOf two
  unless axs.size == 2 do throwError m!"expected two native axioms, got {axs.map (·.1)}"
  let some (b, _) := axs.find? (·.2 == ty) | throwError m!"no axiom of {axs.map (·.1)} states {ty}"
  if a == b then logInfo "kept" else logInfo m!"renamed: {a} became {b}"

/-- Logs how many native axioms `cmd`'s `t` has. -/
def countAxioms (cmd : TSyntax `command) : CommandElabM Unit := do
  logInfo m!"{(← nativeAxiomsOf cmd).size} native axiom(s)"

/-! An unrelated proof before the existing one -/

/-- info: kept -/
#guard_msgs in
#eval do
  let one ← `(command| theorem $(mkIdent `t) : 10 + 10 = 20 := by native_decide)
  let two ← `(command| theorem $(mkIdent `t) : 3 + 3 = 6 ∧ 10 + 10 = 20 := by constructor <;> native_decide)
  checkKept one two

/-- info: kept -/
#guard_msgs in
#eval do
  let one ← `(command| theorem $(mkIdent `t) (x y : BitVec 4) : x &&& y = y &&& x := by bv_decide)
  let two ← `(command| theorem $(mkIdent `t) (x y : BitVec 4) : x ||| y = y ||| x ∧ x &&& y = y &&& x := by
    constructor <;> bv_decide)
  checkKept one two

/-! Two proofs of one statement in a declaration share an axiom. -/

/-- info: 1 native axiom(s) -/
#guard_msgs in
#eval do
  countAxioms (← `(command| theorem $(mkIdent `t) : 10 + 10 = 20 ∧ 10 + 10 = 20 := by
    constructor <;> native_decide))

/-- info: 1 native axiom(s) -/
#guard_msgs in
#eval do
  countAxioms (← `(command| theorem $(mkIdent `t) (x y : BitVec 4) : x &&& y = y &&& x ∧ x &&& y = y &&& x := by
    constructor <;> bv_decide))

/-! Two declarations with one statement each have their own axiom, under their own names. -/

theorem u₁ : 10 + 10 = 20 := by native_decide
theorem u₂ : 10 + 10 = 20 := by native_decide

/-- info: true -/
#guard_msgs in
#eval do
  let #[a₁] := (← collectAxioms ``u₁) | throwError "expected one axiom"
  let #[a₂] := (← collectAxioms ``u₂) | throwError "expected one axiom"
  logInfo m!"{a₁ != a₂}"
