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
the SHA-256 of its bytes. A store without one has `{}` (enabled, generation 0, no identity) and token `"0"`; a read
creates nothing (`updateControl` does).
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

/-- Creates the control `c` only if the store has none (`x-goog-if-generation-match: 0`, or `O_CREAT|O_EXCL` locally,
`Store.createLocalControl`): `false`, writing nothing, when one is there. -/
def createControl (s : Store) (c : Control) : IO (Except String Bool) := do
  if let some sh := s.shared? then
    return (← sh.setControl c "0").mapError (s!"{sh.root}/ctl/cutoff: {·}")
  match ← (s.createLocalControl c).toBaseIO with
  | .ok created =>
    s.memo.control.atomically (set (none : Option (Except String Control)))
    return .ok created
  | .error e => return .error s!"{s.ctlPath}: {e}"

/-- What an update of the control did (`updateControl`). Only `written` wrote anything. -/
public inductive ControlUpdate where
  /-- It wrote the control `c`. -/
  | written (c : Control)
  /-- There was nothing to write: the control is `c`, as `why` says. -/
  | unchanged (c : Control) (why : String)
  /-- The control is not the one the caller expected, or moved while this writer read it. -/
  | stale (why : String)
  /-- The request names a store identity other than the control's, or asks for what the control does not allow. -/
  | refused (why : String)
  /-- The control could not be read. -/
  | unreadable (why : String)

/--
The one path every write of `ctl/cutoff` takes (C4): disable, enable and initialization. It reads the control. When
there is none, the new object gets a fresh store identity and is created only if there is still none
(`createControl`); a writer that loses that race reads again and goes on under the winner's identity. When there is
one, its identity stays: a requested identity (`expectedStore?`) that differs refuses before any write, and `step`'s
control is written with the identity read, conditionally on the control read (`writeControlIf`). `step` gets the
control and whether it is the new object, and gives the control to write, or what to report without writing. An error
when the store refuses the write (an identity that may not write `ctl/`).
-/
public def updateControl (s : Store) (expectedStore? : Option String)
    (step : Control → Bool → Except ControlUpdate Control) : IO (Except String ControlUpdate) := do
  for _ in [0:4] do
    let (c, token) ← match ← readControlAt s with
      | .ok r => pure r
      | .error e => return .ok (.unreadable e)
    if token == "0" then
      if let some e := expectedStore? then
        return .ok (.refused s!"the store has no ctl/cutoff, so no store identity {e}")
      let base : Control := {store := some (← freshStoreId)}
      match step base true with
      | .error u => return .ok u
      | .ok new =>
        let new := {new with store := base.store}
        match ← createControl s new with
        | .ok true => return .ok (.written new)
        | .ok false => continue
        | .error e => return .error e
    else
      if let some e := expectedStore? then
        unless c.store == some e do
          return .ok (.refused s!"ctl/cutoff names store {c.store.getD "(none)"}, not {e}; nothing written")
      match step c false with
      | .error u => return .ok u
      | .ok new =>
        match ← writeControlIf s {new with store := c.store} token with
        | .ok true => return .ok (.written {new with store := c.store})
        | .ok false => return .ok (.stale "another writer changed ctl/cutoff meanwhile; nothing written")
        | .error e => return .error e
  return .ok (.stale "ctl/cutoff was created and changed again while this writer read it; nothing written")

/--
Turns the cutoff off (`Control.disable`) with `reason`, the commit and the toolchain githash of the wrong keep, at the
wall clock's time, through `updateControl`: only while the control is on, and, given `expected?`, only while its
generation is the one the caller read, so that a claim made under another generation (a replay, or one the store has
already acted on) changes nothing.
-/
public def disableControl (s : Store) (reason : String) (commit toolchain : Option String)
    (expected? : Option Nat := none) (expectedStore? : Option String := none) : IO (Except String ControlUpdate) := do
  let now := rfc3339OfSecs (← wallClockSecs).toNat
  updateControl s expectedStore? fun c _ => do
    if let some g := expected? then
      unless c.generation == g do
        throw (.stale s!"the generation is {c.generation}, not {g}; nothing written")
    unless c.enabled do
      throw (.unchanged c s!"already disabled, generation {c.generation}: {c.reason.getD "no reason given"}")
    return c.disable reason commit toolchain now

/-- Creates the store's control if it has none (`updateControl`): enabled at generation 0 with a fresh identity. -/
public def initControl (s : Store) (expectedStore? : Option String := none) : IO (Except String ControlUpdate) :=
  updateControl s expectedStore? fun c new => if new then .ok c else .error (.unchanged c "it exists")

/-- The line an update prints, and the exit code of the command that ran it: 0 when the control is as asked, 2 when it
could not be read, 3 when nothing was written because it moved, 4 when the request was refused. -/
public def ControlUpdate.report : ControlUpdate → String × UInt32
  | .written c => (c.line, 0)
  | .unchanged _ why => (s!"usage control: {why}", 0)
  | .stale why => (s!"usage control: stale: {why}", 3)
  | .refused why => (s!"usage control: refused: {why}", 4)
  | .unreadable why => (s!"usage control: UNKNOWN: {why}", 2)

end Lake.Usage
