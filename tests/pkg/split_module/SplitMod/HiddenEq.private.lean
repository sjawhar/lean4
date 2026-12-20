module

private theorem hiddenEq : Nat = Nat := by sorry

@[noinline] private def helperH (n : Nat) : Nat := cast hiddenEq n

def useHidden (n : Nat) : Nat := helperH n

theorem hiddenPublic : Nat = Nat := hiddenEq
