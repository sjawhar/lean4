module

/-! The deferred inline wrapper calls helperH, whose code and name, but not kernel payload, reach
the bounded `.ir.sig`. `hiddenPublic` has a deferred proof using the private sorry lemma `hiddenEq`.
An importer lacking those bodies must report their axioms as unresolved (`SplitMod.HiddenAx`). -/

public section

@[inline] def useHidden (n : Nat) : Nat

theorem hiddenPublic : Nat = Nat

end
