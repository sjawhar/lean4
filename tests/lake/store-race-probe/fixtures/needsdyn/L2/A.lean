
def l2a (n : Nat) : Nat := (List.range (n + 40)).foldl (· + ·) 0
theorem l2a_ok : l2a 0 = l2a 0 := rfl
def l2a_tbl : List Nat := (List.range 200).map l2a
