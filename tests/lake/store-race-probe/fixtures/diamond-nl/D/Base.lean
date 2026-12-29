
def base (n : Nat) : Nat := (List.range (n + 40)).foldl (· + ·) 0
theorem base_ok : base 0 = base 0 := rfl
def base_tbl : List Nat := (List.range 200).map base
