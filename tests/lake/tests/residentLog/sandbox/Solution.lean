module

/-! The solution that `residentLog`'s `lake comparator` builds in its sandbox. -/

public section

theorem comm (n m : Nat) : n + m = m + n :=
  Nat.add_comm n m
