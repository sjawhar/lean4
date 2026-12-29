import P.M1
import P.M2
import P.M3
import P.M4
import P.M5
import P.M6

def ptop (n : Nat) : Nat := (List.range (n + 40)).foldl (· + ·) 0
theorem ptop_ok : ptop 0 = ptop 0 := rfl
def ptop_tbl : List Nat := (List.range 200).map ptop
