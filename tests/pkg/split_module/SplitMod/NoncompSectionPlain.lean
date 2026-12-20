module

public meta import Lean

@[expose] public section

/-! `SplitMod.NoncompSection` unsplit: `seven` is added without code, so `usesSeven` cannot be
compiled, and the `noncomputable section` marks it noncomputable. -/

open Lean Meta Elab in
/-- Adds a definition without compiling it. -/
elab "raw_def " n:ident : command => Command.liftTermElabM do
  addDecl (Declaration.defnDecl (mkDefinitionValEx n.getId [] (mkConst ``Nat) (mkNatLit 7) (.regular 1) .safe [n.getId]))

noncomputable section

raw_def seven

def usesSeven : Nat := seven + 1

theorem twoEq : 2 = 2 := by decide

end

end
