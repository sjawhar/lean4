import D.Base

def m10 (n : Nat) : Nat := (List.range (n + 40)).foldl (· + ·) 0
theorem m10_ok : m10 0 = m10 0 := rfl
def m10_tbl : List Nat := (List.range 200).map m10
