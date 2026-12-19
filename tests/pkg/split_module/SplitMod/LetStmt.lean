module

/-! A deferred theorem whose statement has a `let`: the elaborated type of a theorem turns it into a
`have` (`cleanup.letToHave`), and the placeholder must agree. -/

public theorem letStmt (n : Nat) : let m := n + 1; m = n + 1
