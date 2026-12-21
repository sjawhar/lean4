structure Point where
  x : Nat
  y : Nat

@[simp] theorem Point.x_mk (a b : Nat) : (Point.mk a b).x = a := rfl

structure Extra where
  z : Nat
