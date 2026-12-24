/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lake.Build.Module
import Lake.Build.Common
import Lake.Util.Sha256
import Init.Data.Random

/-!
# The sampled recompile (`lake usage audit sample`)

A keep claims that the module's outputs are the ones a fresh compile would make. The audit takes that claim at its word
for a sample of the workspace's kept modules: it compiles each again, with its current setup, into a scratch directory,
and compares every output part byte for byte with the kept one.
-/

open Lean System

namespace Lake.Usage

/-- The audit of one module: each output part whose fresh bytes are not the kept ones (missing on one side included). -/
public structure AuditOutcome where
  module : Name
  differs : Array String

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

/-- The parts among `pairs` (each part with its fresh and its kept file) whose bytes differ or that one side lacks. -/
def differingParts (pairs : Array (String × FilePath × FilePath)) : IO (Array String) :=
  pairs.filterMapM fun (part, fresh, kept) => do
    let digest (f : FilePath) : IO (Option Sha256) := do
      if (← f.pathExists) then some <$> sha256File f else pure none
    let a ← digest fresh
    let b ← digest kept
    return if a.isSome && a == b then none else some part

/--
Audits `n` kept modules of the workspace, chosen by `seed` (`sampleOf`): each compiled again into its own directory under
`dir` (`Module.recompileInto`), its outputs compared with the kept ones.
-/
public def auditSample (n seed : Nat) (dir : FilePath) : FetchM (Job AuditResult) := do
  let mut mods : Array Module := #[]
  for pkg in (← getWorkspace).packages do
    for lib in pkg.leanLibs do
      mods := mods ++ (← (← lib.modules.fetch).await)
  let mods := mods.foldl (init := (#[] : Array Module)) fun acc m =>
    if acc.any (·.name == m.name) then acc else acc.push m
  let kept ← keptModules mods
  let sample := sampleOf kept n seed
  let jobs ← sample.mapM fun mod => do
    (← mod.recompileInto (dir / mod.name.toString)).mapM fun pairs =>
      return {module := mod.name, differs := ← differingParts pairs : AuditOutcome}
  return (Job.collectArray jobs "audit").map fun sampled => {seed, kept := kept.size, sampled}

end Lake.Usage
