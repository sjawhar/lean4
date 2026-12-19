module

/-! The private file of `Chain.S`: it waits for the marker that `Chain.B` writes while it
elaborates. -/

def sValue := 2

#eval show IO Unit from do
  let marker := (← IO.getEnv "SPLIT_MARKER").getD "b.marker"
  for _ in List.range 600 do
    if ← (System.FilePath.mk marker).pathExists then return
    IO.sleep 100
  throw <| IO.userError "Chain.B did not elaborate while the private file of Chain.S did"

theorem waited := trivial
