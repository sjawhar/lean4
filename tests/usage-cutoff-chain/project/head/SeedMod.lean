module

public structure PointM where
  x : Nat

@[simp] public theorem PointM.x_mk (a : Nat) : (PointM.mk a).x = a := rfl

public structure ExtraM where
  z : Nat
