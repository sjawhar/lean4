module

/-! Unsplit twin of the split module `Client.InitRec` (its public and private files in one) for the split-versus-unsplit check (`run_test.sh`). -/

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

theorem initRec_split : True := trivial

end
