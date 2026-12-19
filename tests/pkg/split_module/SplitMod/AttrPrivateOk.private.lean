module

@[noinline, export attr_private_ok_helper] private def helperOk (n : Nat) : Nat := n + 1

@[extern "lean_nat_log2"] private opaque logOk : Nat → Nat

attribute [local simp] Nat.add_zero in
theorem attrPrivateOk_split := trivial

def usesHelpers (n : Nat) : Nat := logOk (helperOk n)
