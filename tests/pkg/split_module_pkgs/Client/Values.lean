module

/-! A split module whose deferred public value `values` its private file supplies from a private value
`backing`, which a private helper builds. Native initialization must initialize `backing` before
`values`, which reads it, although `values` is declared first. -/

public def values : Array Nat
