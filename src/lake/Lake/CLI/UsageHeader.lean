/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Init.System.IO
import Lake.Config.UsageHeader
import Lean.Elab.ParseImportsFast
import Std.Data.HashSet.Basic

/-! # `lake usage-header` -/

open System

namespace Lake

/--
Writes the header record (`Lake.UsagePlan.HeaderRecord`) of each source of `files` to `outDir`, each in a file named by
its bytes' digest (`Lake.UsagePlan.recordFileName`). The headers are read with Lake's own header reader
(`Lean.parseImports'`), as a build reads them, and no workspace is loaded. Every source is read before any record is
written, so a source that cannot be read or parsed leaves `outDir` as it was. A source given twice is refused.
-/
public def writeUsageHeaders (outDir : FilePath) (files : Array String) : IO Unit := do
  if files.isEmpty then
    throw <| IO.userError "usage-header: no source file given"
  let mut seen : Std.HashSet String := {}
  for f in files do
    if seen.contains f then
      throw <| IO.userError s!"usage-header: the source {f} is given twice"
    seen := seen.insert f
  let records ← files.mapM fun (f : String) => do
    let header ← Lean.parseImports' (← IO.FS.readFile (FilePath.mk f)) f
    return UsagePlan.HeaderRecord.ofHeader f header
  IO.FS.createDirAll outDir
  for r in records do
    let bytes := r.bytes
    IO.FS.writeBinFile (outDir / UsagePlan.recordFileName bytes) bytes

end Lake
