module

/-! Unsplit twin of the split module `SplitMod.LateSpec` (its public and private files in one) for the split-versus-unsplit check (`run_test.sh`). -/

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

theorem lateSpec_split : True := trivial

end
