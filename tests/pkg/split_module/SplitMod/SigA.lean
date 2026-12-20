module

/-! A split module whose small public `meta` function `wrapA`, which exposes no body, calls a private
`meta` helper. A module that `meta import`s it loads its `.ir` but sees only its exported compiler data,
as without the split, so it calls `wrapA` and does not inline it (`SplitMod.SigB`). -/

public section

@[noinline] private meta def helperA (n : Nat) : Nat := n * 3 + 1

meta def wrapA (n : Nat) : Nat := helperA n

theorem sigA_split : True

end
