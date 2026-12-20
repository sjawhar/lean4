module

-- A recursive `partial def` is added as an `opaque`, the kind that the public file declares.
partial def steps (n : Nat) : Nat :=
  if n ≤ 1 then 0 else steps (if n % 2 == 0 then n / 2 else 3 * n + 1) + 1
