module

public meta import Lean

@[expose] public section

/-! Unsplit twin of the split module `SplitMod.NoncompSection` (its public and private files in one) for the split-versus-unsplit check (`run_test.sh`). -/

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
