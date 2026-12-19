module

public meta import Lean

@[expose] public section

/-! A `noncomputable section` of a split module: `seven` is added without code, so `usesSeven`
cannot be compiled and the section marks it noncomputable, as it does without the split. -/

open Lean Meta Elab in
/-- Adds a definition without compiling it. -/
elab "raw_def " n:ident : command => Command.liftTermElabM do
  addDecl (Declaration.defnDecl (mkDefinitionValEx n.getId [] (mkConst ``Nat) (mkNatLit 7) (.regular 1) .safe [n.getId]))

noncomputable section

raw_def seven

def usesSeven : Nat := seven + 1

theorem twoEq : 2 = 2

end

end
