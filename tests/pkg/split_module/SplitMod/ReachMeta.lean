module

public meta import SplitMod.Reach
public meta import Lean

/-! A `meta` importer of the split module `SplitMod.Reach` whose `meta` code calls `rg`, whose code
`leanir` generated, and runs while this module elaborates: `rg 1 = 12`. -/

public section

syntax (name := reachTerm) "reach_g" : term

@[term_elab reachTerm] meta def elabReach : Lean.Elab.Term.TermElab := fun _ _ =>
  return Lean.mkNatLit (rg 1)

example : (reach_g : Nat) = 12 := rfl

end
