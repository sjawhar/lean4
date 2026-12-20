module

/-! The private file makes the public `logF` `@[extern]`. -/

public def logF (n : Nat) : Nat := n

public theorem attrExtern_split : True
