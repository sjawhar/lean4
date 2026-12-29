
def l1a (n : Nat) : Nat := (List.range (n + 40)).foldl (· + ·) 0
theorem l1a_ok : l1a 0 = l1a 0 := rfl
def l1a_tbl : List Nat := (List.range 200).map l1a
