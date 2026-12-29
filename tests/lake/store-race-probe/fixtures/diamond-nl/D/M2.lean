import D.Base

def m2 (n : Nat) : Nat := (List.range (n + 40)).foldl (· + ·) 0
theorem m2_ok : m2 0 = m2 0 := rfl
def m2_tbl : List Nat := (List.range 200).map m2
