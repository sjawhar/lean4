module

/-! Unsplit twin of the split module `SplitMod.LetStmt` (its public and private files in one) for the split-versus-unsplit check (`run_test.sh`). -/

public theorem letStmt (n : Nat) : let m := n + 1; m = n + 1 := by intros; rfl
