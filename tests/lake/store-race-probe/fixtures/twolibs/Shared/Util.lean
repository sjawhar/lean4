import Shared.Core

def util (n : Nat) : Nat := (List.range (n + 40)).foldl (· + ·) 0
theorem util_ok : util 0 = util 0 := rfl
def util_tbl : List Nat := (List.range 200).map util
