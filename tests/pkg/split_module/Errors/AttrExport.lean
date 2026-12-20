module

/-! The private file gives the public `exported` an `@[export]` name. -/

public def exported (n : Nat) : Nat := n + 3

public theorem attrExport_split : True
