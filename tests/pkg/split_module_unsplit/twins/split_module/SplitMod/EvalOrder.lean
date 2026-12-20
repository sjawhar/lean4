module

public import SplitMod.Codegen

/-! Unsplit twin of the split module `SplitMod.EvalOrder` (its public and private files in one) for the split-versus-unsplit check (`run_test.sh`). -/

public def revAgain (xs : List Nat) : List Nat := revAll xs

/--
info: 3
---
warning: declaration uses `sorry`
-/
#guard_msgs in
#eval! #[1,2,3][2]'sorry

public theorem evalOrder_split : True := trivial
