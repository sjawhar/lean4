module

/-! The `#eval` of `SplitMod.EvalOrder` in a module that does not postpone its code generation. -/

public def revAgain (xs : List Nat) : List Nat := xs.reverse

/--
info: 3
---
warning: declaration uses `sorry`
-/
#guard_msgs in
#eval! #[1,2,3][2]'sorry
