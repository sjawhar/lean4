module

/-! A split module whose private file gives its own private helpers `@[export]` and `@[extern]`
attributes and uses a local attribute, which change nothing importers see of a public declaration:
the private file may add them. -/

public def usesHelpers (n : Nat) : Nat

public theorem attrPrivateOk_split : True
