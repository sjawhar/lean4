module

import Lean
import Lake.CLI.Resident.Keep

/-!
LINUX-2856, `residentInventory`'s `checkCompare`: rule 10's check keeps a key whose job has a `.nil` trace only where
its rerun's result equals the kept job's by the key's row. `lean --run Compare.lean`, in `lake env`, calls
`Lake.Resident.keepAfterRerun`, the check's decision for one key, for a key of `importInfo`, whose row compares
results, with every other input held equal: a rerun that ends `.ok` with another result is dropped, and a rerun that
ends `.ok` with the kept result is kept. The decision, the rows and the facet's name are looked up by name in an
environment that imports Lake's modules again with their code, since this file's own imports carry no code of Lake's
functions that `lean --run` can call; so this script also runs, and fails, before the decision exists. It prints one
`FAIL:` line for each failed check and exits 1 where there is one.
-/

public section

open Lean Lake Lake.Resident

namespace ResidentCompare

private abbrev Decision := Option KeepRow → Bool → JobResult Opaque → JobResult Opaque → Bool

private unsafe def evalUnsafe (α : Type) (env : Environment) (name : Name) : IO α :=
  IO.ofExcept <| env.evalConst α {} name (checkMeta := false)

@[implemented_by evalUnsafe]
private opaque evalIn (α : Type) (env : Environment) (name : Name) : IO α

-- `Lake.POpaque.mk`'s own body, which this file cannot call
private unsafe def toOpaqueUnsafe (info : ModuleImportInfo) : Opaque := unsafeCast info

@[implemented_by toOpaqueUnsafe]
private opaque toOpaque (info : ModuleImportInfo) : Opaque

-- Built from constructors alone: `BuildTrace.nil` and the structures' defaults are Lake's code
private def nilTrace : BuildTrace :=
  { caption := "<nil>", inputs := #[], hash := ⟨1723⟩, mtime := (⟨0, 0⟩ : IO.FS.SystemTime) }

private def state : JobState :=
  { log := ⟨#[]⟩, action := .unknown, wantsRebuild := false, canceled := false, trace := nilTrace, buildTime := 0,
    slotPrio := .max, slotWait := 0, built := false }

private def info (h : UInt64) : ModuleImportInfo :=
  let t := {nilTrace with hash := ⟨h⟩}
  { directArts := {}, trace := t, transTrace := t, metaTransTrace := t, allTransTrace := t, legacyTransTrace := t,
    irSigTrace := t, irSigTransTrace := t }

private def ok (h : UInt64) : JobResult Opaque :=
  .ok (toOpaque (info h)) state

private def check (fails : IO.Ref Nat) (ok : Bool) (message : String) : IO Unit := do
  unless ok do
    IO.println s!"FAIL: residentInventory checkCompare: {message}"
    fails.modify (· + 1)

end ResidentCompare

open ResidentCompare in
def main : IO UInt32 := do
  let env ← importModules #[{ module := `Lake.CLI.Resident.Keep }] {}
  let fails ← IO.mkRef 0
  unless env.contains `Lake.Resident.keepAfterRerun do
    IO.println "FAIL: residentInventory checkCompare: Lake.Resident.keepAfterRerun is missing"
    return 1
  let decide ← evalIn Decision env `Lake.Resident.keepAfterRerun
  let facet ← evalIn Name env `Lake.Module.importInfoFacet
  let rows ← evalIn (Array KeepRow) env `Lake.Resident.keepRows
  let some row := rows.find? (·.facet == facet)
    | IO.println s!"FAIL: residentInventory checkCompare: keepRows has no row of {facet}"
      return 1
  let compares := match row.compare with
    | .result _ => true
    | .trace => false
  check fails compares s!"the row of {facet} compares by trace, so no result of it is compared"
  check fails (!decide (some row) false (ok 1) (ok 2))
    s!"a rerun of {facet} that ends .ok with another result is kept"
  check fails (decide (some row) false (ok 1) (ok 1))
    s!"a rerun of {facet} that ends .ok with the kept result is dropped"
  let n ← fails.get
  IO.println s!"residentInventory checkCompare: {n} failures"
  return if n == 0 then 0 else 1

end
