module

public meta import Lean

/-! Unsplit twin of the split module `SplitMod.MetaLateImplBy` (its public and private files in one) for the split-versus-unsplit check (`run_test.sh`). -/

public section

@[noinline] meta def metaTarget (n : Nat) : Nat := n + 1

@[noinline] meta def metaUse (n : Nat) : Nat := metaTarget n

meta def metaOther (n : Nat) : Nat := n + 2

attribute [implemented_by metaOther] metaTarget

/-- `metaUse 1`, computed when the term elaborates. -/
syntax (name := metaUseTerm) "meta_use" : term

@[term_elab metaUseTerm] meta def elabMetaUse : Lean.Elab.Term.TermElab := fun _ _ =>
  return Lean.mkNatLit (metaUse 1)

theorem metaLateImplBy_split : True := trivial

end
