module

/-! A split module with a mutually recursive pair `recF`/`recG`, which native code keeps (`partial`,
`@[noinline]`), and two unnamed initializers: the first appends `recF 0 = 1` and so needs the
recursive pair, the second appends `3`. Native initialization must run them in declaration order, as
without the split: `recOrder` holds `[1, 3]`. The recursive pair must not delay the first initializer
behind the second. -/

public section

mutual
@[noinline] partial def recF (n : Nat) : Nat := if n > 5 then 1 else recG (n + 1)
@[noinline] partial def recG (n : Nat) : Nat := if n > 5 then 1 else recF (n + 2)
end

initialize recOrder : IO.Ref (List Nat) ← IO.mkRef []

initialize do
  recOrder.modify (· ++ [recF 0])

initialize do
  recOrder.modify (· ++ [3])

theorem initRec_split : True

end
