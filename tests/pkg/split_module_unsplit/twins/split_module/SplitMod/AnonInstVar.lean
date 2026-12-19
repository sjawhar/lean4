module

public section

/-! Unsplit twin of the split module `SplitMod.AnonInstVar` (its public and private files in one) for the split-versus-unsplit check (`run_test.sh`). -/

class AnonA (n : Nat) : Prop where
class AnonB (n : Nat) : Prop where

variable {k n : Nat} [AnonA k] [AnonB n]

theorem usesSecondInst (h : n = n) : True := trivial

end
