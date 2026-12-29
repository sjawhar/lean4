import D.Base

def m1 (n : Nat) : Nat := (List.range (n + 40)).foldl (· + ·) 0
theorem m1_ok : m1 0 = m1 0 := rfl
def m1_tbl : List Nat := (List.range 200).map m1
