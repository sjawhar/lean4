module

/-! Unsplit twin of the split module `SplitMod.SigA` (its public and private files in one) for the split-versus-unsplit check (`run_test.sh`). -/

public section

@[noinline] private meta def helperA (n : Nat) : Nat := n * 3 + 1

meta def wrapA (n : Nat) : Nat := helperA n

theorem sigA_split : True := trivial

end
