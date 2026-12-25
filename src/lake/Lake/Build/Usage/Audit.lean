/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lake.Build.Module
public import Lake.Build.Usage.Contracts
public import Lake.Build.Usage.Manifest
import Lake.Build.Common
import Lake.Util.Sha256
import Init.Data.Random
import Lake.Util.IO
import Init.Data.String.Legacy
import Init.While
import Lake.Build.Usage.Decide
import Lean.Util.ModuleUsage.Contrib
import Lean.Util.ModuleUsage.Trace

/-!
# The audits and the control's writes

A keep claims that the module's outputs are the ones a fresh compile would make. The sampled recompile (`lake usage
audit sample`) takes that claim at its word for a sample of the workspace's kept modules: a build that builds nothing and
takes no lock gathers each one's compile (`auditSampleKept`, `SamplePick.ofPlan`); each compile then runs from copies
of its inputs into a scratch directory (`auditSampled`), and every output part it makes is compared with the keep's
store entry. A
difference is compiled twice more from clean: two that agree with each other and differ from the entry confirm it;
otherwise the module is nondeterministic.

A confirmed wrong keep turns the cutoff off (`disableControl`): `ctl/cutoff` goes off one generation later, through a
write conditional on the control the writer read, so that two writers never lose each other's change.
-/

open Lean System

namespace Lake.Usage

/-! ## The sampled audit: what the build gathers -/

/-- The modules among `mods` whose Lake trace a keep wrote, each with that keep (`SavedTrace.usageKeep?`), sorted by
name. -/
public def keptModules (mods : Array Module) : LogIO (Array (Module × UsageKeep)) := do
  let kept ← mods.filterMapM fun mod => return (← readTraceFile mod.traceFile).usageKeep?.map (mod, ·)
  return kept.qsort (·.1.name.toString < ·.1.name.toString)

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

/-- A sample's seed from a digest (`lake usage audit sample --decisions FILE`: the SHA-256 of `FILE`): its first 15
hexadecimal digits as a number. -/
public def seedOfDigest (d : Sha256) : Nat :=
  (d.hex.toList.take 15).foldl (init := 0) fun acc c =>
    acc * 16 + if c.isDigit then c.toNat - '0'.toNat else c.toNat - 'a'.toNat + 10

/--
One sampled kept module as the audit gathered it (`SamplePick.ofPlan`): its keep's decision record (`keepRecord`, from
the build's decision records) and its compile (`Module.compilePlan`), or why it could not be gathered (in a check that
builds nothing, an input is not up to date).
-/
public structure SamplePick where
  module : Name
  keepRecord : Json
  plan : Except String CompilePlan

/--
The decision records of `text` (a build's `LAKE_USAGE_DECISIONS` file, one DECISION.json line each) that keep: of each
module, its last decision, when that decision keeps, as its JSON.
-/
public def keepsOfDecisions (text : String) : NameMap Json :=
  (text.splitOn "\n").foldl (init := {}) fun m line =>
    match Json.parse line with
    | .ok j => match DecisionRecord.fromJson? j with
      | .ok r =>
        if r.record matches .decision then
          if r.verdict == some "keep" then m.insert r.module j else m.erase r.module
        else m
      | .error _ => m
    | .error _ => m

/--
The modules of the workspace's libraries that the build kept (`keeps`, `keepsOfDecisions`), whatever their traces say
now (a later build may have compiled one again), sorted by name, with how many of `keeps` are of no library of the
workspace. Run by `Workspace.tryNoBuild`, it builds nothing.
-/
public def auditSampleKept (keeps : NameMap Json) : FetchM (Job (Array Module × Nat)) := do
  let mut seen : NameSet := {}
  let mut mods : Array Module := #[]
  for pkg in (← getWorkspace).packages do
    for lib in pkg.leanLibs do
      for m in (← (← lib.modules.fetch).await) do
        if keeps.contains m.name && !seen.contains m.name then
          seen := seen.insert m.name
          mods := mods.push m
  let outside := keeps.foldl (init := 0) fun n k _ => if seen.contains k then n else n + 1
  return .pure (mods.qsort (·.name.toString < ·.name.toString), outside)

/--
The sampled module `mod` (with its record from the build's decision records, `record`) as the audit takes it: with its
compile plan (`Module.compilePlan`), or why there is none: a module whose compile would need a build first is stale.
-/
public def SamplePick.ofPlan (mod : Module) (record : Json) (plan? : Option CompilePlan) : SamplePick :=
  {module := mod.name, keepRecord := record
   plan := match plan? with
    | some p => .ok p
    | none => .error "its compile cannot be gathered without building: an input is not up to date"}

/-! ## The control, as a command reads and writes it -/

/--
The store's control as a command reads it, with the token that a conditional write over it compares (`writeControlIf`):
the shared backend's `ctl/cutoff` and its object generation when the store has one, else the local file and the hex of
the SHA-256 of its bytes. A store without one has `{}` (enabled, generation 0, no identity) and token `"0"`; a read
creates nothing (`updateControl` does).
-/
public def readControlAt (s : Store) : IO (Except String (Control × String)) := do
  if let some sh := s.shared? then
    return ← sh.readControl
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
    return ← sh.setControl c token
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
    return ← sh.setControl c "0"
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
control and whether it is the new object, and gives the control to write, or what to report without writing. With
`retryLost`, a write that another writer's change made lose is tried again on the control read anew (a step that holds
whatever the generation, such as a disable that expects none); else it reports `stale`. An error when the store refuses
the write (an identity that may not write `ctl/`).
-/
public def updateControl (s : Store) (expectedStore? : Option String)
    (step : Control → Bool → Except ControlUpdate Control) (retryLost := false) :
    IO (Except String ControlUpdate) := do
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
        | .ok false => if retryLost then continue else
          return .ok (.stale "another writer changed ctl/cutoff meanwhile; nothing written")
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
  updateControl s expectedStore? (retryLost := expected?.isNone) fun c _ => do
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

/--
Re-enables the cutoff (`Control.enable`) on the audit `r` of run `run`, through `updateControl`: only while
`AuditRecord.enableRefusal?` finds nothing against the control read there (the store at `target`, whose shared store's
root is `shared?`), which the write is conditional on.
-/
public def enableControl (s : Store) (r : AuditRecord) (run target : String) (shared? : Option String) :
    IO (Except String ControlUpdate) := do
  let now := rfc3339OfSecs (← wallClockSecs).toNat
  updateControl s none fun c _ =>
    match r.enableRefusal? run target shared? c with
    | some why => .error (.refused s!"ctl/audits/{run}: {why}; nothing written")
    | none => .ok (c.enable run r.commit r.toolchain now)

/-! ## Objects under the store's root -/

/-- The root of `s` as an audit record names it (`AuditRecord.target`, `staging`): the shared store's URL root when `s`
has a shared backend, else its local directory. -/
public def Store.rootName (s : Store) : String :=
  match s.shared? with
  | some sh => sh.root
  | none => s.root.toString

/-- Creates the object `path` under the store's root with `bytes` only if there is none (`x-goog-if-generation-match:
0`, or a link of a file of its own locally, which fails if the name exists): `false`, writing nothing, when one is
there. -/
public def Store.createObject (s : Store) (path : String) (bytes : ByteArray) : IO (Except String Bool) := do
  if let some sh := s.shared? then
    let url := sh.service.remoteUsageUrl path
    let some text := String.fromUTF8? bytes | return .error s!"{url}: not UTF-8"
    return ← tryLog do
      let r ← sh.service.putRemoteObjectIf url text "0"
      if r.code == 200 || r.code == 201 then return true
      if r.code == 412 then return false
      error s!"{url}: the write got HTTP {r.code}"
  let file := s.root / path
  let create : IO Bool := do
    createParentDirs file
    let tmp : FilePath := s!"{file}.new.{← IO.Process.getPID}.{(← IO.getRandomBytes 8).foldl (· * 256 + ·.toNat) 0}"
    try
      IO.FS.writeBinFile tmp bytes
      match ← (IO.FS.hardLink tmp file).toBaseIO with
      | .ok () => return true
      | .error (.alreadyExists ..) => return false
      | .error e => throw e
    finally
      discard <| (removeFileIfExists tmp).toBaseIO
  match ← create.toBaseIO with
  | .ok b => return .ok b
  | .error e => return .error s!"{file}: {e}"

/-- The manifest that a command's argument names: a shared store's object (`<root>/usage/v1/<path>`, read with that
store's token), or a file. With its bytes, which `AuditRecord.manifestSha256` names. -/
public def loadManifestArg (arg : String) : IO (Manifest × ByteArray) := do
  let bytes ← if isStoreUrl arg then
      match arg.splitOn ("/" ++ storeLayout ++ "/") with
      | [pre, path] =>
        let sh ← IO.ofExcept (SharedStore.ofUrl (pre ++ "/" ++ storeLayout))
        match ← sh.getObject? path with
        | .ok (some b) => pure b
        | .ok none => throw <| IO.userError s!"{arg}: there is no such manifest"
        | .error e => throw <| IO.userError s!"{arg}: {e}"
      | _ => throw <| IO.userError s!"{arg}: a manifest URL names an object under a store's `/{storeLayout}/`"
    else IO.FS.readBinFile arg
  match Manifest.ofBytes? bytes with
  | .ok m => return (m, bytes)
  | .error e => throw <| IO.userError s!"{arg}: {e}"

/-! ## The clean audit, and the ingestion of the merge-queue sample -/

/-- One compile of a module as an audit compares it: the compile identity it is of, if known, and each output part with
its SHA-256 (`none`: the compile did not make it). -/
public structure CompileParts where
  identity : Option Sha256
  parts : Array (String × Option Sha256)

/-- A manifest row's compile: its identity, each output part, and its contribution record as the part `qcontrib`. -/
public def CompileParts.ofManifest (m : ManifestModule) : CompileParts :=
  {identity := some m.identity,
   parts := m.parts.map (fun (p, d?) => (p, d?.map (·.sha256))) |>.push ("qcontrib", m.contrib.map (·.sha256))}

/-- An entry's compile: its identity, each output part, and its contribution record as the part `qcontrib`. -/
public def CompileParts.ofEntry (e : Entry) : CompileParts :=
  {identity := some e.identity, parts := e.outputs.push ("qcontrib", some e.contrib)}

/-- The output parts an audit compares: every part but the log, which no importer reads and which names paths of the
machine that compiled. -/
public def auditedParts : Array String := outputParts.filter (· != "log")

/-- The parts a Lake-mode audit compares (`lake usage audit clean` in a workspace): `auditedParts` and the contribution
record `qcontrib`, which the clean build's entries and the fresh compiles both make; the record is what the importers'
decisions read, and what a postponed module's code-generation job reads. -/
public def lakeAuditedParts : Array String := auditedParts.push "qcontrib"

def partOf (parts : Array (String × Option Sha256)) (p : String) : Option Sha256 :=
  (parts.findSome? fun (q, d?) => if q == p then some d? else none).join

/-- The parts among `among` on which `a` and `b` differ: made by one and not the other, or with other bytes. -/
public def partsDiffering (among : Array String) (a b : Array (String × Option Sha256)) : Array String :=
  among.filter fun p => partOf a p != partOf b p

/-- What an audit found for one kept module (`CleanModule`). -/
public inductive CleanOutcome where
  /-- Its clean compile made what the cutoff build kept. -/
  | same
  /-- Its clean compile is of another identity, or there is none, as `why` says: nothing to compare. -/
  | notComparable (why : String)
  /-- Its clean compile differs on `parts`; no fresh compiles were given to confirm it. -/
  | needsConfirmation (parts : Array String)
  /-- Two more fresh compiles agree with each other and differ from the kept outputs on `parts`: a wrong keep. -/
  | confirmed (parts : Array String)
  /-- Fresh compiles of it differ from each other on `parts` (or agree with the kept outputs where the clean one did
  not): the compile is not deterministic, so its keep is neither confirmed nor cleared. -/
  | nondeterministic (parts : Array String)

/-- One kept module of a cutoff build (`source` names its manifest) and what the audit found. -/
public structure CleanModule where
  module : Name
  source : String
  outcome : CleanOutcome

/--
The first step for one kept module: its clean compile `clean?` against what the cutoff build in `source` kept (`kept`),
over the parts `among`: `.error why` when there is nothing to compare (no clean compile, an unknown or another
identity), else the parts that differ (none: the same).
-/
public def compareClean (kept : CompileParts) (clean? : Option CompileParts) (among : Array String) (source : String) :
    Except String (Array String) :=
  match clean? with
  | none => .error "it has no clean compile"
  | some c =>
    match c.identity, kept.identity with
    | some ci, some ki =>
      if ci != ki then .error s!"identity {ci} here, {ki} in {source}" else .ok (partsDiffering among kept.parts c.parts)
    | _, _ => .error "its compile identity is not known"

/--
The outcome of a kept module whose clean compile differs on `differs`, given two more fresh compiles of it. Only the
parts of `among` that a fresh compile made (a digest, not `none` and not left out) are compared: a part that the fresh
path does not make (in Lake mode, the code-generation outputs of a module that postpones code generation, its IR record
`ir.qcontrib` included, which its code-generation job writes, not its compile) can be neither confirmed nor cleared, so
a mismatch on such parts alone is not comparable, never a disable.
-/
public def confirmMismatch (kept : CompileParts) (differs : Array String) (f1 f2 : CompileParts) (among : Array String) :
    CleanOutcome :=
  if f1.identity != kept.identity || f2.identity != kept.identity then
    .notComparable "a fresh compile is of another identity"
  else
    let made := among.filter fun p => (partOf f1.parts p).isSome || (partOf f2.parts p).isSome
    if !differs.any made.contains then
      .notComparable s!"its fresh compiles do not make {", ".intercalate differs.toList}"
    else
      let d12 := partsDiffering made f1.parts f2.parts
      if !d12.isEmpty then .nondeterministic d12
      else
        let dk := partsDiffering made kept.parts f1.parts
        if dk.isEmpty then .nondeterministic differs else .confirmed dk

/--
The clean audit's comparison: each kept module (`kept`, with the name of the manifest that says so) against
its clean compile (`clean`), over the parts `among`; each mismatch against two more fresh compiles (`confirm`, which
gives `.error why` when they cannot be had for the module), or, without `confirm`, left for confirmation.
-/
public def auditKept (kept : Array (String × Name × CompileParts)) (clean : Name → IO (Option CompileParts))
    (confirm? : Option (Name → IO (Except String (CompileParts × CompileParts)))) (among : Array String) :
    IO (Array CleanModule) :=
  kept.mapM fun (source, module, k) => do
    let outcome : CleanOutcome ← match compareClean k (← clean module) among source with
      | .error why => pure (.notComparable why)
      | .ok differs =>
        if differs.isEmpty then pure .same
        else match confirm? with
          | none => pure (.needsConfirmation differs)
          | some confirm =>
            match ← confirm module with
            | .ok (f1, f2) => pure (confirmMismatch k differs f1 f2 among)
            | .error why => pure (.notComparable s!"its fresh compiles: {why}")
    return {module, source, outcome}

/-- An audit's counts: kept modules, those compared (identity equal), not comparable, confirmed mismatches and
nondeterministic modules, and those left for confirmation. -/
public structure CleanCounts where
  kept : Nat
  compared : Nat
  notComparable : Nat
  differ : Nat
  nondeterministic : Nat
  confirm : Array Name

public def CleanCounts.of (ms : Array CleanModule) : CleanCounts :=
  let init : CleanCounts :=
    {kept := ms.size, compared := 0, notComparable := 0, differ := 0, nondeterministic := 0, confirm := #[]}
  ms.foldl (init := init) fun c m =>
    match m.outcome with
    | .same => {c with compared := c.compared + 1}
    | .notComparable _ => {c with notComparable := c.notComparable + 1}
    | .needsConfirmation _ => {c with compared := c.compared + 1, confirm := c.confirm.push m.module}
    | .confirmed _ => {c with compared := c.compared + 1, differ := c.differ + 1}
    | .nondeterministic _ => {c with compared := c.compared + 1, nondeterministic := c.nondeterministic + 1}

/-- The lines an audit prints: one per kept module that is not the same (`usage audit: differs: <Module>: <parts>
(confirmed)`, `nondeterministic: <Module>: <parts>`, `not comparable: <Module>: <why>`, `needs confirmation: <Module>`),
then `usage audit: <N> kept modules recompiled, <D> differ`, or `UNKNOWN` when it compared nothing. The JSON
(`CleanCounts.json`) names the manifest each module came from. -/
public def CleanCounts.lines (c : CleanCounts) (ms : Array CleanModule) : Array String := Id.run do
  let mut out := #[]
  for m in ms do
    match m.outcome with
    | .same => pure ()
    | .notComparable why => out := out.push s!"usage audit: not comparable: {m.module}: {why}"
    | .needsConfirmation _ => out := out.push s!"usage audit: needs confirmation: {m.module}"
    | .confirmed ps => out := out.push s!"usage audit: differs: {m.module}: {", ".intercalate ps.toList} (confirmed)"
    | .nondeterministic ps => out := out.push s!"usage audit: nondeterministic: {m.module}: {", ".intercalate ps.toList}"
  if c.compared == 0 then
    out := out.push s!"usage audit: UNKNOWN: no kept module could be compared ({c.kept} kept, {c.notComparable} not \
      comparable)"
  else
    out := out.push s!"usage audit: {c.compared} kept modules recompiled, {c.differ} differ"
  return out

/-- The audit as one JSON object (`--json`). -/
public def CleanCounts.json (c : CleanCounts) (ms : Array CleanModule) : Json :=
  let outcomeJson (o : CleanOutcome) : String × Json := match o with
    | .same => ("same", .null)
    | .notComparable why => ("notComparable", .str why)
    | .needsConfirmation ps => ("needsConfirmation", Lean.toJson ps)
    | .confirmed ps => ("confirmed", Lean.toJson ps)
    | .nondeterministic ps => ("nondeterministic", Lean.toJson ps)
  Json.mkObj [("kept", Lean.toJson c.kept), ("compared", Lean.toJson c.compared),
    ("notComparable", Lean.toJson c.notComparable), ("differ", Lean.toJson c.differ),
    ("nondeterministic", Lean.toJson c.nondeterministic), ("confirm", Lean.toJson (c.confirm.map (·.toString))),
    ("modules", Lean.toJson <| ms.map fun m =>
      let (o, detail) := outcomeJson m.outcome
      Json.mkObj [("module", .str m.module.toString), ("source", .str m.source), ("outcome", .str o),
        ("detail", detail)])]

/-- The exit code of an audit: 2 when it compared nothing, 1 on a confirmed mismatch, 3 when mismatches wait for
confirmation, else 0. -/
public def CleanCounts.exitCode (c : CleanCounts) : UInt32 :=
  if c.compared == 0 then 2 else if c.differ > 0 then 1 else if !c.confirm.isEmpty then 3 else 0

/-- The reason a disable gives for the confirmed mismatches of `ms`, found by `what` (an audit of a commit, or an
ingested sample). -/
public def confirmedReason (what : String) (ms : Array CleanModule) : String :=
  let confirmed := ms.filterMap fun m => match m.outcome with
    | .confirmed ps => some s!"{m.module} ({", ".intercalate ps.toList})"
    | _ => none
  s!"{what}: {confirmed.size} kept module(s) differ from two fresh compiles that agree: {", ".intercalate confirmed.toList}"

/-! ## The sampled audit: the compiles, from copies of their inputs -/

/--
Whether a process holds the `flock` of `lockFile` now (a `lake build` of the workspace holds `.lake/build.lock` while it
runs, `Workspace.withBuildLock`), as Linux's `/proc/locks` lists every process's locks; `none` where it cannot tell (no
`/proc/locks`). The audit only reads it: it never takes the lock, so it never makes a build wait.
-/
public def lockHeld? (lockFile : FilePath) : BaseIO (Option Bool) := do
  let .ok text ← (IO.FS.readFile "/proc/locks").toBaseIO | return none
  let .ok md ← lockFile.metadata.toBaseIO | return some false
  let suffix := s!":{md.inode}"
  return some <| (text.splitOn "\n").any fun line =>
    let ws := (line.splitOn " ").filter (· != "")
    ws.contains "FLOCK" && ws.any fun w => w.endsWith suffix && (w.splitOn ":").length == 3

/--
Whether `lockHeld?` can see a build's lock at all, by a control that fails as it would: this process takes the `flock`
of `probe` (a file of its own on the file system of the build's lock) and looks for it in `/proc/locks`. `false` where
`/proc/locks` is missing or does not list it (no `/proc`, or a file system whose locks it does not show): the audit then
could not yield to a build, so it does not run. Even when it is `true`, Linux lists only the locks of processes in the
reader's process ID namespace, so a build in another one is not seen; the audit's report says so (`yieldsTo`).
-/
public def lockVisible (probe : FilePath) : IO Bool := do
  createParentDirs probe
  let h ← IO.FS.Handle.mk probe .append
  h.lock (exclusive := true)
  try return (← lockHeld? probe) == some true
  finally
    h.unlock
    discard <| (removeFileIfExists probe).toBaseIO

/-- What a sampled audit yields to, as its report says: the builds whose lock `lockHeld?` can see. -/
public def yieldsTo : String :=
  "a lake build of this workspace in this process ID namespace (its flock of .lake/build.lock, as /proc/locks lists \
    it); a build with LAKE_NO_BUILD_LOCK=1 takes no lock, so the audit does not yield to it"

/--
`src` at `dst`, its parents created, as the bytes read from `src` once: they are hashed and those same bytes are written,
so an edit of `src` after the read does not reach the copy, and the copy is exactly the bytes checked. When `want?`
names a SHA-256 (hex) the bytes must have it; else, or when `src` is gone, why not.
-/
def stageChecked (src dst : FilePath) (want? : Option String) : IO (Except String ByteArray) := do
  let bytes ← match ← (IO.FS.readBinFile src).toBaseIO with
    | .ok b => pure b
    | .error _ => return .error s!"{src} is gone"
  if let some w := want? then
    unless (sha256Bytes bytes).hex == w do
      return .error s!"{src} is not the file its keep was decided on"
  createParentDirs dst
  IO.FS.writeBinFile dst bytes
  return .ok bytes

/-- The parts of `ImportArtifacts.toArrays`, by position: `#[#[olean, oleanServer?, oleanPrivate?], #[irSig, ir?]]`. -/
def importPartNames : Array (Array String) := #[#["olean", "olean.server", "olean.private"], #["ir.sig", "ir"]]

/-- Test hook, which only waits: with `LAKE_TEST_HOLD_STAGE`, the audit of a module whose `<dir>/<module>.<point>.hold`
exists writes `<dir>/<module>.<point>` and waits until the hold file is gone; `point` is `gather` (before its compile is
gathered), `stage` (its imports are staged, its observed files and source are not) or `compile` (all is staged, nothing
compiled). -/
def holdAt (m : Name) (point : String) : IO Unit := do
  let some dir := (← IO.getEnv "LAKE_TEST_HOLD_STAGE").map FilePath.mk | return
  let hold := dir / s!"{m}.{point}.hold"
  unless ← hold.pathExists do return
  IO.FS.writeFile (dir / s!"{m}.{point}") ""
  while (← hold.pathExists) do IO.sleep 50

/--
Stages the object that the checks `cs` of the kept entry (all of one path: observations of its compile that its
identity does not hold) observed, under `wsDir`, the staged workspace, so that the fresh compiles observe the copy: the
path is read once and every check is made on that read (`ReadCheck.checkRead`), and what was read is what is staged. A
workspace object (`ws:`) is staged at its path in the workspace: a file's bytes, a directory (whose observed listing is
made in the copy at the end, `stageListings`), and an object observed absent is absent from the copy. A toolchain
file (`tc:`) is checked and not staged: the compile reads the admitted toolchain. Any other observation, or another
kind of object, cannot be frozen. An error, the module stale, when a check does not hold or the object cannot be
frozen.
-/
def stageObserved (roots : ReadRoots) (wsDir : FilePath) (cs : Array ReadCheck) : IO (Except String Unit) := do
  let some c := cs[0]? | return .ok ()
  if c.path.startsWith "tc:" then
    return match ← ReadCheck.checkRead roots cs with
      | .ok _ => .ok ()
      | .error (c, what) => .error s!"the toolchain file {c.path} its compile observed {what}"
  unless c.path.startsWith "ws:" do
    return .error s!"its compile observed {c.path}, outside the workspace and the toolchain: it cannot be staged"
  let dst := wsDir / (c.path.drop 3).toString
  match ← ReadCheck.checkRead roots cs (bytes := true) with
  | .error (c, what) => return .error s!"{c.path}, which its compile observed, {what}"
  | .ok .absent => return .ok ()
  | .ok (.file (some bytes)) =>
    createParentDirs dst
    IO.FS.writeBinFile dst bytes
    return .ok ()
  | .ok (.file none) => return .error s!"{c.path}, which its compile observed, cannot be read"
  | .ok (.dir _) =>
    IO.FS.createDirAll dst
    return .ok ()
  | .ok (.other k) => return .error s!"{c.path}, which its compile observed, is a {k}: it cannot be staged"

/-- The checks `checks` (in the canonical order, `ReadCheck.canonical`) grouped by path. -/
def checksByPath (checks : Array ReadCheck) : Array (Array ReadCheck) :=
  checks.foldl (init := #[]) fun acc c =>
    match acc.back? with
    | some g => if g[0]?.map (·.path) == some c.path then acc.pop.push (g.push c) else acc.push #[c]
    | none => acc.push #[c]

/-- Makes each listing that the checks `checks` observed (`names:`) in the staged workspace `wsDir`: an entry not staged
otherwise is an empty file (only its name was observed), and the copy must list exactly the names observed. -/
def stageListings (wsDir : FilePath) (checks : Array ReadCheck) : IO (Except String Unit) := do
  for c in checks do
    let ["names", names] := c.expect.splitOn ":" | continue
    unless c.path.startsWith "ws:" do continue
    let dst := wsDir / (c.path.drop 3).toString
    let want := if names.isEmpty then [] else names.splitOn "/"
    for n in want do
      unless ← (dst / n).pathExists do IO.FS.writeFile (dst / n) ""
    let es ← dst.readDir
    let now := "/".intercalate (es.map (·.fileName) |>.qsort (fun a b => compare a b == .lt)).toList
    unless now == names do
      return .error s!"the listing of {c.path} cannot be staged: the copy lists {now}"
  return .ok ()

/--
The inputs of `plan` staged under `dir` (`stageChecked`), each checked against `spec`, the COMPILE.json its keep was
decided on, or against the kept entry's file checks `checks`, and its setup naming the copies, with the directory the
compile runs in: each import's files of the workspace (each `importArts` entry that is not the toolchain's) under
`dir / "imports" / <module>`, its contribution record against `spec.contribDigests` and each part against that record's
output binding; then, under `dir / "ws"`, a copy of the workspace (`roots.workspace`) that holds each object the kept
compile observed (`stageObserved`, `stageListings`) and the source, at the path the compile names it by in its package's
directory (the compile's directory), against `spec.source`. An error, the module stale, when an input is gone or is not
the one `spec` or `checks` names, or cannot be staged.
-/
def snapshotInputs (plan : CompilePlan) (spec : CompileSpec) (roots : ReadRoots) (checks : Array ReadCheck)
    (dir : FilePath) : IO (Except String (ModuleSetup × FilePath)) := do
  let mut arts := plan.setup.importArts
  for (n, a) in plan.setup.importArts.toList do
    if a.origin? matches some .toolchain then continue
    let base := dir / "imports" / n.toString
    let place (f : FilePath) : FilePath := base / (f.fileName.getD f.toString)
    let some c := a.contrib? | return .error s!"its import {n} names no contribution record"
    let some d := spec.contribDigests.find? n
      | return .error s!"its COMPILE.json binds no contribution record of its import {n}"
    let bytes ← match ← stageChecked c (place c) (some d.hex) with
      | .ok b => pure b
      | .error why => return .error why
    let .ok contrib := Lean.ModuleUsage.Contrib.decode? bytes
      | return .error s!"the contribution record of its import {n} does not decode"
    let mut toArrays := #[]
    for (row, i) in a.toArrays.zipIdx do
      let names := importPartNames[i]?.getD #[]
      let mut placed := #[]
      for (f, j) in row.zipIdx do
        let part := names[j]?.getD f.toString
        let some want := boundOutput? contrib part
          | return .error s!"the contribution record of its import {n} binds no {part}"
        if let .error why ← stageChecked f (place f) (some want) then return .error why
        placed := placed.push (place f)
      toArrays := toArrays.push placed
    arts := arts.insert n {a with toArrays, contrib? := some (place c)}
  holdAt plan.module "stage"
  let wsDir := dir / "ws"
  let some ws := normalizePath (← IO.FS.realPath roots.workspace)
    | return .error s!"the workspace {roots.workspace} has no normal path"
  let some pkg := normalizePath (← IO.FS.realPath plan.pkgDir)
    | return .error s!"the package directory {plan.pkgDir} has no normal path"
  let pkgRel ← if pkg == ws then pure "" else if pkg.startsWith (ws ++ "/") then pure (pkg.drop (ws.length + 1)).toString
    else return .error s!"its package directory {pkg} is outside the workspace {ws}: it cannot be staged"
  let cwd := if pkgRel.isEmpty then wsDir else wsDir / pkgRel
  IO.FS.createDirAll cwd
  for cs in checksByPath checks do
    if let .error why ← stageObserved roots wsDir cs then return .error why
  if let .error why ← stageChecked plan.srcFile (cwd / plan.srcName) (some spec.source.sha256.hex) then
    return .error why
  if let .error why ← stageListings wsDir checks then return .error why
  -- the libraries and plugins the compile loads, each checked against COMPILE.json and loaded from its copy
  let underToolchain (p : FilePath) : Bool := p.toString.startsWith (spec.toolchainRoot.toString ++ "/")
  let stageLib (i : Nat) (p : FilePath) (want? : Option Sha256) : IO (Except String FilePath) := do
    let some want := want? | return .error s!"{p}, which its compile loads, is not in its COMPILE.json"
    if underToolchain p then
      return if (← sha256File p) == want then .ok p else .error s!"{p} is not the library its keep was decided on"
    let dst := dir / "libs" / toString i / (p.fileName.getD p.toString)
    return (← stageChecked p dst (some want.hex)).map fun _ => dst
  let mut dynlibs := #[]
  for (p, i) in plan.setup.dynlibs.zipIdx do
    match ← stageLib i p (spec.dynlibs[i]?.filter (·.path == p) |>.map (·.sha256)) with
    | .ok q => dynlibs := dynlibs.push q
    | .error why => return .error why
  let mut plugins := #[]
  for (pl, i) in plan.setup.plugins.zipIdx do
    match ← stageLib (plan.setup.dynlibs.size + i) pl.path
        (spec.plugins[i]?.filter (·.path == pl.path) |>.map (·.sha256)) with
    | .ok q => plugins := plugins.push {pl with path := q}
    | .error why => return .error why
  holdAt plan.module "compile"
  return .ok ({plan.setup with importArts := arts, dynlibs, plugins}, cwd)

/--
Runs `plan`'s compile as `compileLeanModule` runs it, from the copies of its inputs (`setup`, from `snapshotInputs`),
in the staged package directory `cwd`, into `out`. `LEAN_PATH` names only the toolchain's `lib/lean`, so the compile
reads no file of the workspace but the copies the setup names and those staged under `cwd`. Every 100 ms it asks
`yield?`; when it says a build of the workspace started, it kills the compile. Gives the compile's exit code, or `none`
when it yielded.
-/
def runPlan (plan : CompilePlan) (setup : ModuleSetup) (cwd out : FilePath) (yield? : BaseIO Bool) :
    IO (Option UInt32) := do
  IO.FS.createDirAll out
  let place (f : FilePath) := out / (f.fileName.getD f.toString)
  let setupFile := out / "setup.json"
  writeSetupFile setup setupFile
  let mut args := plan.leanArgs
  if let some spec := plan.spec? then
    args := args ++ #[s!"--qtrace={out / plan.qtraceName}", s!"--qcontrib={out / plan.qcontribName}",
      s!"--qtimes={out / plan.qtimesName}", s!"--qtrace-identity={(compileIdentity spec).hex}"]
  args := args.push plan.srcName.toString
  if let some f := plan.finals.olean? then args := args ++ #["-o", (place f).toString]
  if let some f := plan.finals.ilean? then args := args ++ #["-i", (place f).toString]
  if !plan.postponeCompile then
    if let some f := plan.finals.c? then args := args ++ #["-c", (place f).toString]
  if let some f := plan.finals.bc? then args := args ++ #["-b", (place f).toString]
  args := args ++ #["--setup", setupFile.toString, "--json"]
  let leanPath : System.SearchPath := ((plan.lean.parent.bind (·.parent)).map (· / "lib" / "lean")).toList
  let env : Array (String × Option String) :=
    #[("LEAN_PATH", some leanPath.toString)] ++
    (if plan.leanEnv.any (·.1 == "PATH") then #[] else #[("PATH", some (leanCompilePath plan.lean))]) ++
    plan.leanEnv.map fun (n, v) => (n, some v)
  let child ← IO.Process.spawn {
    cmd := plan.lean.toString, args, cwd := some cwd, env, inheritEnv := Platform.isWindows
    stdin := .null, stdout := .null, stderr := .null }
  repeat
    if let some code ← child.tryWait then return some code
    if ← yield? then
      try child.kill catch _ => pure ()
      discard <| child.wait
      return none
    IO.sleep 100
  return none

/-- Each part of `parts` that the compile into `out` made (the contribution record as the part `qcontrib`), with the
SHA-256 of its file; a part it did not make is left out. -/
def freshDigests (plan : CompilePlan) (out : FilePath) (parts : Array String) :
    IO (Array (String × Option Sha256)) :=
  (plan.partNames.push ("qcontrib", plan.qcontribName)).filterMapM fun (p, n) => do
    unless parts.contains p do return none
    let f := out / n
    if ← f.pathExists then return some (p, some (← sha256File f)) else return none

/-- What the sampled audit found for one kept module (`auditPick`). -/
public inductive SampleOutcome where
  /-- Its fresh compile made what its keep's entry holds. -/
  | same
  /-- Two fresh compiles agree with each other and differ from its keep's entry on `parts`: a wrong keep. -/
  | confirmed (parts : Array String)
  /-- Its two fresh compiles differ from each other on `parts`: neither confirmed nor cleared. -/
  | nondeterministic (parts : Array String)
  /-- Nothing to compare, as `why` says. -/
  | notComparable (why : String)
  /-- An input of the compile its keep was decided on changed or is gone, as `why` says: neither a difference nor a
  pass. -/
  | stale (why : String)
  /-- A build of the workspace started while the audit ran: it stopped, as `why` says. -/
  | interrupted (why : String)

public def SampleOutcome.verdict : SampleOutcome → String
  | .same => "same"
  | .confirmed _ => "confirmed"
  | .nondeterministic _ => "nondeterministic"
  | .notComparable _ => "notComparable"
  | .stale _ => "stale"
  | .interrupted _ => "interrupted"

public def SampleOutcome.detail : SampleOutcome → Json
  | .same => .null
  | .confirmed ps => Lean.toJson ps
  | .nondeterministic ps => Lean.toJson ps
  | .notComparable why => .str why
  | .stale why => .str why
  | .interrupted why => .str why

/-- One sampled module's audit: its outcome, its keep's decision record (DECISION.json, as the keep wrote it), and each
part shown: the digest the keep's entry holds, and each fresh compile's (`none`: not made). -/
public structure SampledModule where
  module : Name
  outcome : SampleOutcome
  keep? : Option Json
  digests : Array (String × Option Sha256 × Array (Option Sha256))

def digestJson : Option Sha256 → Json
  | some d => .str d.hex
  | none => .null

/-- The JSON line of a sampled module: `{"module","verdict","detail","keep","parts":{part:{"kept","fresh":[…]}}}`. -/
public def SampledModule.toJson (m : SampledModule) : Json :=
  Json.mkObj [("module", .str m.module.toString), ("verdict", .str m.outcome.verdict), ("detail", m.outcome.detail),
    ("keep", m.keep?.getD .null),
    ("parts", Json.mkObj <| m.digests.toList.map fun (p, k, fs) =>
      (p, Json.mkObj [("kept", digestJson k), ("fresh", .arr (fs.map digestJson))]))]

/--
The audit of one sampled module (`auditSampled`), bound to the build that kept it. Its keep's record
(`SamplePick.keepRecord`, from that build's decision records) names the store entry it kept and the SHA-256 of the
COMPILE.json it was decided on (`DecisionRecord.compile`). The module's COMPILE.json
is computed again (`SamplePick.plan`); it is stale unless that is the same COMPILE.json, and unless each input staged
under `dir / "inputs"` is the file that COMPILE.json names (`snapshotInputs`). The compile then runs from those copies
(`runPlan`) into `dir / "1"`, and each part (`lakeAuditedParts`) is compared both ways with the kept entry's blobs, never
with the files at the module's output paths. A `lean` that exits with an error is a result too, which differs from the
entry's. A difference is compiled twice more from clean from the same copies, into `dir / "2"` and `dir / "3"`:
confirmed when those two agree with each other (two failures agree) and differ from the entry, nondeterministic
otherwise. Not comparable when a compile cannot start or is killed by a signal, or when the local runtime is not the one
the kept entry was compiled under; interrupted when `yield?` says a build of the workspace started.
-/
def auditPick (store : Store) (p : SamplePick) (dir : FilePath) (yield? : BaseIO Bool) : IO SampledModule := do
  let ret (outcome : SampleOutcome) (keep? : Option Json)
      (digests : Array (String × Option Sha256 × Array (Option Sha256))) : IO SampledModule :=
    return {module := p.module, outcome, keep?, digests}
  let json := p.keepRecord
  let .ok record := DecisionRecord.fromJson? json
    | return ← ret (.notComparable "its keep's record does not parse") none #[]
  let keep? := some json
  let nc (why : String) := ret (.notComparable why) keep? #[]
  let stale (why : String) := ret (.stale why) keep? #[]
  unless record.verdict == some "keep" do return ← nc "its record is not a keep"
  let (some name, some identity) := (record.entry, record.identity) | return ← nc "its keep's record names no entry"
  let some decided := record.compile | return ← nc "its keep's record names no COMPILE.json"
  let entry ← match ← store.readEntry name with
    | .ok e => pure e
    | .error _ => return ← nc s!"its entry {name} cannot be read from the store"
  unless entry.module == p.module && entry.identity == identity do
    return ← nc s!"its entry {name} is not of {p.module} with identity {identity}"
  let plan ← match p.plan with
    | .ok plan => pure plan
    | .error why => return ← stale why
  let some spec := plan.spec? | return ← stale "it has no usage spec now"
  let entryRuntime? ← match ← store.readBlob entry.trace with
    | .ok b => pure ((Lean.ModuleUsage.Trace.decode? b).toOption.map (·.runtimeDigest.map hexOfBytes))
    | .error _ => pure none
  let some entryRuntime := entryRuntime? | return ← nc s!"the trace of its entry {name} cannot be read"
  unless entryRuntime == spec.runtimeDigest.map (·.hex) do
    return ← nc s!"the local runtime ({(spec.runtimeDigest.map (·.hex)).getD "unmeasured"}) is not the one its kept \
      entry was compiled under ({entryRuntime.getD "unmeasured"})"
  unless compileSpecDigest spec == some decided do
    return ← stale "its COMPILE.json is not the one its keep was decided on: an input changed after that build"
  unless compileIdentity spec == identity do
    return ← nc "its keep's record names another identity than its COMPILE.json has"
  -- the kept entry's own file checks (`Entry.reads`): what its compile observed that its identity does not hold
  let checks ← match entry.reads with
    | none => pure #[]
    | some h =>
      let bytes ← match ← store.readBlob h with
        | .ok b => pure b
        | .error e => return ← nc s!"the file checks of its entry {name} cannot be read: {e}"
      match ((String.fromUTF8? bytes).elim (.error "not UTF-8") Json.parse) >>= ReadCheck.fromJsonSet? with
      | .ok cs => pure cs
      | .error e => return ← nc s!"the file checks of its entry {name} cannot be read: {e}"
  let kept := entry.outputs.push ("qcontrib", some entry.contrib)
  let built := "a build of the workspace started, so the audit stopped"
  if ← yield? then return ← ret (.interrupted built) keep? #[]
  let (setup, cwd) ← match ← (snapshotInputs plan spec (store.readRoots spec) checks (dir / "inputs")).toBaseIO with
    | .ok (.ok s) => pure s
    | .ok (.error why) => return ← stale why
    | .error e => return ← nc s!"its inputs cannot be copied: {e}"
  -- a fresh compile's result: its parts with their digests, or the exit code of a `lean` that failed
  let compile (k : String) : IO (Except SampleOutcome (Except UInt32 (Array (String × Option Sha256)))) := do
    match ← (runPlan plan setup cwd (dir / k) yield?).toBaseIO with
    | .error e => return .error (.notComparable s!"its fresh compile could not start: {e}")
    | .ok none => return .error (.interrupted built)
    | .ok (some 0) => return .ok (.ok (← freshDigests plan (dir / k) lakeAuditedParts))
    | .ok (some c) =>
      -- a signal (exit code 128 and above) is not the compile's result; any other failure is
      if c ≥ 128 then return .error (.notComparable s!"its fresh compile was killed (exit code {c})")
      return .ok (.error c)
  let partsOf (r : Except UInt32 (Array (String × Option Sha256))) : Array (String × Option Sha256) :=
    match r with
    | .ok f => f
    | .error _ => #[]
  let shown (rs : Array (Except UInt32 (Array (String × Option Sha256)))) :=
    lakeAuditedParts.filterMap fun q =>
      let k := partOf kept q
      let fv := rs.map fun r => partOf (partsOf r) q
      if k.isNone && fv.all Option.isNone then none else some (q, k, fv)
  -- the parts on which two results differ, a part that only one has included; a failed compile differs from any
  -- result that made its parts (`exit`), and two failed compiles agree
  let between (a b : Except UInt32 (Array (String × Option Sha256))) : Array String :=
    match a, b with
    | .error _, .error _ => #[]
    | .ok x, .ok y => lakeAuditedParts.filter fun q => partOf x q != partOf y q
    | _, _ => #["exit"]
  let keptResult : Except UInt32 (Array (String × Option Sha256)) := .ok kept
  let r1 ← match ← compile "1" with
    | .ok r => pure r
    | .error o => return ← ret o keep? #[]
  if let .ok f1 := r1 then
    if (lakeAuditedParts.filter fun q => (partOf f1 q).isSome).isEmpty then
      return ← ret (.notComparable "its fresh compile made no part") keep? (shown #[r1])
  let differs := between keptResult r1
  if differs.isEmpty then return ← ret .same keep? (shown #[r1])
  let r2 ← match ← compile "2" with
    | .ok r => pure r
    | .error o => return ← ret o keep? (shown #[r1])
  let r3 ← match ← compile "3" with
    | .ok r => pure r
    | .error o => return ← ret o keep? (shown #[r1, r2])
  let d23 := between r2 r3
  if !d23.isEmpty then return ← ret (.nondeterministic d23) keep? (shown #[r1, r2, r3])
  let dk := between keptResult r2
  if dk.isEmpty then return ← ret (.nondeterministic differs) keep? (shown #[r1, r2, r3])
  ret (.confirmed dk) keep? (shown #[r1, r2, r3])

/-- Whether the audit compared a module's fresh compile with its keep's entry (a recompiled, checked module). -/
public def SampleOutcome.compared : SampleOutcome → Bool
  | .same | .confirmed _ | .nondeterministic _ => true
  | _ => false

/--
The sampled audit's compiles (`auditPick`), one module after another in the seeded order `order` (each named by
`nameOf` and picked by `pick`, which gathers its compile), each in its own directory under `dir` (made absolute: each
compile runs in a directory of its staged inputs), until `target` modules were compared: a module that is stale or not
comparable is reported, and the next one in the order takes its place. It asks `yield?` before each gather too, and an
interrupted module (a build of the workspace started) stops it.
-/
public def auditSampled (store : Store) (order : Array α) (nameOf : α → Name) (pick : α → IO SamplePick)
    (target : Nat) (dir : FilePath) (yield? : BaseIO Bool) : IO (Array SampledModule) := do
  IO.FS.createDirAll dir
  let dir ← IO.FS.realPath dir
  let mut out := #[]
  let mut compared := 0
  for a in order do
    if compared ≥ target then break
    holdAt (nameOf a) "gather"
    if ← yield? then
      let why := "a build of the workspace started before its compile was gathered, so the audit stopped"
      out := out.push {module := nameOf a, keep? := none, digests := #[], outcome := .interrupted why}
      break
    let p ← pick a
    let m ← auditPick store p (dir / p.module.toString) yield?
    out := out.push m
    if m.outcome.compared then compared := compared + 1
    if m.outcome matches .interrupted _ then break
  return out

/-- A sampled audit's counts: kept modules, the full count it must compare (`target`: N, or every kept module when
fewer), the modules it audited (`sampled`, replacements included), and each outcome's. -/
public structure SampleCounts where
  kept : Nat
  target : Nat := 0
  sampled : Nat
  same : Nat
  confirmed : Nat
  nondeterministic : Nat
  notComparable : Nat
  stale : Nat := 0
  interrupted : Nat

/-- The modules recompiled (checked): those whose inputs were their keep's and whose fresh compile was compared. -/
public def SampleCounts.recompiled (c : SampleCounts) : Nat := c.same + c.confirmed + c.nondeterministic

/-- The recompiled modules whose fresh compile differed from their keep's entry. -/
public def SampleCounts.differ (c : SampleCounts) : Nat := c.confirmed + c.nondeterministic

public def SampleCounts.of (kept target : Nat) (ms : Array SampledModule) : SampleCounts :=
  let n (f : SampleOutcome → Bool) := (ms.filter (f ·.outcome)).size
  {kept, target, sampled := ms.size, same := n (· matches .same), confirmed := n (· matches .confirmed _),
   nondeterministic := n (· matches .nondeterministic _), notComparable := n (· matches .notComparable _),
   stale := n (· matches .stale _), interrupted := n (· matches .interrupted _)}

/-- Whether the audit compared fewer modules than its full count (`target`), stale and not comparable ones replaced
while the kept modules lasted. -/
public def SampleCounts.short (c : SampleCounts) : Bool := c.recompiled < c.target

/-- The audit's verdict: `confirmed`, `interrupted`, `UNKNOWN` when it compared fewer than its full count (`short`) or
nothing at all (no kept module), `nondeterministic`, else `pass`: never a pass on fewer than the full count. -/
public def SampleCounts.verdict (c : SampleCounts) : String :=
  if c.confirmed > 0 then "confirmed"
  else if c.interrupted > 0 then "interrupted"
  else if c.short then "UNKNOWN"
  else if c.nondeterministic > 0 then "nondeterministic"
  else if c.same > 0 then "pass"
  else "UNKNOWN"

/-- The exit code of a verdict whose disable, if any, was written: `pass` 0, `confirmed` 1, `UNKNOWN` 2, `interrupted`
3, `nondeterministic` 6. -/
public def SampleCounts.exitCode (c : SampleCounts) : UInt32 :=
  match c.verdict with
  | "pass" => 0
  | "confirmed" => 1
  | "interrupted" => 3
  | "nondeterministic" => 6
  | _ => 2

/-- The summary line: `usage audit: N kept modules recompiled, D differ, S stale`; for a sample short of its full
count, `usage audit: UNKNOWN: compared N of T kept modules (S stale, X not comparable, D differ)`. -/
public def SampleCounts.line (c : SampleCounts) : String :=
  if c.short && c.confirmed == 0 && c.interrupted == 0 then
    s!"usage audit: UNKNOWN: compared {c.recompiled} of {c.target} kept modules ({c.stale} stale, \
      {c.notComparable} not comparable, {c.differ} differ)"
  else s!"usage audit: {c.recompiled} kept modules recompiled, {c.differ} differ, {c.stale} stale"

public def SampleCounts.toJson (c : SampleCounts) (seed : Nat) : Json :=
  Json.mkObj [("audit", .str "sample"), ("verdict", .str c.verdict), ("seed", Lean.toJson seed),
    ("kept", Lean.toJson c.kept), ("target", Lean.toJson c.target), ("sampled", Lean.toJson c.sampled),
    ("same", Lean.toJson c.same), ("recompiled", Lean.toJson c.recompiled), ("differ", Lean.toJson c.differ),
    ("stale", Lean.toJson c.stale), ("confirmed", Lean.toJson c.confirmed),
    ("nondeterministic", Lean.toJson c.nondeterministic), ("notComparable", Lean.toJson c.notComparable),
    ("interrupted", Lean.toJson c.interrupted)]

end Lake.Usage
