/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lake.Build.Module
public import Lake.Build.Usage.Manifest
import Lake.Build.Common
import Lake.Util.Sha256
import Init.Data.Random
import Lake.Util.IO
import Init.Data.String.Legacy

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

/--
The parts among `pairs` (each part with its fresh and its kept file) whose bytes differ, of those the fresh compile made:
a part only the module's build wrote (the code-generation outputs of a module that postpones code generation, which its
code-generation job writes, not its compile) is not the compile's, so it is not compared.
-/
def differingParts (pairs : Array (String × FilePath × FilePath)) : IO (Array String) :=
  pairs.filterMapM fun (part, fresh, kept) => do
    unless ← fresh.pathExists do return none
    let b ← if (← kept.pathExists) then some <$> sha256File kept else pure none
    return if b == some (← sha256File fresh) then none else some part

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
    (← mod.recompileInto (dir / mod.name.toString)).mapM fun r => do
      let pairs := r.parts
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

end Lake.Usage
