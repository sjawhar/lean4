module

public meta import SplitMod.SigB
public meta import Lean

/-! A split module that `meta import`s `SplitMod.SigB` and runs its `meta` code while it elaborates:
`useB` from the `.ir` of `SplitMod.SigB`, which calls the non-public helper of `SplitMod.SigA`, and
`useBInl`, small enough to be inlined into this module's own code, which then calls that helper too,
so that this module's `leanir` needs its signature as well. -/

public section

/-- `useB 2 + useBInl 1`, computed when the term elaborates. -/
syntax (name := sigCTerm) "sig_c" : term

@[term_elab sigCTerm] meta def elabSigC : Lean.Elab.Term.TermElab := fun _ _ =>
  return Lean.mkNatLit (useB 2 + useBInl 1)

example : (sig_c : Nat) = 11 := rfl

theorem sigC_split : True

end
