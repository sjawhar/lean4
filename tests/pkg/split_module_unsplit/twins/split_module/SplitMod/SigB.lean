module

public meta import SplitMod.SigA

/-! Unsplit twin of the split module `SplitMod.SigB` (its public and private files in one) for the split-versus-unsplit check (`run_test.sh`). -/

public section

@[noinline] meta def useB (n : Nat) : Nat := wrapA n

meta def useBInl (n : Nat) : Nat := wrapA n

theorem sigB_split : True := trivial

end
