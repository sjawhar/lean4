import D.Base

def m3 (n : Nat) : Nat := (List.range (n + 40)).foldl (· + ·) 0
theorem m3_ok : m3 0 = m3 0 := rfl
def m3_tbl : List Nat := (List.range 200).map m3
