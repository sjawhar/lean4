import P.Base

def pm1 (n : Nat) : Nat := (List.range (n + 40)).foldl (· + ·) 0
theorem pm1_ok : pm1 0 = pm1 0 := rfl
def pm1_tbl : List Nat := (List.range 200).map pm1
