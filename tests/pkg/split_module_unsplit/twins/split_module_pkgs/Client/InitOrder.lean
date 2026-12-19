module

/-! Unsplit twin of the split module `Client.InitOrder` (its public and private files in one) for the split-versus-unsplit check (`run_test.sh`). -/

public section

initialize order : IO.Ref (List Nat) ← IO.mkRef []

def delayed : Nat := 1

initialize do
  order.modify (· ++ [delayed])

initialize do
  order.modify (· ++ [2])

end
