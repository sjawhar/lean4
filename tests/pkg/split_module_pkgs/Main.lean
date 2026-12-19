module

import Client.Use
import Client.UseAll
import Client.Inl
import Client.InitOrder

/-! Runs the native code of the split modules `Client.Use` (`useM 2 = log2 ((2 * 3 + 1) + 2) = 3`),
`Client.UseAll` (`useAll 5 = log2 ((5 * 3 + 1) + 2) = 4`), `Client.Inl` (`useInl 30 = log2 (30 + 2) = 5`)
and `Client.InitOrder` (its initializers in declaration order give `[1, 2]`). -/

public def main : IO Unit := do
  IO.println (useM 2)
  IO.println (useAll 5)
  IO.println (useInl 30)
  IO.println (← order.get)
