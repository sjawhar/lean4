import P.Base

def pm4 (n : Nat) : Nat := (List.range (n + 40)).foldl (· + ·) 0
theorem pm4_ok : pm4 0 = pm4 0 := rfl
def pm4_tbl : List Nat := (List.range 200).map pm4
