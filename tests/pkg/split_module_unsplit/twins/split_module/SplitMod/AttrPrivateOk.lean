module

/-! Unsplit twin of the split module `SplitMod.AttrPrivateOk` (its public and private files in one) for the split-versus-unsplit check (`run_test.sh`). -/

@[noinline, export attr_private_ok_helper] private def helperOk (n : Nat) : Nat := n + 1

@[extern "lean_nat_log2"] private opaque logOk : Nat → Nat

public section

def usesHelpers (n : Nat) : Nat := logOk (helperOk n)

attribute [local simp] Nat.add_zero in
theorem attrPrivateOk_split : True := trivial

end
