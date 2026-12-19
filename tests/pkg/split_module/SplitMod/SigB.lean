module

public meta import SplitMod.SigA

/-! A split module whose `meta` code calls `wrapA` of the split module `SplitMod.SigA`, which it sees
only by its exported compiler data, as without the split: it calls `wrapA` and not `SigA`'s private
helper. `SplitMod.SigC` runs this code. -/

public section

@[noinline] meta def useB (n : Nat) : Nat := wrapA n

meta def useBInl (n : Nat) : Nat := wrapA n

theorem sigB_split : True

end
