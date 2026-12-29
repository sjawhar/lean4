
def core (n : Nat) : Nat := (List.range (n + 40)).foldl (· + ·) 0
theorem core_ok : core 0 = core 0 := rfl
def core_tbl : List Nat := (List.range 200).map core
