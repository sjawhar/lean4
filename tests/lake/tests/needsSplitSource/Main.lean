module

public import Gen.Out

/-! A plain importer of the split module that `genOut` writes: it needs only the `.olean`. While it
elaborates, it writes the marker that the private file of `Gen.Out` waits for. -/

#eval show IO Unit from do
  let marker := (← IO.getEnv "SPLIT_MARKER").getD "main.marker"
  IO.FS.writeFile (System.FilePath.mk marker) "Main elaborated\n"

public theorem usesGen : genValue = genValue := rfl
