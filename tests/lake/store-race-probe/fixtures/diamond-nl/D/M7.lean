import D.Base

def m7 (n : Nat) : Nat := (List.range (n + 40)).foldl (· + ·) 0
theorem m7_ok : m7 0 = m7 0 := rfl
def m7_tbl : List Nat := (List.range 200).map m7
