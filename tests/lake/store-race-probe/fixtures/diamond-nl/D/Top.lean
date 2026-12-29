import D.M1
import D.M2
import D.M3
import D.M4
import D.M5
import D.M6
import D.M7
import D.M8
import D.M9
import D.M10

def top (n : Nat) : Nat := (List.range (n + 40)).foldl (· + ·) 0
theorem top_ok : top 0 = top 0 := rfl
def top_tbl : List Nat := (List.range 200).map top
