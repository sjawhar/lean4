module

/-! Unsplit twin of the split module `SplitMod.PrivSorry` (its public and private files in one) for the split-versus-unsplit check (`run_test.sh`). -/

theorem privSorry : 2 = 2 := by sorry

public theorem usesPriv : 2 = 2 := privSorry
