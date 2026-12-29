import D.Base

def m6 (n : Nat) : Nat := (List.range (n + 40)).foldl (· + ·) 0
theorem m6_ok : m6 0 = m6 0 := rfl
def m6_tbl : List Nat := (List.range 200).map m6
