module

public import Chain.A

/-! A plain importer of `Chain.A`: it needs only the `.olean` of `Chain.A`, so it elaborates before
`leanir` runs for `Chain.A`. While it elaborates, it writes the marker that the private file of
`Chain.S` waits for. -/

#eval show IO Unit from do
  let marker := (← IO.getEnv "SPLIT_MARKER").getD "b.marker"
  IO.FS.writeFile (System.FilePath.mk marker) "Chain.B elaborated\n"

public def bValue : Nat := aValue + 1
