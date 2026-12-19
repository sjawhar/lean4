module

public meta import SplitMod.SigA

/-! A split module whose `meta` code, compiled during elaboration against the `.ir` of the split
module `SplitMod.SigA`, inlines `wrapA` and so calls its non-public helper. `leanir` emits that code and
needs the helper's signature, which the `.ir.sig` it imports lacks: the module keeps it
(`elabCodegenExt`). `SplitMod.SigC` runs this code. -/

public section

@[noinline] meta def useB (n : Nat) : Nat := wrapA n

meta def useBInl (n : Nat) : Nat := wrapA n

theorem sigB_split : True

end
