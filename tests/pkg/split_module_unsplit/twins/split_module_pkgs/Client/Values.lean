module

/-! Unsplit twin of the split module `Client.Values` (its public and private files in one) for the split-versus-unsplit check (`run_test.sh`). -/

@[noinline] private def makeValues (n : Nat) : Array Nat := (List.range n).toArray

@[noinline] private def backing : Array Nat := makeValues 100

public def values : Array Nat := backing
