module

@[noinline] private def makeValues (n : Nat) : Array Nat := (List.range n).toArray

@[noinline] private def backing : Array Nat := makeValues 100

def values : Array Nat := backing

@[noinline] private def raw : Array Nat := makeValues 50

private initialize backingRef : IO.Ref (Array Nat) ← IO.mkRef raw

def valuesRef : IO.Ref (Array Nat) := backingRef
