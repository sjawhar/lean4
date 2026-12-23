def slowF (n : Nat) : Nat := n + 0
def fastF (n : Nat) : Nat := n

@[csimp] theorem slowF_eq : @slowF = @fastF := by
  funext n; rfl

def slowG (n : Nat) : Nat := n + 0
def fastG (n : Nat) : Nat := n

@[csimp] theorem slowG_eq : @slowG = @fastG := by
  funext n; rfl
