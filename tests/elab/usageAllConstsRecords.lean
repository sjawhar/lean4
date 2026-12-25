module
import all Lean.Util.ModuleUsage.ContribWriter  -- for `OwnData`, the toolchain modules' items from their data
import all Lean.Environment  -- for the module data the compile loaded and each module's effective import
import all Lean.ConstTrie  -- for `SealedData.get`
public meta import Lean
/-! Diagnostic (never merged): for the first modules whose record item differs from the one from their data, the view,
the record's views, the row counts and the first differing row. -/
open Lean ModuleUsage

meta def diag : CoreM Unit := do
  let env ← getEnv
  let libDir ← getLibDir (← getBuildDir)
  let data := env.header.moduleDataSealed.get
  let mut shown := 0
  let mut differ := 0
  for i in [0:data.size] do
    let m := env.header.moduleNamesRaw[i]!
    let d := data[i]!
    let imp := env.header.modulesRaw[i]!
    let view : View := if !d.isModule then .plain else if imp.importAll then .private else .exported
    let path := modToFilePath libDir m "qcontrib"
    unless ← path.pathExists do continue
    let r ← IO.ofExcept (Contrib.decode? (← IO.FS.readBinFile path))
    let own := OwnData.ofModuleData m view d fun _ => none
    if r.allConstsItem? view == own.allConstsItem? then continue
    differ := differ + 1
    if shown ≥ 6 then continue
    shown := shown + 1
    let views := (r.consts.map (·.view.label)).toList.eraseDups
    let recRows := r.consts.filter fun x => x.view == view && x.semantic != .absent
    let names := (own.constNames ++ own.extraConstNames).qsort Name.quickLt |>.eraseReps
    let ownRows := names.filterMap fun x => (own.constItem x).map fun h => (x, h)
    IO.println s!"{m}: view {view.label}, importAll {imp.importAll}, isModule {d.isModule}, record views {views}, \
      record rows {recRows.size}, own rows {ownRows.size}, own consts {own.constNames.size}, \
      own extra {own.extraConstNames.size}"
    let recNames := recRows.map (·.name)
    let ownNames := ownRows.map (·.1)
    let onlyRec := recNames.filter (!ownNames.contains ·)
    let onlyOwn := ownNames.filter (!recNames.contains ·)
    IO.println s!"  only in the record: {onlyRec.toList.take 5}; only from the data: {onlyOwn.toList.take 5}"
    for (x, j) in recRows.zipIdx do
      match ownRows[j]? with
      | some (n, h) =>
        if n != x.name || h != x.semantic || h != x.exact then
          IO.println s!"  row {j}: record {x.name} sem {x.semantic.hex} ex {x.exact.hex}; data {n} {h.hex}"
          break
      | none => IO.println s!"  row {j}: record {x.name}, no row from the data"; break
  IO.println s!"differ: {differ}"

#eval diag
