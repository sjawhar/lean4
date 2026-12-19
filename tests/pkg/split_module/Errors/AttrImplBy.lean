module

/-! The private file redirects the public `spec` to `impl` (`implemented_by`). -/

public def impl (n : Nat) : Nat := n + 2

public def spec (n : Nat) : Nat := n + 2

public theorem attrImplBy_split : True
