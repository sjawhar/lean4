module

/-! A split module whose exposed `specTotal`, compiled during elaboration, calls `mapBefore` with a
fixed function, which the compiler specializes (`mapBefore._at_…spec…`). A later `@[csimp]` theorem
replaces `mapBefore` by `mapAfter`, so `leanir` specializes `mapAfter` instead: `specTotal` keeps its
signature, but the specialization that its elaboration-time code, which importers inline, calls is
not generated. The build fails. -/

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
