module

/-! Unsplit twin of the split module `SplitMod.HiddenEq` (its public and private files in one) for the split-versus-unsplit check (`run_test.sh`). -/

private theorem hiddenEq : Nat = Nat := by sorry

@[noinline] private def helperH (n : Nat) : Nat := cast hiddenEq n

public section

@[inline] def useHidden (n : Nat) : Nat := helperH n

theorem hiddenPublic : Nat = Nat := hiddenEq

end
