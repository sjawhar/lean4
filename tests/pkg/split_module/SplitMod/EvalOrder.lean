module

public import SplitMod.Codegen

/-! A split module with a definition whose code is generated after the private file (it calls a
deferred definition of `SplitMod.Codegen`): an `#eval`'s messages come in the same order as in the
same file unsplit (`SplitMod.EvalOrderPlain`). -/

public def revAgain (xs : List Nat) : List Nat := revAll xs

/--
info: 3
---
warning: declaration uses `sorry`
-/
#guard_msgs in
#eval! #[1,2,3][2]'sorry

public theorem evalOrder_split : True
