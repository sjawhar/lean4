module

/-! A split module whose deferred public value `values` its private file supplies from a private value
`backing`, which a private helper builds. Native initialization must initialize `backing` before
`values`, which reads it, although `values` is declared first. Likewise `valuesRef`, which the private
file supplies from a named initialized value `backingRef`, whose initializer reads the private value
`raw`: native initialization must initialize `raw` before running that initializer, which the
initializer's name in the attribute of `backingRef`, not the code of `backingRef`, ties to it. -/

public def values : Array Nat

public def valuesRef : IO.Ref (Array Nat)
