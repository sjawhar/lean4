module

public section

/-! A deferred theorem that includes the second of two anonymous instance section variables
(`[B n]`, not `[A k]`), supplied without its type. -/

class AnonA (n : Nat) : Prop where
class AnonB (n : Nat) : Prop where

variable {k n : Nat} [AnonA k] [AnonB n]

theorem usesSecondInst (h : n = n) : True

end
