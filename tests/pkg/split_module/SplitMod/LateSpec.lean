module

/-! A split module whose exposed `specTotal`, compiled during elaboration, calls `mapBefore` with a
fixed function, which the compiler specializes (`mapBefore._at_…spec…`), before a later `@[csimp]`
theorem replaces `mapBefore` by `mapAfter`. Without the split, `specTotal` is compiled once, at its
declaration, and calls the specialization of `mapBefore`, which importers inline; the final code must
have it (`SplitMod.LateIR`). -/

@[expose] public section

@[specialize] def mapBefore (g : Nat → Nat) : List Nat → List Nat
  | [] => []
  | x :: xs => g x :: mapBefore g xs

@[specialize] def mapAfter (g : Nat → Nat) : List Nat → List Nat
  | [] => []
  | x :: xs => g x :: mapAfter g xs

def specTotal (xs : List Nat) : List Nat := mapBefore (· + 1) xs

@[csimp] theorem mapBefore_eq_mapAfter : @mapBefore = @mapAfter := by
  funext g xs
  induction xs with
  | nil => rfl
  | cons x xs ih => simp [mapBefore, mapAfter, ih]

theorem lateSpec_split : True

end
