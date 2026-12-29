
def pbase (n : Nat) : Nat := (List.range (n + 40)).foldl (· + ·) 0
theorem pbase_ok : pbase 0 = pbase 0 := rfl
def pbase_tbl : List Nat := (List.range 200).map pbase
