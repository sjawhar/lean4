import D.Base

def m9 (n : Nat) : Nat := (List.range (n + 40)).foldl (· + ·) 0
theorem m9_ok : m9 0 = m9 0 := rfl
def m9_tbl : List Nat := (List.range 200).map m9
