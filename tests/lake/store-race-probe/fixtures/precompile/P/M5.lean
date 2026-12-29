import P.Base

def pm5 (n : Nat) : Nat := (List.range (n + 40)).foldl (· + ·) 0
theorem pm5_ok : pm5 0 = pm5 0 := rfl
def pm5_tbl : List Nat := (List.range 200).map pm5
