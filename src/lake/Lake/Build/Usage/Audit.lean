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
import Lake.Util.IO

/-!
# The audits and the control's writes

A keep claims that the module's outputs are the ones a fresh compile would make. The sampled recompile (`lake usage
audit sample`) takes that claim at its word for a sample of the workspace's kept modules: it compiles each again, with
its current setup, into a scratch directory, and compares every output part byte for byte with the kept one.

A confirmed wrong keep turns the cutoff off (`disableControl`): `ctl/cutoff` goes off one generation later, through a
write conditional on the control the writer read, so that two writers never lose each other's change.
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
      for m in (← (← lib.modules.fetch).await) do
        unless mods.any (·.name == m.name) do mods := mods.push m
  let kept ← keptModules mods
  let sample := sampleOf kept n seed
  let jobs ← sample.mapM fun mod => do
    (← mod.recompileInto (dir / mod.name.toString)).mapM fun pairs =>
      return {module := mod.name, differs := ← differingParts pairs : AuditOutcome}
  return (Job.collectArray jobs "audit").map fun sampled => {seed, kept := kept.size, sampled}

/-! ## The control, as a command reads and writes it -/

/--
The store's control as a command reads it, with the token that a conditional write over it compares (`writeControlIf`):
the shared backend's `ctl/cutoff` and its object generation when the store has one, else the local file and the hex of
the SHA-256 of its bytes. A store without one has `{}` (enabled, generation 0) and token `"0"`.
-/
public def readControlAt (s : Store) : IO (Except String (Control × String)) := do
  if let some sh := s.shared? then
    return (← sh.readControl).mapError (s!"{sh.root}/ctl/cutoff: {·}")
  match ← (IO.FS.readBinFile s.ctlPath).toBaseIO with
  | .error (.noFileOrDirectory ..) => return .ok ({}, "0")
  | .error e => return .error s!"{s.ctlPath}: {e}"
  | .ok bytes =>
    let some text := String.fromUTF8? bytes | return .error s!"{s.ctlPath}: not UTF-8"
    match Json.parse text >>= Control.fromJson? with
    | .ok c => return .ok (c, (sha256Bytes bytes).hex)
    | .error e => return .error s!"{s.ctlPath}: {e}"

/--
Writes the control `c` only over the one read with `token` (`readControlAt`): `false`, writing nothing, if another writer
changed it since. The shared backend compares its object generation (HTTP 412); the local file is compared under an
exclusive lock of `ctl/cutoff.lock`, which every write here holds.
-/
public def writeControlIf (s : Store) (c : Control) (token : String) : IO (Except String Bool) := do
  if let some sh := s.shared? then
    return (← sh.setControl c token).mapError (s!"{sh.root}/ctl/cutoff: {·}")
  let write : IO Bool := do
    createParentDirs s.ctlPath
    let h ← IO.FS.Handle.mk (s.ctlPath.addExtension "lock") .append
    h.lock (exclusive := true)
    try
      let now ← match ← (IO.FS.readBinFile s.ctlPath).toBaseIO with
        | .error (.noFileOrDirectory ..) => pure "0"
        | .error e => throw e
        | .ok bytes => pure (sha256Bytes bytes).hex
      if now != token then return false
      writeBinAtomic s.ctlPath (canonicalJson c.toJson).toUTF8
      s.memo.control.atomically (set (none : Option (Except String Control)))
      return true
    finally
      h.unlock
  match ← write.toBaseIO with
  | .ok b => return .ok b
  | .error e => return .error s!"{s.ctlPath}: {e}"

/-- What a disable did (`disableControl`). -/
public inductive DisableOutcome where
  /-- It wrote the control `c`. -/
  | disabled (c : Control)
  /-- The control `c` was off already: nothing was written. -/
  | already (c : Control)
  /-- The control's generation is `now`, not the one the caller read: nothing was written. -/
  | stale (now : Nat)
  /-- Another writer changed the control between this read and this write: nothing was written. -/
  | raced
  /-- The control could not be read: nothing was written. -/
  | unreadable (why : String)

/--
Turns the cutoff off (`Control.disable`) with `reason`, the commit and the toolchain githash of the wrong keep, at the
wall clock's time: only while the control is on, and, given `expected?`, only while its generation is the one the caller
read, so that a claim made under another generation (a replay, or one the store has already acted on) changes nothing.
An error when the store refuses the write (an identity that may not write `ctl/`).
-/
public def disableControl (s : Store) (reason : String) (commit toolchain : Option String)
    (expected? : Option Nat := none) : IO (Except String DisableOutcome) := do
  let (c, token) ← match ← readControlAt s with
    | .ok r => pure r
    | .error e => return .ok (.unreadable e)
  if let some g := expected? then
    unless c.generation == g do return .ok (.stale c.generation)
  unless c.enabled do return .ok (.already c)
  let c' := c.disable reason commit toolchain (rfc3339OfSecs (← wallClockSecs).toNat)
  match ← writeControlIf s c' token with
  | .ok true => return .ok (.disabled c')
  | .ok false => return .ok .raced
  | .error e => return .error e

/-- The line a disable prints, and the exit code of the command that ran it: 0 when the cutoff is off now, 2 when the
control could not be read, 3 when nothing was written because the control moved. -/
public def DisableOutcome.report : DisableOutcome → String × UInt32
  | .disabled c => (c.line, 0)
  | .already c => (s!"usage control: already disabled, generation {c.generation}: {c.reason.getD "no reason given"}", 0)
  | .stale now => (s!"usage control: stale: the generation is {now}, not the one given; nothing written", 3)
  | .raced => ("usage control: stale: another writer changed ctl/cutoff meanwhile; nothing written", 3)
  | .unreadable why => (s!"usage control: UNKNOWN: {why}", 2)

end Lake.Usage
