/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lake.Build.Module
public import Lake.Build.Usage.Contracts
import Lake.Build.Common
import Lake.Util.Sha256
import Init.Data.Random

/-!
# The sampled recompile (`lake usage audit sample`)

A keep claims that the module's outputs are the ones a fresh compile would make. The audit takes that claim at its word
for a sample of the workspace's kept modules: it compiles each again, with its current setup, into a scratch directory,
and compares every output part byte for byte with the kept one as the audit found it, before anything ran. It writes
nothing of the workspace: the builds of the setups run under `--no-build` (`Workspace.tryNoBuild`), so a sampled module
whose setup would need a module built again (an import whose outputs are not the ones its trace records) is not
compared, and no output the audit compares is repaired before it is read.
-/

open Lean System

namespace Lake.Usage

/--
The audit of one module: each output part whose fresh bytes are not the kept ones (missing on one side included), or,
when it was not compiled again, why (`unknown?`).
-/
public structure AuditOutcome where
  module : Name
  differs : Array String := #[]
  unknown? : Option String := none

/-- An audit: the seed of its sample, how many workspace modules a keep wrote, and each sampled module's outcome. -/
public structure AuditResult where
  seed : Nat
  kept : Nat
  sampled : Array AuditOutcome

/-- The modules among `mods` whose Lake trace a keep wrote (`SavedTrace.usageKeep?`), sorted by name. -/
public def keptModules (mods : Array Module) : LogIO (Array Module) := do
  let kept ← mods.filterM fun mod => return (← readTraceFile mod.traceFile).usageKeep?.isSome
  return kept.qsort (·.name.toString < ·.name.toString)

/-- `n` of `xs` (all of them when it holds no more), chosen by the generator seeded with `seed`, in the order chosen. -/
public def sampleOf (xs : Array α) (n seed : Nat) : Array α := Id.run do
  let mut pool := xs
  let mut out := #[]
  let mut gen := mkStdGen seed
  while out.size < n && !pool.isEmpty do
    let (i, g) := randNat gen 0 (pool.size - 1)
    gen := g
    if h : i < pool.size then out := out.push pool[i]
    pool := pool.eraseIdxIfInBounds i
  return out

/-- The SHA-256 of the file `f`, `none` when it does not exist. -/
def fileDigest? (f : FilePath) : IO (Option Sha256) := do
  if (← f.pathExists) then some <$> sha256File f else pure none

/--
The workspace's kept modules and `n` of them chosen by `seed` (`sampleOf`): what the audit compiles again. Builds
nothing but the libraries' module lists.
-/
public def auditSelection (n seed : Nat) : FetchM (Job (Nat × Array Module)) := do
  let mut mods : Array Module := #[]
  for pkg in (← getWorkspace).packages do
    for lib in pkg.leanLibs do
      for m in (← (← lib.modules.fetch).await) do
        unless mods.any (·.name == m.name) do mods := mods.push m
  let kept ← keptModules mods
  return Job.pure (kept.size, sampleOf kept n seed)

/--
Each output part (`Lake.Usage.outputParts`) of `mod` in its build directory with its SHA-256 as the audit finds it,
`none` where the part is absent: read before any build of the audit runs, so that nothing the audit runs can change
what it compares.
-/
public def keptParts (mod : Module) : IO (Array (String × Option Sha256)) :=
  Lake.Usage.outputParts.filterMapM fun part => do
    let some file := mod.outputPartFile? part | return none
    return some (part, ← fileDigest? file)

/--
The parts whose fresh bytes (`fresh`, each part with this audit's file, `Module.recompileInto`) are not the ones the
audit found (`found`, `keptParts`), or that one side lacks.
-/
public def differingParts (fresh : Array (String × FilePath × FilePath)) (found : Array (String × Option Sha256)) :
    IO (Array String) := do
  let parts := (fresh.map (·.1) ++ (found.filter (·.2.isSome)).map (·.1)).toList.eraseDups.toArray
  parts.filterMapM fun part => do
    let a ← match fresh.find? (·.1 == part) with
      | some (_, file, _) => fileDigest? file
      | none => pure none
    let b := (found.find? (·.1 == part)).bind (·.2)
    return if a.isSome && a == b then none else some part

end Lake.Usage
