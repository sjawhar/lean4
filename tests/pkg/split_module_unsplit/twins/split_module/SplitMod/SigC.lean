module

public meta import SplitMod.SigB
public meta import Lean

/-! Unsplit twin of the split module `SplitMod.SigC` (its public and private files in one) for the split-versus-unsplit check (`run_test.sh`). -/

public section

/-- `useB 2 + useBInl 1`, computed when the term elaborates. -/
syntax (name := sigCTerm) "sig_c" : term

@[term_elab sigCTerm] meta def elabSigC : Lean.Elab.Term.TermElab := fun _ _ =>
  return Lean.mkNatLit (useB 2 + useBInl 1)

example : (sig_c : Nat) = 11 := rfl

theorem sigC_split : True := trivial

end
