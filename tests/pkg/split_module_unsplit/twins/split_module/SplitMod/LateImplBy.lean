module

/-! Unsplit twin of the split module `SplitMod.LateImplBy` (its public and private files in one) for the split-versus-unsplit check (`run_test.sh`). -/

@[expose] public section

def implOther (n : Nat) : Nat := n + 2

def implTarget (n : Nat) : Nat := n + 1

#guard implTarget 1 = 2

attribute [implemented_by implOther] implTarget

theorem lateImplBy_split : True := trivial

end
