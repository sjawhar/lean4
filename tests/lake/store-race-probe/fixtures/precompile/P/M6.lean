import P.Base

def pm6 (n : Nat) : Nat := (List.range (n + 40)).foldl (· + ·) 0
theorem pm6_ok : pm6 0 = pm6 0 := rfl
def pm6_tbl : List Nat := (List.range 200).map pm6
