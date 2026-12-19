module

/-! Unsplit twin of the split module `SplitMod.Partial` (its public and private files in one) for the split-versus-unsplit check (`run_test.sh`). -/

public partial def steps (n : Nat) : Nat :=
  if n ≤ 1 then 0 else steps (if n % 2 == 0 then n / 2 else 3 * n + 1) + 1
