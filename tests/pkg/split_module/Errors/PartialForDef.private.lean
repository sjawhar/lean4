module

-- A recursive `partial def` is added as an `opaque`, not as the `def` that the public file declares.
partial def pfd (n : Nat) : Nat := if n ≤ 1 then 0 else pfd (n / 2) + 1
