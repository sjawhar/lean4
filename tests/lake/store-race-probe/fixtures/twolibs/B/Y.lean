import Shared.Core
import B.X

def by_ (n : Nat) : Nat := (List.range (n + 40)).foldl (· + ·) 0
theorem by__ok : by_ 0 = by_ 0 := rfl
def by__tbl : List Nat := (List.range 200).map by_
