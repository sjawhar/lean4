module

/-! Unsplit twin of the split module `SplitMod.Sorry` (its public and private files in one) for the split-versus-unsplit check (`run_test.sh`). -/

/-- A declaration whose private file proves it with `sorry`. -/
public theorem sorryThm : 1 = 1 := by sorry

public theorem usesSorryThm : 1 = 1 := sorryThm
