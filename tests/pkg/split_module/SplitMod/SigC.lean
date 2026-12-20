module

public meta import SplitMod.SigB
public meta import Lean

/-! A split module that `meta import`s `SplitMod.SigB` and runs its `meta` code while it elaborates:
`useB` from the `.ir` of `SplitMod.SigB`, and `useBInl`, both of which call `wrapA` of
`SplitMod.SigA`. -/

public section

/-- `useB 2 + useBInl 1`, computed when the term elaborates. -/
syntax (name := sigCTerm) "sig_c" : term

@[term_elab sigCTerm] meta def elabSigC : Lean.Elab.Term.TermElab := fun _ _ =>
  return Lean.mkNatLit (useB 2 + useBInl 1)

example : (sig_c : Nat) = 11 := rfl

theorem sigC_split : True

end
