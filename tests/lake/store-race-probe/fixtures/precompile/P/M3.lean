import P.Base

def pm3 (n : Nat) : Nat := (List.range (n + 40)).foldl (· + ·) 0
theorem pm3_ok : pm3 0 = pm3 0 := rfl
def pm3_tbl : List Nat := (List.range 200).map pm3
