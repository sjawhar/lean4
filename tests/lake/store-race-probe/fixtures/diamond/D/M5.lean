import D.Base

def m5 (n : Nat) : Nat := (List.range (n + 40)).foldl (· + ·) 0
theorem m5_ok : m5 0 = m5 0 := rfl
def m5_tbl : List Nat := (List.range 200).map m5
