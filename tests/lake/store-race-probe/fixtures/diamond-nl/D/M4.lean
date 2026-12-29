import D.Base

def m4 (n : Nat) : Nat := (List.range (n + 40)).foldl (· + ·) 0
theorem m4_ok : m4 0 = m4 0 := rfl
def m4_tbl : List Nat := (List.range 200).map m4
