import Shared.Util

def bx (n : Nat) : Nat := (List.range (n + 40)).foldl (· + ·) 0
theorem bx_ok : bx 0 = bx 0 := rfl
def bx_tbl : List Nat := (List.range 200).map bx
