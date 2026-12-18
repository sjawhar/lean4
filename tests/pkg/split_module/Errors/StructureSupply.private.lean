module

/-! Supplies the deferred `def strT` with a `structure`. `private`, because a private file cannot
declare a public declaration: the name then resolves to the deferred declaration. So its
constructor and fields are public declarations, which a `private` structure cannot mark `private`,
and the private file refuses them before the supply check runs. -/

private structure strT where
  x : Nat
