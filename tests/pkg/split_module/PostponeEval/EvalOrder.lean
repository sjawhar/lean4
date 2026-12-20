module

/-! The `#eval` of `SplitMod.EvalOrder` in a module that postpones its code generation itself
(`compiler.postponeCompile`), with a declaration whose compilation is postponed. -/

public def revAgain (xs : List Nat) : List Nat := xs.reverse

/--
info: 3
---
warning: declaration uses `sorry`
-/
#guard_msgs in
#eval! #[1,2,3][2]'sorry
