module

prelude
-- `lake check` re-checks everything in scope, so keep all of `Init` out of it.
public import Init.Data.Nat.Basic

/-! The project that `residentSandbox`'s `lake check` builds and checks in its sandbox. -/

public section

theorem comm (n m : Nat) : n + m = m + n := Nat.add_comm n m
