module

/-! The solution that `residentSandbox`'s `lake comparator` builds in its sandbox, and without one. -/

public section

theorem comm (n m : Nat) : n + m = m + n :=
  Nat.add_comm n m
