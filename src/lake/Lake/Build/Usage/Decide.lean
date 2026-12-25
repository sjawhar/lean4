/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lean.Util.ModuleUsage.Trace
public import Lake.Build.Usage.Answer
public import Lake.Build.ModuleReads
import Lean.Util.ToolchainDigest
import Lake.Build.Usage.Delta

/-!
# The decision (C5)

One function decides whether a module keeps an earlier compile's outputs: `decide`, which `lake build`, `lake explain`,
`lake decide`, `lake usage replay` and `lake usage audit` call. It keeps an entry exactly when every question the
entry's compile asked of its inputs gets the same answer now, computed from the current closure's records. Every rule
that cannot vouch for a keep compiles, with its reason; no rule infers anything from a row missing in a trace.

`decidePure` is its last step on answers already computed. `DecideFiles` says where the decision reads the files it
checks beside the records: `lake build` reads them on disk; the replay reads a captured corpus, which holds no import
parts and no workspace. The replay also passes `plant`, which `lake build` never does (D16).
-/

open Lean Lean.ModuleUsage System

namespace Lake.Usage

/--
Why a module compiles: the rule; for `question`, the question with its recorded and its current answer; for `io`, the
path observed; the module that gives the new answer, or the closure module a closure rule names; and a sentence for
people.
-/
public structure Reason where
  rule : Rule
  question? : Option Question := none
  old? : Option Answer := none
  new? : Option Answer := none
  path? : Option String := none
  provider? : Option Name := none
  detail : String := ""
  deriving Inhabited

/-- The reason as `lake build -v` prints it after `Compiling <M>: `. A changed answer prints as
`<question>: <old> → <new>`, the provider's name with its kind when it gives one (`resolve Demo.helper: absent → N
(def)`); any other rule as `<rule>: <sentence>`. -/
public def Reason.render (r : Reason) : String :=
  match r.rule, r.question?, r.old?, r.new? with
  | .question, some q, some o, some n => s!"{q.render}: {o.text} → {n.text}"
  | .io, _, _, _ => s!"io {r.path?.getD "?"}: {r.detail}"
  | rule, _, _, _ => if r.detail.isEmpty then rule.label else s!"{rule.label}: {r.detail}"

/-- What a decision gives: keep the named entry, or compile for a reason. -/
public inductive Verdict where
  | keep (entry : EntryName)
  | compile (reason : Reason)
  deriving Inhabited

/-- What re-observing an entry's file checks found. -/
public inductive IoResult where
  | holds
  | changed (path : String) (what : String)
  deriving Inhabited

/-- The file checks' result for each candidate entry. -/
public abbrev IoCheck := EntryName → IoResult

/--
Where a decision reads the files it checks beside the records: the SHA-256 of each part `importArts` names (C5 step 3),
the path of each toolchain part with every symbolic link resolved, whether a path's last component is itself a symbolic
link (an `lstat`, for `checkClosure`'s resolution of a file through its resolved directory), and each file check of a
candidate entry, observed again (step 6): `none` if it holds, else what differs.
-/
public structure DecideFiles where
  partSha256 : Memo → FilePath → IO Sha256
  realPath : FilePath → IO FilePath
  check : ReadRoots → ReadCheck → IO (Option String)
  isLink : FilePath → IO Bool := fun p => return (← p.symlinkMetadata).type == .symlink

/-- The files on disk, each part hashed once per build (`Memo.sha256File`). -/
public def DecideFiles.disk : DecideFiles where
  partSha256 m path := m.sha256File path
  realPath path := IO.FS.realPath path
  check roots c := c.check roots

/-- The toolchain-only primitives a record can name (`toolchainOnly.<name>` in its sealed readers) that read what their
ordinary twins read: `IO.monoNanosNow` and `IO.getNumHeartbeats` are these same reads with a boundary report that only
strict mode observes (`src/runtime/io.cpp`, `lean_io_observe_boundary`). Outside strict mode neither twin records
anything, so a module that names one of these reads nothing that a module naming the ordinary twin, which is kept, does
not (effects that depend on the clock, as `withTraceNode`'s timing threshold, are inside that same model). The other
toolchain-only primitives hide or move reads, and always refuse. -/
def clockReaders : Array Name :=
  #[`toolchainOnly ++ `IO.monoNanosNowUnobserved, `toolchainOnly ++ `IO.getNumHeartbeatsUnobserved]

/-- Whether a read past the seal is excused for the consuming compile: it is not strict (`consumerStrict` false, of the
compile being decided, never of the module that read: a strict importer that runs a non-strict module's code gets no
boundary report from it) and the readers are a non-empty list of `clockReaders` alone. An empty list never is. One
predicate for the closure's records (`checkClosure`), a candidate's `sealed` flag (`candidateFailure`) and whether its
file checks are observed (`decide`). -/
public def clockOnly (consumerStrict : Bool) (readers : Array Name) : Bool :=
  !consumerStrict && !readers.isEmpty && readers.all clockReaders.contains

/-- A trace's flags, without its `sealed` flag when `clockOnly` excuses its sealed readers. -/
def refusingFlags (consumerStrict : Bool) (t : Trace) : Array (ModuleUsage.TraceFlag × String) :=
  if clockOnly consumerStrict t.sealedReaders then t.flags.filter (·.1 != .sealed) else t.flags

/-- Whether the compile `spec` describes may be strict (`usage.strict`), closed: its flags name the option, its setup's
options set it to anything but `false`, or its source's text names it (a `set_option usage.strict … in` that only a
parse would see) or cannot be read. -/
public def mayBeStrict (spec : CompileSpec) : IO Bool := do
  let names (s : String) := (s.splitOn "usage.strict").length > 1
  if spec.leanFlags.any names then return true
  for n in [`usage.strict, `weak.usage.strict] do
    match spec.setup.options.values.find? n with
    | none | some (.ofBool false) => pure ()
    | some _ => return true
  match ← (IO.FS.readFile spec.sourcePath).toBaseIO with
  | .ok src => return names src
  | .error _ => return true

/-- The first reason a candidate cannot be kept: a trace flag (`refusingFlags`), then a question whose name's declarers
are ambiguous (`ambiguous-declarer`, whatever the digests say), then a changed answer, then a changed file. -/
def candidateFailure (t : Trace) (answer : Question → Answer) (io : IoResult) (consumerStrict : Bool) :
    Option Reason :=
  if let some (flag, detail) := (refusingFlags consumerStrict t)[0]? then
    some {rule := .uncacheable flag, detail}
  else if let some (q, why) := firstAmbiguous t answer then
    some {rule := .ambiguousDeclarer, question? := some q, detail := why}
  else if let some (q, old, new) := firstChanged t answer then
    some {rule := .question, question? := some q, old? := some old, new? := some new, provider? := new.provider?}
  else match io with
    | .holds => none
    | .changed path what => some {rule := .io, path? := some path, detail := what}

/-- C5 step 6: the newest candidate (first in `cands`) with no refusing flag and no ambiguous declarer whose questions
all hold and whose file checks hold gives `keep`; else the newest candidate's first failure, or `no-entry`.
`consumerStrict` is whether the compile may be strict (`mayBeStrict`; closed when unknown). -/
public def decidePure (cands : Array (EntryName × Entry × Trace)) (answer : Question → Answer) (io : IoCheck)
    (consumerStrict : Bool := true) : Verdict := Id.run do
  let mut first? : Option Reason := none
  for (name, _, t) in cands do
    match candidateFailure t answer (io name) consumerStrict with
    | none => return .keep name
    | some r => if first?.isNone then first? := some r
  return .compile (first?.getD {rule := .noEntry, detail := "no entry has this identity"})

/-- `bytes` as lowercase hex. -/
public def hexOfBytes (bytes : ByteArray) : String := Id.run do
  let mut s := ""
  for b in bytes do
    let d (n : UInt8) := Char.ofUInt8 (if n < 10 then '0'.toUInt8 + n else 'a'.toUInt8 - 10 + n)
    s := s.push (d (b >>> 4)) |>.push (d (b &&& 0xf))
  return s

/-- The parts of a module an importer loads, as `importArts` names them and a record's output binding lists them. -/
def importParts (arts : ImportArtifacts) : Array (String × FilePath) :=
  #[("olean", arts.olean?), ("olean.server", arts.oleanServer?), ("olean.private", arts.oleanPrivate?),
    ("ir.sig", arts.irSig?), ("ir", arts.ir?)].filterMap fun (p, f?) => f?.map (p, ·)

/-- The SHA-256 a record's output binding holds for `part`, as hex. -/
def boundOutput? (c : Contrib) (part : String) : Option String :=
  c.outputs.findSome? fun (p, d) => if p == part then some (hexOfBytes d) else none

/-- A toolchain file's path under the toolchain root, `/`-separated, as the manifest names it. -/
public def toolchainRel (m : Name) (ext : String) : String :=
  "/".intercalate ("lib" :: "lean" :: m.components.map (·.toString (escape := false))) ++ "." ++ ext

/-- The toolchain manifest's exact projection, read once per build. -/
public def Memo.toolchainExact (m : Memo) (root : FilePath) : IO (Except String (String → Option String)) := do
  if let some (r, exact?) := (← m.toolchain.get) then
    if r == root.toString then return .ok exact?
  match ← Toolchain.readManifest root with
  | .ok man =>
    m.toolchain.set (some (root.toString, man.exact?))
    return .ok man.exact?
  | .error e => return .error e

/-- Whether `rel`, a `/`-separated path under the toolchain root, is a core module's contribution record: the `.qcontrib`
of `Init`, `Std` or `Lean` or of a module under them, the modules whose outputs `compilerDigest` holds. -/
public def isCoreContribPath (rel : String) : Bool :=
  rel.endsWith ".qcontrib" && ["Init", "Std", "Lean"].any fun r =>
    rel == s!"lib/lean/{r}.qcontrib" || rel.startsWith s!"lib/lean/{r}/"

/-- The core contribution digest of a compile identity (C3): the SHA-256 of the lines `<path>\t<exact SHA-256>\n` of
every core module's `.qcontrib` (`isCoreContribPath`) the toolchain's manifest lists (`paths`, in the manifest's order,
by bytes; `exact?` its exact SHA-256 of a path). The records are written after `compilerDigest` is computed, so it does
not hold them; an admitted toolchain's files have the manifest's bytes, so an edited core record, its manifest line
edited with it, gives another identity. -/
public def coreContribDigest (paths : Array String) (exact? : String → Option String) : Sha256 :=
  let lines := paths.filter isCoreContribPath |>.toList.map fun p => s!"{p}\t{(exact? p).getD "-"}\n"
  sha256Bytes (String.join lines).toUTF8

/-- A failure of the decision before its last step, with the reason it compiles for. -/
public abbrev DecideM := ExceptT Reason IO

def refuse (r : Reason) : DecideM α := throw r

/--
Reads a record (a `.qcontrib`) once per build: a record whose stamp (`fileStamp`: device, inode, size, modification
and status-change times) is the one it was read under is the record read then, so it is neither read nor hashed
again, and each content is decoded once. Every write, truncation or replacement of the file sets its status-change
time, which a writer cannot set back short of changing the system clock, so a changed record is read again. Only a
stamp that stood for the bytes read is kept (`readFileStamped`: the same before and after the read, its status-change
time settled before the read began): a file changed again within one tick of the file system's clock could keep its
stamp.
-/
def Memo.loadContribOnce (m : Memo) (path : FilePath) : DecideM LoadedContrib := do
  let key := path.toString
  if let some stamp ← fileStamp path then
    if let some d := (← m.files.get).find? key then
      if d.stamp == stamp then
        if let some contrib := (← m.contribs.get).find? d.sha256.hex then
          return {contrib, sha256 := d.sha256, path}
  let (bytes, settled?) ← match ← (readFileStamped path).toBaseIO with
    | .ok r => pure r
    | .error e => refuse {rule := .binding, detail := s!"{path}: {e}"}
  let sha256 := sha256Bytes bytes
  let remember : IO Unit := do
    if let some stamp := settled? then
      m.files.modify (·.insert key {stamp, sha256})
  if let some contrib := (← m.contribs.get).find? sha256.hex then
    remember
    return {contrib, sha256, path}
  match Contrib.version? bytes with
  | some v => unless v == Contrib.version do refuse {rule := .version, detail := s!"{path}: version {v}"}
  | none => refuse {rule := .binding, detail := s!"{path} is not a contribution record"}
  match Contrib.decode? bytes with
  | .ok contrib =>
    m.contribs.modify (·.insert sha256.hex contrib)
    remember
    return {contrib, sha256, path}
  | .error e => refuse {rule := .binding, detail := s!"{path}: {e}"}

/-- `Memo.loadContribOnce`, single-flight: a record the memo holds under its current stamp is returned without the
lock; else the load runs under `Memo.contribLock`, so that a record one job is reading is read once, and the jobs
waiting for it then find it under its stamp (the load's own first check). -/
def Memo.loadContrib (m : Memo) (path : FilePath) : DecideM LoadedContrib := do
  if let some stamp ← fileStamp path then
    if let some d := (← m.files.get).find? path.toString then
      if d.stamp == stamp then
        if let some contrib := (← m.contribs.get).find? d.sha256.hex then
          return {contrib, sha256 := d.sha256, path}
  m.contribLock.atomically (m := DecideM) (m.loadContribOnce path)

/-- The file of a toolchain entry's path `p` under `spec`'s toolchain, whose `lib/lean` it is relative to; `none` for
an absolute path, which names no file of the toolchain. -/
def toolchainFile? (spec : CompileSpec) (p : FilePath) : Option FilePath :=
  if p.isAbsolute then none else some (spec.toolchainRoot / "lib" / "lean" / p)

/--
C5 steps 3 and 4 over a closure: each module's record binds the parts the compile loads and is the record its
producer wrote, and no module read past the seal or recorded incompletely. An `import all` of a module with sealed
internals refuses nothing by itself: what an importer reaches through it is judged by what its own record names. Every
unrecorded raw read is a member of the sealed set, and `sealedReadsOf` names each one the importer's nodes refer to
after compilation (copies inlined into its code included), each one its compile used or ran, each raw-state projection
and each `@[extern]` that names a sealed symbol. Any other private name is code whose reads are recorded as public
code's are, so a record with none of them reads nothing past the seal.
Each record is checked against its digest in COMPILE.json's `contrib_digests` (`CompileSpec.contribDigests`): a
workspace module's as its producer recorded it, a toolchain module's as the toolchain's manifest lists it. Its parts
are checked as its `importArts` entry's origin says (`ClosureModule.origin`), never by whether it has an entry: a
`workspace` module's against its record, by their SHA-256; a `toolchain` module's by where they are. Its entry must
name each part and its record at that module's own path in the toolchain (`libRelPath`), each resolving, with its
symbolic links, inside the admitted root; the admitted manifest (`adm`, the one the build's one admission read,
`Lean.Toolchain.admitPinned`, so admission and decision bind one manifest) must list the record with its SHA-256 and
each part, and the record's output binding must equal the manifest's lines. No part is hashed here: the bytes at those
paths are the manifest's by that admission, which compared every manifest-listed file's stamp with
`compiler-digest.verified` before the decision (every caller of `decide` holds an `Admission`), and by C2's write
discipline, which covers the toolchain installation and its files' resolved targets; PC14 r9's build-start snapshot and
durable commit record are the defense in depth
against a swap (doc/dev/usage-trace.md, "Admission for decisions"). A link inside the toolchain to another module's
files is refused (its record names that module, or its binding is not the manifest's line), and a copy of the
toolchain at another path, whose paths are relative to its root, is not.

A file's resolved path is its directory's resolved path, resolved once per call for all the files in it, joined with
its name, when an `lstat` shows that the name is not itself a symbolic link: `realpath` gives that same path, but walks
every component of every file's path again. A name that is a link, or whose `lstat` fails, is resolved whole.
-/
public def checkClosure (spec : CompileSpec) (store : Store) (adm : Admission) (c : Closure)
    (files : DecideFiles := .disk) (consumerStrict : Bool := true) : DecideM Unit := do
  -- the admitted root, with its symbolic links resolved, once for the closure's toolchain modules
  let root? ← if c.modules.any (·.origin == .toolchain) then do
      match ← (files.realPath adm.root).toBaseIO with
      | .ok r => pure (some r)
      | .error e => refuse {rule := .binding, detail := s!"{adm.root}: {e}"}
    else pure none
  -- each directory's resolved path, for this call only
  let dirs ← IO.mkRef ({} : Std.HashMap FilePath FilePath)
  let resolve (path : FilePath) : IO FilePath := do
    let (some dir, some name) := (path.parent, path.fileName) | files.realPath path
    if name == "." || name == ".." || dir.toString.isEmpty then return ← files.realPath path
    match ← (files.isLink path).toBaseIO with
    | .ok false =>
      if let some real := (← dirs.get)[dir]? then return real / name
      let real ← files.realPath dir
      dirs.modify (·.insert dir real)
      return real / name
    | _ => files.realPath path
  for cm in c.modules do
    let contrib := cm.loaded.contrib
    let fail (detail : String) : DecideM Unit := refuse {rule := .binding, provider? := cm.name, detail}
    unless contrib.module == cm.name do
      fail s!"{cm.loaded.path} is the record of {contrib.module}, not of {cm.name}"
    let some recorded := spec.contribDigests.find? cm.name
      | fail s!"no producer recorded {cm.name}'s record"
    unless recorded == cm.loaded.sha256 do
      fail s!"{cm.loaded.path} is not what its producer wrote"
    match cm.origin with
    | .workspace =>
      for (part, path) in importParts cm.arts do
        let sha256 ← files.partSha256 store.memo path
        unless boundOutput? contrib part == some sha256.hex do
          fail s!"{path} is not the {part} its record binds"
    | .toolchain =>
      let some root := root? | fail s!"no toolchain for {cm.name}"
      let exact? := adm.exact?
      let inside (what : String) (path : FilePath) : DecideM Unit := do
        match ← (resolve path).toBaseIO with
        | .ok real =>
          unless real.toString.startsWith (root.toString ++ System.FilePath.pathSeparator.toString) do
            fail s!"{cm.name}'s {what} {path} is {real}, outside the admitted toolchain {root}"
        | .error e => fail s!"{cm.name}'s {what} {path}: {e}"
      let own (what : String) (p : FilePath) (ext : String) : DecideM Unit := do
        unless p == libRelPath cm.name ext do
          fail s!"{cm.name}'s {what} {p} is not its own file in the toolchain, {libRelPath cm.name ext}"
      if let some p := cm.arts.contrib? then own "record" p "qcontrib"
      inside "record" cm.loaded.path
      unless exact? (toolchainRel cm.name "qcontrib") == some cm.loaded.sha256.hex do
        fail s!"{cm.loaded.path} is not the admitted manifest's record of {cm.name}"
      for (part, d) in contrib.outputs do
        unless exact? (toolchainRel cm.name part) == some (hexOfBytes d) do
          fail s!"{cm.name}'s {part} is not the manifest's"
      for (part, p) in importParts cm.arts do
        own part p part
        let some path := toolchainFile? spec p
          | fail s!"{cm.name}'s {part} {p} is not relative to the toolchain's lib/lean"
        inside part path
        unless (exact? (toolchainRel cm.name part)).isSome do
          fail s!"the toolchain's manifest lists no {part} of {cm.name}"
  for cm in c.modules do
    if cm.loaded.contrib.sealedRead && !clockOnly consumerStrict cm.loaded.contrib.sealedReaders then
      let names := ", ".intercalate (cm.loaded.contrib.sealedReaders.map toString).toList
      refuse {rule := .sealedClosure, provider? := cm.name,
              detail := s!"{cm.name}'s compile read past the seal: {if names.isEmpty then "(no name recorded)" else names}"}
    unless cm.loaded.contrib.complete do
      refuse {rule := .incompleteClosure, provider? := cm.name, detail := s!"{cm.name}'s record is incomplete"}

/-- Where `decide` reads each closure module's record: the `.qcontrib` its `importArts` entry names (`contrib?`), a
`toolchain` entry's under the toolchain's `lib/lean`. A module with no entry, or a workspace module whose entry names no
record, has none to bind (`binding`). A toolchain module whose entry names none (a toolchain built without records)
gives `incomplete-closure` (C1 R2): no question about it can be answered, so none holds and nothing is kept over it,
where taking it as contributing nothing would let a question it answers hold. -/
public def contribSource (spec : CompileSpec) (store : Store) (failure : IO.Ref (Option Reason)) : ContribSource :=
  fun m => do
    let refuseWith (r : Reason) : IO LoadedContrib := do
      failure.set (some r)
      throw <| IO.userError r.render
    let some arts := spec.setup.importArts.find? m
      | refuseWith {rule := .binding, provider? := m, detail := s!"importArts names no record of {m}"}
    let path? := arts.contrib?.bind fun c => if arts.origin? == some .toolchain then toolchainFile? spec c else some c
    let some path := path? | refuseWith <| if arts.origin? == some .toolchain && arts.contrib?.isNone then
        {rule := .incompleteClosure, provider? := m,
         detail := s!"the toolchain has no contribution record of {m}, so no question about it can hold"}
      else {rule := .binding, provider? := m, detail := s!"importArts names no record of {m}"}
    match ← (store.memo.loadContrib path).run with
    | .ok loaded => return loaded
    | .error r => refuseWith {r with provider? := r.provider?.getD m}

/-- The roots of the file checks of `spec`'s entries in `store` (`ReadCheck.rooted` when an entry is written,
`ReadCheck.check` when one is decided): the store's workspace and the compile's toolchain. -/
public def Store.readRoots (store : Store) (spec : CompileSpec) : ReadRoots :=
  {workspace := store.workspace, toolchain := spec.toolchainRoot}

/--
Why outputs cannot be reused whose stored trace (`what`) has `searchFree` and `searchLoads`: its compile did not write
`searchFree` (`Lean.ModuleUsage.Trace.searchFree`), so it ran without `importArtsComplete` or loaded an import through
the search path, which a library directory of a build can shadow. Every reuse route asks it of the trace stored with
the outputs it would reuse, never of the current setup or COMPILE.json, which say how a compile would load now, not how
that one did.
-/
public def searchFreeRefusal? (what : String) (searchFree : Bool) (searchLoads : Array Name) : Option Reason :=
  if searchFree then none else
    let how := match searchLoads[0]? with
      | some m => s!"loaded {searchLoads.size} modules through the search path, first {m}"
      | none => "ran without importArtsComplete"
    some {rule := .binding, detail := s!"{what} has no searchFree: its compile {how}"}

/-- One stored candidate, read and bound to this compile (C5 step 5), with its file checks. -/
structure Candidate where
  name : EntryName
  entry : Entry
  trace : Trace
  checks : Array ReadCheck

/-- Reads and binds candidate `name` (C5 step 5). -/
def readCandidate (spec : CompileSpec) (store : Store) (identity : Sha256) (name : EntryName) :
    DecideM Candidate := do
  let entry ← match ← store.readEntry name with
    | .ok e => pure e
    | .error (.version v) => refuse {rule := .version, detail := s!"entry {name}: version {v}"}
    | .error (.unreadable e) => refuse {rule := .storeUnreadable, detail := e}
  unless entry.identity == identity && entry.module == spec.module do
    refuse {rule := .binding, detail := s!"entry {name} is not of this compile's identity"}
  let bytes ← match ← store.readBlob entry.trace with
    | .ok b => pure b
    | .error e => refuse {rule := .storeUnreadable, detail := s!"trace of entry {name}: {e}"}
  match Trace.version? bytes with
  | some v => unless v == Trace.version do refuse {rule := .version, detail := s!"trace of entry {name}: version {v}"}
  | none => refuse {rule := .storeUnreadable, detail := s!"trace of entry {name} is not a trace"}
  let trace ← match Trace.decode? bytes with
    | .ok t => pure t
    | .error e => refuse {rule := .storeUnreadable, detail := s!"trace of entry {name}: {e}"}
  unless hexOfBytes trace.identity == identity.hex && trace.module == spec.module do
    refuse {rule := .binding, detail := s!"the trace of entry {name} names another compile"}
  unless (trace.runtimeDigest.map hexOfBytes) == (spec.runtimeDigest.map (·.hex)) do
    refuse {rule := .binding, detail := s!"the trace of entry {name} ran under another runtime"}
  if let some r := searchFreeRefusal? s!"the trace of entry {name}" trace.searchFree trace.searchLoads then refuse r
  let checks ← match entry.reads with
    | none => pure #[]
    | some h =>
      let text ← match ← store.readBlob h with
        | .ok b => pure (String.fromUTF8? b)
        | .error e => refuse {rule := .storeUnreadable, detail := s!"file checks of entry {name}: {e}"}
      match (text.elim (.error "not UTF-8") Json.parse) >>= ReadCheck.fromJsonSet? with
      | .ok cs => pure cs
      | .error e => refuse {rule := .storeUnreadable, detail := s!"file checks of entry {name}: {e}"}
  return {name, entry, trace, checks}

/-- Observes a candidate's file checks again (`files`): the first that does not hold, with what differs. -/
def observe (files : DecideFiles) (roots : ReadRoots) (c : Candidate) : IO IoResult := do
  for chk in c.checks do
    match ← (files.check roots chk).toBaseIO with
    | .ok none => pure ()
    | .ok (some what) => return .changed chk.path what
    | .error e => return .changed chk.path s!"cannot be checked: {e}"
  return .holds

/-- The record of a decision: DECISION.json's producer for every verdict `decide` gives. -/
public def recordOf (spec : CompileSpec) (identity? : Option Sha256) (v : Verdict) (candidates questions answerNs
    generation : Nat) : DecisionRecord :=
  let base : DecisionRecord := {
    module := spec.module, identity := identity?, verdict := some "keep", candidates, questions, answerNs, generation }
  match v with
  | .keep name => {base with entry := some name}
  | .compile r => {base with
      verdict := some "compile", rule := some r.rule
      question := (r.question?.map (·.render)) <|> (r.path?.map (s!"io {·}"))
      old := r.old?.map (·.text), new := r.new?.map (·.text), provider := r.provider?}

/--
The decision for one candidate compile (C5), in this order, each failure a `compile` with its rule:
0. the compile's toolchain is admitted (`admission`, which only `Admission.ofStart` makes from the one admission of the
   build or of `lake decide`, `Lean.Toolchain.admitPinned`): else `toolchain-unverified`, naming the first file that
   differs, or the compile's toolchain when it is not the admitted root.
1. `ctl/cutoff` disabled: `cutoff-disabled`.
2. `precompile`: `ineligible`.
   Then step 5's lookup of the identity's entries, before the closure is read: with none, `compile` with
   `uncacheable:runtime` when no mapping of the runtime was matched, else `no-entry`. Nothing could be kept, so no
   closure check runs; the self-check after the compile runs steps 3 and 4 over the closure the compile was handed
   (`SelfCheck.run`), and a fault there is a `selfCheck` record with its closure rule. With entries:
3. every closure module's record binds the parts the compile loads, and is the one its producer recorded, against the
   admission's manifest (`checkClosure`): `binding`.
4. no closure module read past the seal or recorded incompletely (`sealed-closure`, `incomplete-closure`); an
   `import all` alone refuses nothing (`checkClosure`).
5. the identity's entries (`entries?`, else the store's index): each must read, its trace decode, name this identity,
   carry this runtime and have `searchFree` (`searchFreeRefusal?`), and its file checks read: else `binding`,
   `store-unreadable` or `version`.
6. `decidePure`, whose file checks are observed again under `Store.readRoots`: `uncacheable`, `ambiguous-declarer`,
   `question` or `io`.

`files` gives the parts' digests and the file checks' observations (`DecideFiles.disk` for a build). `plant`
rewrites each candidate's trace after step 5 bound it: an offline fault of `lake usage replay --plant`, never passed by
`lake build`.
-/
public def decide (admission : Except (FilePath × String) Admission) (spec : CompileSpec) (store : Store)
    (entries? : Option (Array EntryName) := none) (files : DecideFiles := .disk) (plant : Trace → Trace := id)
    (deltaCheck? : Option Bool := none) : IO (Verdict × DecisionRecord) := do
  let identity := compileIdentity spec
  let control ← store.control
  let generation := match control with | .ok c => c.generation | .error _ => 0
  -- a decision that stops before its candidates considered none and answered nothing
  let finish (v : Verdict) : IO (Verdict × DecisionRecord) :=
    return (v, recordOf spec (some identity) v 0 0 0 generation)
  let adm ← match admission with
    | .ok adm => pure adm
    | .error (file, why) =>
      return ← finish (.compile {rule := .toolchainUnverified, path? := some file.toString, detail := s!"{file}: {why}"})
  unless adm.root == spec.toolchainRoot do
    let detail := s!"the compile's toolchain {spec.toolchainRoot} is not the admitted toolchain {adm.root}"
    return ← finish (.compile {rule := .toolchainUnverified, path? := some spec.toolchainRoot.toString, detail})
  match control with
  | .error e => return ← finish (.compile {rule := .storeUnreadable, detail := e})
  | .ok c =>
    unless c.enabled do
      return ← finish (.compile {rule := .cutoffDisabled, detail := c.reason.getD "the cutoff is off"})
  if spec.precompile then
    return ← finish (.compile {rule := .ineligible, detail := "the module is precompiled"})
  let names ← match entries? with
    | some names => pure names
    | none =>
      match ← store.lookup identity with
      | .ok names => pure names
      | .error e => return ← finish (.compile {rule := .storeUnreadable, detail := e})
  if names.isEmpty then
    if spec.runtimeDigest.isNone then
      return ← finish (.compile {rule := .uncacheable .runtime, detail := "a mapping of the runtime was not matched"})
    return ← finish (.compile {rule := .noEntry, detail := "no entry has this identity"})
  let failure ← IO.mkRef none
  let closure ← match ← (Closure.ofSetup spec.setup (contribSource spec store failure) spec.imports
      spec.isModule).toBaseIO with
    | .ok c => pure c
    | .error e =>
      return ← finish (.compile ((← failure.get).getD {rule := .binding, detail := toString e}))
  -- whether this compile may be strict, which decides whether a read of the two clock primitives is excused
  let consumerStrict ← mayBeStrict spec
  if let .error r ← (checkClosure spec store adm closure files consumerStrict).run then
    return ← finish (.compile r)
  if spec.runtimeDigest.isNone then
    return ← finish (.compile {rule := .uncacheable .runtime, detail := "a mapping of the runtime was not matched"})
  -- each candidate, newest first, read and bound, or the reason it cannot be
  let mut cands : Array (Option Candidate × Option Reason) := #[]
  for name in names do
    match ← (readCandidate spec store identity name).run with
    | .ok cand => cands := cands.push (some {cand with trace := plant cand.trace}, none)
    | .error r => cands := cands.push (none, some r)
  -- the answers of the readable candidates' questions; with none, no question needs an answer (and the closure
  -- needs no index); the outside projection is the admission's manifest's
  let t0 ← IO.monoNanosNow
  let mut answers : Std.HashMap Question Answer := {}
  if cands.any (·.1.isSome) then
    let answerer ← Answerer.ofClosure closure spec.toolchainGithash store.memo adm.exact?
    for (cand?, _) in cands do
      let some cand := cand? | continue
      for (q, _) in cand.trace.questions do
        unless answers.contains q do answers := answers.insert q (← answerer.answer q)
  let answerNs := (← IO.monoNanosNow) - t0
  -- every question of every candidate is in the table; a lookup that misses holds nothing
  let answer (q : Question) : Answer := answers.getD q (Answer.unanswered "not computed")
  -- `LAKE_USAGE_DELTA_CHECK=1` (or `deltaCheck?`): for every candidate whose entry records its closure and against which
  -- the delta applies (`planDelta`), each question the delta takes as unchanged must hold, answered in full, and name no
  -- ambiguous declarer; then the delta's verdict is the full answers' too. A difference fails the decision, naming the
  -- question
  if ← deltaCheck?.getDM deltaCheckOn then
    let outside? := closure.outside? adm.exact?
    for (cand?, _) in cands do
      let some cand := cand? | continue
      let some rec := cand.entry.closure | continue
      let some plan ← planDelta store rec closure spec.toolchainGithash outside? | continue
      for (q, d) in cand.trace.questions do
        if plan.affects q then continue
        let a := answer q
        unless a.holds d && a.ambiguous?.isNone do
          throw <| IO.userError s!"LAKE_USAGE_DELTA_CHECK: {spec.module}, entry {cand.name}: the delta takes \
            {q.render} as unchanged, but answered in full it gives {a.text} for the recorded \
            {(Answer.ofRecorded q d).text}{(a.ambiguous?.map (s!", and its declarers are ambiguous: " ++ ·)).getD ""}"
  -- a candidate's files are observed only when nothing before them refuses it (`candidateFailure`'s order)
  let roots := store.readRoots spec
  let mut ios : Std.HashMap String IoResult := {}
  for (cand?, _) in cands do
    let some cand := cand? | continue
    if (refusingFlags consumerStrict cand.trace).isEmpty && (firstAmbiguous cand.trace answer).isNone &&
        (firstChanged cand.trace answer).isNone then
      ios := ios.insert cand.name.hex (← observe files roots cand)
  let io : IoCheck := fun n => ios.getD n.hex (.changed n.hex "not observed")
  let valid := cands.filterMap (·.1) |>.map fun c => (c.name, c.entry, c.trace)
  -- a candidate that could not be read is reported when it is newer than every candidate that was
  let (verdict, reported?) : Verdict × Option (EntryName × Entry × Trace) :=
    match decidePure valid answer io consumerStrict, cands[0]? with
    | .compile _, some (none, some r) => (.compile r, none)
    | .keep name, _ => (.keep name, valid.find? (·.1 == name))
    | v, _ => (v, valid[0]?)
  let questions := reported?.elim 0 (·.2.2.questions.size)
  return (verdict, recordOf spec (some identity) verdict names.size questions answerNs generation)

end Lake.Usage
