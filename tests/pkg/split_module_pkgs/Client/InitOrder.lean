module

/-! A split module with two unnamed initializers: the first needs the deferred `delayed`, so `leanir`
generates its code, and the second is compiled during elaboration. Native initialization must run
them in declaration order, as without the split: `order` holds `[1, 2]`. -/

public section

initialize order : IO.Ref (List Nat) ← IO.mkRef []

def delayed : Nat

initialize do
  order.modify (· ++ [delayed])

initialize do
  order.modify (· ++ [2])

end
