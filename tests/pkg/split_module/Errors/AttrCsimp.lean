module

/-! The private file supplies the public theorem `slow_eq` as a `@[csimp]` theorem, which would
change how importers compile `slow`. -/

public def slow (n : Nat) : Nat := n + 0

public def fast (n : Nat) : Nat := n

public theorem slow_eq : @slow = @fast
