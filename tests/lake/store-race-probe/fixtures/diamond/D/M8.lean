import D.Base

def m8 (n : Nat) : Nat := (List.range (n + 40)).foldl (· + ·) 0
theorem m8_ok : m8 0 = m8 0 := rfl
def m8_tbl : List Nat := (List.range 200).map m8
