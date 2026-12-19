module

/-! Reproduces the section's variables and supplies the theorem without its type. -/

variable {k n : Nat} [AnonA k] [AnonB n]

theorem usesSecondInst (h : n = n) := trivial
