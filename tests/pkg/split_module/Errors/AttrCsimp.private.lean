module

@[csimp] theorem slow_eq : @slow = @fast := by
  funext n; simp [slow, fast]
