/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Init.System.IO
public import Lake.Config.Env
public import Lake.Config.UsageSetup
import Lake.Config.UsagePlan
import Lake.Util.FilePath
import Lean.Data.Json.Parser
import Init.Data.Array.QSort
import Init.Data.String.Legacy
import Std.Data.HashSet.Basic
import Lean.Data.Json.Printer

/-! # `lake usage-toolchain` and `lake usage-setup` -/

open System Lean

namespace Lake

/-- The toolchain inventory (`UsagePlan.ToolchainInventory`) of the toolchain of `env`: the module of each `.olean` in
its library directory, in name order. -/
public def usageToolchain (env : Env) : IO UsagePlan.ToolchainInventory := do
  let dir := env.lean.leanLibDir
  let files ← dir.walkDir
  let mods := files.filterMap fun f => do
    guard (f.extension == some "olean")
    let rel := relPathFrom dir (f.withExtension "")
    return rel.components.foldl (init := .anonymous) Name.str
  return {toolchain := env.leanGithash, modules := mods.qsort fun a b => Name.cmp a b == .lt}

/-- The files of `dir` (not its subdirectories), each with its bytes, in name order. -/
def readRecordFiles (dir : FilePath) : IO (Array (String × ByteArray)) := do
  let entries ← dir.readDir
  let files ← entries.filterMapM fun e => do
    if (← e.path.isDir) then return none
    return some (e.fileName, ← IO.FS.readBinFile e.path)
  return files.qsort (·.1 < ·.1)

def readJsonFile (path : FilePath) : IO Json := do
  match Json.parse (← IO.FS.readFile path) with
  | .ok j => return j
  | .error e => throw <| IO.userError s!"usage-setup: {path} is not JSON: {e}"

def refused (r : UsagePlan.Refusal) : IO.Error :=
  IO.userError s!"usage-setup: refused: {(Json.mkObj [("site", toJson r.1), ("reason", toJson r.2)]).compress}"

def ofRefusal (e : Except UsagePlan.Refusal α) : IO α :=
  match e with
  | .ok a => pure a
  | .error r => throw (refused r)

/-- Reads the records of `dir`, each in a file named by its bytes' digest, with `decode`. -/
def readNamedRecords (dir : FilePath) (decode : Json → Except UsagePlan.Refusal α) : IO (Array α) := do
  (← readRecordFiles dir).mapM fun (name, bytes) => do
    unless name == UsagePlan.recordFileName bytes do
      throw <| IO.userError s!"usage-setup: the record file {dir / name} is not named by the digest of its bytes"
    let some text := String.fromUTF8? bytes
      | throw <| IO.userError s!"usage-setup: the record file {dir / name} is not UTF-8"
    match Json.parse text with
    | .ok j => ofRefusal (decode j)
    | .error e => throw <| IO.userError s!"usage-setup: the record file {dir / name} is not JSON: {e}"

/-- Writes `j` to `dir`, in a file named by its bytes' digest. -/
def writeNamedRecord (dir : FilePath) (j : Json) : IO Unit := do
  let bytes := UsagePlan.recordBytes j
  IO.FS.writeBinFile (dir / UsagePlan.recordFileName bytes) bytes

/--
Writes the setup that the module plan `planFile` describes, with the files of `bindingsFile`
(`UsagePlan.serializeSetup`), to `out`, as the build writes a setup (`UsagePlan.writeSetupFile`). The plan must be of
this toolchain (`toolchain`).
-/
public def writeUsageSetupFile (toolchain : String) (planFile bindingsFile out : FilePath) : IO Unit := do
  let p ← ofRefusal <| UsagePlan.ModulePlan.ofJson? (← readJsonFile planFile)
  unless p.toolchain == toolchain do
    throw <| IO.userError s!"usage-setup-file: the plan is of the toolchain {p.toolchain}, this one is {toolchain}"
  let bindings ← ofRefusal <| UsagePlan.SetupBindings.ofJson? (← readJsonFile bindingsFile)
  let setup ← ofRefusal <| UsagePlan.serializeSetup p bindings
  UsagePlan.writeSetupFile setup out

/--
Plans the modules of one planning unit (`UsagePlan.prepare`, `UsagePlan.planModule`) and writes to `outDir` the plan of
each module (`plans/<module>.json`), the summary of each of its modules (`summaries/`), and the records of the
libraries it holds wholly that its plans reach or that precompile (`libraries/`). With `planOnly?`, a file of module
names one per line, only those modules are planned. Nothing is written when the unit is refused.
-/
public def writeUsageSetup (config inventory manifest headerDir summaryDir libraryDir outDir : FilePath)
    (planOnly? : Option FilePath := none) : IO Unit := do
  let config ← ofRefusal <| UsagePlan.ConfigRecord.ofJson? (← readJsonFile config)
  let inventory ← ofRefusal <| UsagePlan.ToolchainInventory.ofJson? (← readJsonFile inventory)
  let manifest ← ofRefusal <| UsagePlan.SourceManifest.ofJson? (← readJsonFile manifest)
  let headers ← ofRefusal <| UsagePlan.readHeaderRecords (manifest.sources.map (·.path)) (← readRecordFiles headerDir)
  let summaries ← readNamedRecords summaryDir UsagePlan.ModuleSummary.ofJson?
  let libraries ← readNamedRecords libraryDir UsagePlan.LibraryRecord.ofJson?
  let planOnly? ← planOnly?.mapM fun f => do
    let lines := (← IO.FS.readFile f).splitOn "\n" |>.filter (!·.isEmpty)
    return lines.foldl (init := ({} : Std.HashSet Name)) fun s l => s.insert l.toName
  -- Lake's own shared library is preloaded on macOS only, as `Module.computeModuleDeps` does: on Linux the compile's
  -- `LD_LIBRARY_PATH` holds the toolchain's `lib/lean`, where the loader finds it for a library that needs it (C3)
  let st ← ofRefusal <| UsagePlan.prepare
    {config, inventory, manifest, headers, summaries, libraries, loadsLakeShared := Platform.isOSX,
      planOnly?}
    System.Platform.target
  -- the plans go to a directory of their own, renamed into place once every plan is written
  let tmp := outDir / "plans.tmp"
  IO.FS.createDirAll tmp
  try
    for m in st.planned do
      let p ← ofRefusal <| UsagePlan.planModule st m
      IO.FS.writeBinFile (tmp / s!"{m}.json") (UsagePlan.recordBytes p.toJson)
  catch e =>
    IO.FS.removeDirAll tmp
    throw e
  IO.FS.createDirAll (outDir / "summaries")
  IO.FS.createDirAll (outDir / "libraries")
  for s in st.summaries do writeNamedRecord (outDir / "summaries") s.toJson
  for l in st.libraries do writeNamedRecord (outDir / "libraries") l.toJson
  IO.FS.rename tmp (outDir / "plans")

end Lake
