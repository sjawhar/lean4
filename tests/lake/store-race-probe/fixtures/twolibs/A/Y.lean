import Shared.Core
import A.X

def ay (n : Nat) : Nat := (List.range (n + 40)).foldl (· + ·) 0
theorem ay_ok : ay 0 = ay 0 := rfl
def ay_tbl : List Nat := (List.range 200).map ay
