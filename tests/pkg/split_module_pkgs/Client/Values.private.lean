module

@[noinline] private def makeValues (n : Nat) : Array Nat := (List.range n).toArray

@[noinline] private def backing : Array Nat := makeValues 100

def values : Array Nat := backing
