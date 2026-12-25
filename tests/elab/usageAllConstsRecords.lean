module
import all Lean.Util.ModuleUsage.ContribWriter  -- for `OwnData`, the toolchain modules' items from their data
import all Lean.Environment  -- for the module data the compile loaded and each module's effective import
import all Lean.ConstTrie  -- for `SealedData.get`
public meta import Lean
/-! Diagnostic (never merged): the record's allConsts item against the one from the data, each module in the view the
writer serves it at (`Selector.view? .loaded`), split by view. -/
open Lean ModuleUsage

meta def diag : CoreM Unit := do
  let env ← getEnv
  let libDir ← getLibDir (← getBuildDir)
  let data := env.header.moduleDataSealed.get
  let mut counts : Std.HashMap String (Nat × Nat × Array Name) := {}
  for i in [0:data.size] do
    let m := env.header.moduleNamesRaw[i]!
    let d := data[i]!
    let imp := env.header.modulesRaw[i]!
    let entry : ClosureEntry := {
      module := m, importAll := imp.importAll, isExported := imp.isExported, isMeta := imp.isMeta
      irPhases := imp.irPhases, hasData := imp.hasData, hasIR := imp.hasIR, isModule := d.isModule }
    let view := (Selector.view? .loaded d.isModule entry).getD .plain
    let path := modToFilePath libDir m "qcontrib"
    unless ← path.pathExists do continue
    let r ← IO.ofExcept (Contrib.decode? (← IO.FS.readBinFile path))
    -- the writer's old item: `ownIn?` gives the `ir` view no constants
    let ownItem := if view == .ir then none else (OwnData.ofModuleData m view d fun _ => none).allConstsItem?
    let recItem := r.allConstsItem? view
    let (n, k, ms) := counts.getD view.label (0, 0, #[])
    counts := counts.insert view.label
      (n + 1, if recItem == ownItem then k else k + 1, if recItem == ownItem || ms.size ≥ 5 then ms else ms.push m)
    if recItem != ownItem && ms.size == 0 then
      let rows := r.consts.filter fun x => x.view == view && x.semantic != .absent
      IO.println s!"{m} ({view.label}): record rows {rows.size}, record item {recItem.isSome}, data item {ownItem.isSome}"
  for (v, (n, k, ms)) in counts.toList do
    IO.println s!"view {v}: modules {n}, differ {k}, first {ms}"

#eval diag
