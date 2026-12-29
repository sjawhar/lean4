import Shared.Util

def ax (n : Nat) : Nat := (List.range (n + 40)).foldl (· + ·) 0
theorem ax_ok : ax 0 = ax 0 := rfl
def ax_tbl : List Nat := (List.range 200).map ax
