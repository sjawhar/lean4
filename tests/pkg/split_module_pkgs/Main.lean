module

import Client.Use
import Client.UseAll
import Client.Inl
import Client.InitOrder
import Client.Values
import Client.InitRec

/-! Runs the native code of the split modules `Client.Use` (`useM 2 = log2 ((2 * 3 + 1) + 2) = 3`),
`Client.UseAll` (`useAll 5 = log2 ((5 * 3 + 1) + 2) = 4`), `Client.Inl` (`useInl 30 = log2 (30 + 2) = 5`,
`usePick 3 = 2 + 10`, `usePick 4 = 1 + 10`), `Client.Values` (`values` holds `0` to `99`, `valuesRef`
holds `0` to `49`), `Client.InitOrder` (its initializers in declaration order give `[1, 2]`) and
`Client.InitRec` (likewise `[1, 3]`, where the first needs a recursive pair). -/

public def main : IO Unit := do
  IO.println (useM 2)
  IO.println (useAll 5)
  IO.println (useInl 30)
  IO.println (usePick 3)
  IO.println (usePick 4)
  IO.println values.size
  IO.println values[99]!
  let vs ← valuesRef.get
  IO.println vs.size
  IO.println vs[49]!
  IO.println (← order.get)
  IO.println (← recOrder.get)
