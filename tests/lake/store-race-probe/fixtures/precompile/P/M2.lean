import P.Base

def pm2 (n : Nat) : Nat := (List.range (n + 40)).foldl (· + ·) 0
theorem pm2_ok : pm2 0 = pm2 0 := rfl
def pm2_tbl : List Nat := (List.range 200).map pm2
