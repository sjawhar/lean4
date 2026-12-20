module

/-! The private file supplies the public `inlineMe` as an `@[inline]` definition: an attribute on a
public declaration, which the private file may not add. -/

public def inlineMe (n : Nat) : Nat
