module
import all Lean.Util.ModuleUsage.ContribWriter  -- for `OwnData`, the toolchain modules' items from their data
import all Lean.Environment  -- for the module data the compile loaded and each module's effective import
import all Lean.ConstTrie  -- for `SealedData.get`
public meta import Lean
/-!
The trace writer answers a toolchain module's `allConsts` from the toolchain's record of the module
(`Contrib.allConstsItem?`, the item Lake answers from), and computes it from the module's data only where no record is
readable (`OwnData.allConstsItem?`, one `localHash` per constant). For every module this compile imports (all of
`Lean`, each in the view it was loaded at), the two items must be the same bytes, and every module must have its
record in the toolchain's `lib/lean`.
-/
open Lean ModuleUsage

meta def compareAllConsts : CoreM Unit := do
  let env ← getEnv
  let libDir ← getLibDir (← getBuildDir)
  let data := env.header.moduleDataSealed.get
  let mut compared := 0
  let mut noRecord : Array Name := #[]
  let mut differ : Array Name := #[]
  for i in [0:data.size] do
    let m := env.header.moduleNamesRaw[i]!
    let d := data[i]!
    -- the view the module was loaded at: its private part when imported with `all`, else its exported part, the only
    -- part of a plain file
    let view : View :=
      if !d.isModule then .plain else if env.header.modulesRaw[i]!.importAll then .private else .exported
    let path := modToFilePath libDir m "qcontrib"
    unless ← path.pathExists do noRecord := noRecord.push m; continue
    let r ← IO.ofExcept (Contrib.decode? (← IO.FS.readBinFile path))
    let own := OwnData.ofModuleData m view d fun _ => none
    compared := compared + 1
    unless r.module == m && r.allConstsItem? view == own.allConstsItem? do differ := differ.push m
  IO.println s!"modules compared: {decide (compared > 1000)}, without a record: {noRecord}, differ: {differ}"

#eval compareAllConsts
