
def score (n : Nat) : Nat := (List.range (n + 40)).foldl (· + ·) 0
theorem score_ok : score 0 = score 0 := rfl
def score_tbl : List Nat := (List.range 200).map score
