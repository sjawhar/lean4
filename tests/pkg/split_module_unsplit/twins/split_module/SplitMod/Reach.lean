module

/-! Unsplit twin of the split module `SplitMod.Reach` (its public and private files in one) for the split-versus-unsplit check (`run_test.sh`). -/

public def rf (n : Nat) : Nat := n + 10

public def rg (n : Nat) : Nat := rf n + 1

def rp (n : Nat) : Nat := rf n * 2
