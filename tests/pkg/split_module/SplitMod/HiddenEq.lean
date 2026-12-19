module

/-! A split module whose deferred `@[inline]` `useHidden` its private file supplies by calling a private
helper `helperH` that casts along a private theorem `hiddenEq` proved by `sorry`. The code of `helperH`
is exported, so its constant reaches the importers that load the `.ir.sig`, but `hiddenEq` does not:
its axioms are unknown there, not empty (`SplitMod.HiddenAx`). -/

public section

@[inline] def useHidden (n : Nat) : Nat

end
