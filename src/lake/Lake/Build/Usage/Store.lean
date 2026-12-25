/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lean.Util.ModuleUsage.Contrib
public import Lake.Config.Cache
public import Lake.Build.Usage.Contracts
public import Lean.Data.PersistentHashMap
public import Lean.Data.PersistentHashSet
public import Std.Sync.Mutex
public import Lean.Util.ToolchainDigest
import Lake.Util.IO
import Lean.Environment
import Std.Time.DateTime.Timestamp
import Init.Data.SInt.Basic
import Std.Data.HashMap
import Std.Data.HashSet

/-!
# The store (C4), local backend

Layout `usage/v1/` under Lake's cache directory, the same as the shared backend's:

- `cas/<sha256>`: immutable blobs (outputs, records, entries). A reader checks the SHA-256 of what it read, so a blob
  that was cut or changed in place reads as unreadable, never as another blob.
- `idx/<identity>`: a JSON array of at most `indexSize` entry names, newest first, written after every blob it names.
  Two writers at once can lose a candidate, never add a wrong one.
- `ctl/cutoff`: the control (`Control`), read by every decision first. A missing file means enabled, generation 0.

A `Store` also holds what one build shares between its decisions (`Memo`), so that it is made once per build.
-/

open Lean Lean.ModuleUsage System

namespace Lake.Usage

/-- How many entries an identity's index keeps, newest first: what one lookup checks at most. -/
public def indexSize : Nat := 16

/-- `ctl/cutoff` (C4). Disabling sets `enabled := false` and raises `generation`; enabling raises it again. -/
public structure Control where
  enabled : Bool := true
  generation : Nat := 0
  reason : Option String := none
  commit : Option String := none
  toolchain : Option String := none
  changedAt : Option String := none

def controlKeys : Array String := #["at", "commit", "enabled", "generation", "reason", "toolchain"]

public def Control.toJson (c : Control) : Json :=
  Json.mkObj [("enabled", Lean.toJson c.enabled), ("generation", Lean.toJson c.generation),
    ("reason", optJson c.reason), ("commit", optJson c.commit), ("toolchain", optJson c.toolchain),
    ("at", optJson c.changedAt)]

public def Control.fromJson? (j : Json) : Except String Control := do
  exactKeys "ctl/cutoff" j controlKeys
  return {
    enabled := ← j.getObjValAs? Bool "enabled"
    generation := ← j.getObjValAs? Nat "generation"
    reason := ← optField j "reason"
    commit := ← optField j "commit"
    toolchain := ← optField j "toolchain"
    changedAt := ← optField j "at"
  }

/-- A file's SHA-256, kept while the file's stamp is the one it was hashed under. -/
public structure FileDigest where
  stamp : FileStamp
  sha256 : Sha256

/-- One contributor of an item under a question: the module, the SHA-256 of the record that holds the item, the view
it was read through (`Contrib.items` at a view and an `isExported`, or `Contrib.initsItem?`, as the answerer names it),
the item's digest, and for a `const` or `resolve` item the kinds byte its record's row lists the name under in that
view (`kernelKind` 1, `extraKind` 2), which the ambiguous-declarer rule reads (`Answerer.ambiguousDeclarer?`); 0 for
any other item. -/
public structure Contributor where
  module : Name
  contrib : String
  view : String
  digest : Digest
  kinds : UInt8 := 0

/-- A toolchain module as a setup names it (`Memo.toolchainModule?`), each path relative to the toolchain's
`lib/lean`. -/
public structure ToolchainModule where
  /-- `ImportArtifacts.toArrays`: the `.olean` parts, then the IR parts if it has any. -/
  arts : Array (Array FilePath)
  /-- Its contribution record, if the toolchain has one. -/
  contrib? : Option FilePath
  /-- Its direct imports, as its contribution record lists them, else as its `.olean`'s header does. -/
  imports : Array Import

/--
A toolchain admitted for decisions (C3): its root, and the exact projection of the manifest that the one admission of
the build (or of `lake decide`) read once and checked (`Lean.Toolchain.admitPinned`, PC14 r11). Only `Admission.ofStart`
makes one (its constructor is private), so a decision (`Lake.Usage.decide`, which takes one) runs only after its
toolchain was admitted, and it checks a closure against the manifest the admission bound, never against another read
of it.
-/
public structure Admission where
  private mk ::
  /-- The admitted toolchain's root. -/
  root : FilePath
  /-- The exact SHA-256 (64 hex) the admitted manifest lists for a path under the root. -/
  exact? : String → Option String

/--
The admission for decisions from `start`, the one admission that a build or a `lake decide` took
(`Lean.Toolchain.admitPinned`, PC14 r11): the `Admission` holds the pinned root and the manifest that admission read
once and checked against the SHA-256 its `.verified` file binds, and nothing reads the manifest again; else the first
file that differs, or the manifest when its bytes are not the verified ones. A `Pin` has no other maker than
`admitPinned`, so no `Admission` exists without an admission.
-/
public def Admission.ofStart (start : Except (FilePath × String) Lean.Toolchain.Pin) :
    Except (FilePath × String) Admission :=
  start.map fun pin => Admission.mk pin.root pin.manifest.exact?

/--
What one build shares between its decisions. Every module job of the build reads and updates these maps, so each is a
persistent map: an update copies only the path to its entry. (A value a reference shares between threads is never
updated in place, so an array-backed map copied all its buckets on every update: a toolchain closure of 668 records
took about a minute to index.)
-/
public structure Memo where
  files : IO.Ref (PersistentHashMap String FileDigest)
  /-- Each record read, by the hex of its SHA-256. -/
  contribs : IO.Ref (PersistentHashMap String Contrib)
  /-- From each question's item key (`Question.itemKey`) to every contributor of an item under it, over the records
  indexed so far (`indexed`). -/
  index : IO.Ref (PersistentHashMap Question (Array Contributor))
  /-- The record views already in `index`, as `<sha256>:<view>`. -/
  indexed : IO.Ref (PersistentHashSet String)
  /-- How many indexed loaded views of records declare each name. -/
  declarers : IO.Ref (PersistentHashMap Name Nat)
  /-- The names that two or more indexed loaded views declare: the only names `closureLoads` can list. -/
  duplicated : IO.Ref (PersistentHashSet Name)
  /-- The toolchain manifest's exact projection (path under the root to 64 hex), with the root it was read under. -/
  toolchain : IO.Ref (Option (String × (String → Option String)))
  /-- Each toolchain module a setup named (`Memo.toolchainModule?`), by its library directory and name. -/
  toolchainModules : IO.Ref (PersistentHashMap (String × Name) (Option ToolchainModule))
  /-- Held while a record view is added to the index (`Memo.indexItems`): the check that it is not indexed yet and its
  insertion are one step, so two jobs never both add one view, and no job answers from a view another job is adding. -/
  indexLock : Std.Mutex Unit
  /-- Held while a record that the memo does not hold under its stamp is read, hashed and decoded
  (`Memo.loadContrib`): one job reads it, and the jobs that need it meanwhile wait and then find it, where each job
  that started before it was held read and decoded it again (every job of a build's first wave, for each record of
  `Lean`'s closure). -/
  contribLock : Std.Mutex Unit

public def Memo.new : BaseIO Memo := do
  return {
    files := ← IO.mkRef {}, contribs := ← IO.mkRef {}, index := ← IO.mkRef {}, indexed := ← IO.mkRef {}
    declarers := ← IO.mkRef {}, duplicated := ← IO.mkRef {}, toolchain := ← IO.mkRef none
    toolchainModules := ← IO.mkRef {}, indexLock := ← Std.Mutex.new (), contribLock := ← Std.Mutex.new () }

/-- The path of `mod`'s file with extension `ext` relative to a toolchain's `lib/lean`, `/`-separated. -/
public def libRelPath (mod : Name) (ext : String) : FilePath :=
  "/".intercalate (mod.components.map (·.toString (escape := false))) ++ "." ++ ext

/-- The first `n` bytes of the file at `path`, or all of them if it is shorter. -/
public def readFileHead (path : FilePath) (n : USize := 65536) : IO ByteArray := do
  (← IO.FS.Handle.mk path .read).read n

/-- A record's first bytes that hold its header: a head of the file (`readFileHead`), or the whole file when `decode`
cannot read the header from that head and the file is longer. -/
public def decodeFileHead {α : Type} (path : FilePath) (decode : ByteArray → Except String α) :
    IO (Except String α) := do
  let head ← readFileHead path
  match decode head with
  | .ok a => return .ok a
  | .error e => if head.size < 65536 then return .error e else return decode (← IO.FS.readBinFile path)

/--
The toolchain module `mod` under the toolchain library directory `libDir`, read once per build
(`ToolchainModule`): the `.olean` parts and IR parts it has there, which the loader would find through the search path
(`Lean.readModuleDataPartsOfFile` reads the server and private parts beside a `module` file's `.olean`,
`Lean.readIRPartsOfMod` the `.ir` beside an `.ir.sig`), and its imports. They come from its contribution record, else,
for a toolchain built without records, from its `.olean`'s header, read only if that file has the exact SHA-256 the
toolchain's manifest lists for its path (`exact?`, by path under the toolchain's root), so that the closure a setup
names comes from no file the manifest does not bind. `none` when it has no `.olean`, its record cannot be read, or its
`.olean` is not the manifest's.
-/
public def Memo.toolchainModule? (m : Memo) (libDir : FilePath) (exact? : String → Option String) (mod : Name) :
    IO (Option ToolchainModule) := do
  let key := (libDir.toString, mod)
  if let some r := (← m.toolchainModules.get).find? key then return r
  let has (ext : String) : IO Bool := (libDir / libRelPath mod ext).pathExists
  let r ← id do
    unless ← has "olean" do return none
    let some (imports, contrib?) ← importsOf | return none
    let mut data := #[libRelPath mod "olean"]
    if (← has "olean.server") && (← has "olean.private") then
      data := data ++ #[libRelPath mod "olean.server", libRelPath mod "olean.private"]
    let mut ir := #[]
    if ← has "ir.sig" then
      ir := #[libRelPath mod "ir.sig"] ++ (if ← has "ir" then #[libRelPath mod "ir"] else #[])
    return some {arts := if ir.isEmpty then #[data] else #[data, ir], contrib?, imports}
  m.toolchainModules.modify (·.insert key r)
  return r
where
  /-- `mod`'s imports and record, from its record, else from its manifest-bound `.olean`'s header. -/
  importsOf : IO (Option (Array Import × Option FilePath)) := do
    let contrib := libRelPath mod "qcontrib"
    if ← (libDir / contrib).pathExists then
      -- a record of another module still names the closure; the decision refuses it, naming `mod` (`checkClosure`)
      let .ok (.ok (_, imports)) ← (decodeFileHead (libDir / contrib) Contrib.decodeImports?).toBaseIO
        | return none
      return some (imports, some contrib)
    let olean := libRelPath mod "olean"
    let some expected := exact? s!"lib/lean/{olean}" | return none
    let .ok sha ← (Lake.sha256File (libDir / olean)).toBaseIO | return none
    if sha.hex != expected then return none
    -- the region stays mapped for the rest of the process: the imports live in it
    let .ok (data, _) ← (readModuleData (libDir / olean)).toBaseIO | return none
    return some (data.imports, none)

/--
The SHA-256 of the file at `path`, streamed, with its stamp where that stamp stood for the bytes hashed: the same
before and after the hash, and its status-change time settled before the hash began (`stampSettled` by its general
bound, since the file system's type and clock tick are not read here). A file changed again within one tick of the file
system's clock can keep its stamp, so a stamp taken then is not given.
-/
public def sha256FileStamped (path : FilePath) : IO (Sha256 × Option FileStamp) := do
  -- the realtime clock, read before the first stat
  let start := (← Std.Time.Timestamp.now).toNanosecondsSinceUnixEpoch.val
  let stamp? ← fileStamp path
  let sha256 ← Lake.sha256File path
  let some stamp := stamp? | return (sha256, none)
  unless (← fileStamp path) == some stamp do return (sha256, none)
  let ctime : Int := stamp.ctimeSec.toNat * 1000000000 + stamp.ctimeNsec.toNat
  return (sha256, if stampSettled false 0 stamp.ctimeNsec 0 (Int64.ofInt (start - ctime)) then some stamp else none)

/--
The SHA-256 of the file at `path`, hashed once per build while its stamp holds: only a stamp that stood for the bytes
hashed is kept (`sha256FileStamped`), so a file changed again within one tick of the file system's clock is hashed
again. The file is streamed, not read whole.
-/
public def Memo.sha256File (m : Memo) (path : FilePath) : IO Sha256 := do
  let key := path.toString
  if let some stamp ← fileStamp path then
    if let some d := (← m.files.get).find? key then
      if d.stamp == stamp then return d.sha256
  let (sha256, stamp?) ← sha256FileStamped path
  if let some stamp := stamp? then
    m.files.modify (·.insert key {stamp, sha256})
  return sha256

/-- A store: its root (`…/usage/v1`), the workspace root that its entries' file checks name files under (`ws:` paths,
`Lake.ReadCheck`), and the build's memo. -/
public structure Store where
  root : FilePath
  workspace : FilePath
  memo : Memo

public def Store.ofDir (root workspace : FilePath) : BaseIO Store := return {root, workspace, memo := ← Memo.new}

/-- The local backend in the cache root `cache` (`Lake.usageStoreCache`: the one every toolchain shares), for the
workspace at `workspace`. -/
public def Store.local (cache : Cache) (workspace : FilePath) : BaseIO Store :=
  Store.ofDir (cache.dir / "usage" / "v1") workspace

public def Store.casPath (s : Store) (h : Sha256) : FilePath := s.root / "cas" / h.hex
public def Store.idxPath (s : Store) (identity : Sha256) : FilePath := s.root / "idx" / identity.hex
public def Store.ctlPath (s : Store) : FilePath := s.root / "ctl" / "cutoff"

/-- A temporary name beside `path`, by the process and 8 random bytes, so that no other writer, thread or process,
picks it. -/
def tmpBeside (path : FilePath) : IO FilePath := do
  let salt := (← IO.getRandomBytes 8).foldl (init := []) fun s b => s ++ (Nat.toDigits 16 (b.toNat + 256)).drop 1
  return s!"{path}.tmp.{← IO.Process.getPID}.{String.ofList salt}"

/-- Writes `bytes` to `path` through a temporary file renamed onto it (`tmpBeside`). -/
def writeBinAtomic (path : FilePath) (bytes : ByteArray) : IO Unit := do
  createParentDirs path
  let tmp ← tmpBeside path
  try
    IO.FS.writeBinFile tmp bytes
    IO.FS.rename tmp path
  finally
    discard <| (removeFileIfExists tmp).toBaseIO

/-- Makes `dest` a hard link of `src` through a temporary link renamed onto it: `true`, or `false` when the file system
refuses the link (`src` on another file system, or one without hard links), with `dest` as it was. -/
def linkAtomic (src dest : FilePath) : IO Bool := do
  createParentDirs dest
  let tmp ← tmpBeside dest
  match ← (IO.FS.hardLink src tmp).toBaseIO with
  | .error _ => return false
  | .ok () =>
    try
      IO.FS.rename tmp dest
      return true
    finally
      discard <| (removeFileIfExists tmp).toBaseIO

/-- The marker beside a blob that the store had to copy (`Store.putFile`), which trim ages by time alone. -/
public def copyMarker (blob : FilePath) : FilePath := blob.addExtension "copy"

/-- The bytes of blob `h`, or why they cannot be read: missing, unreadable, or not of SHA-256 `h`. A blob with other
bytes (damaged) is removed where it is found, so that the next put of those bytes makes it again: every keep of an
entry that names it would else fail to restore it (`store-unreadable`) and compile. -/
public def Store.readBlob (s : Store) (h : Sha256) : IO (Except String ByteArray) := do
  let path := s.casPath h
  match ← (IO.FS.readBinFile path).toBaseIO with
  | .error (.noFileOrDirectory ..) => return .error s!"blob {h} is missing"
  | .error e => return .error s!"blob {h}: {e}"
  | .ok bytes =>
    if sha256Bytes bytes == h then return .ok bytes
    discard <| (removeFileIfExists path).toBaseIO
    discard <| (removeFileIfExists (copyMarker path)).toBaseIO
    return .error s!"blob {h} does not have that SHA-256, so it was removed"

/-- Puts `bytes` into `cas/`, unless a blob of their SHA-256 is there; returns that SHA-256. The blob that is there is
not read again: a damaged one is removed where a read finds it (`Store.readBlob`). -/
public def Store.putBytes (s : Store) (bytes : ByteArray) : IO Sha256 := do
  let h := sha256Bytes bytes
  unless ← (s.casPath h).pathExists do writeBinAtomic (s.casPath h) bytes
  return h

/--
Puts the file at `path` into `cas/` as a hard link of it (as Lake's artifact cache holds an output), after reading it
once for its SHA-256, which it returns: the store holds no second copy of a build's outputs. A blob of that SHA-256
that is another file is linked again to this one, so that the blob of a build directory's current output is that
output, and its link count tells trim whether a build directory still holds it (`Store.trim`). Where the file system
refuses the link (another file system), the bytes are copied, once, and the blob gets its `copyMarker`.
-/
public def Store.putFile (s : Store) (path : FilePath) : IO Sha256 := do
  let bytes ← IO.FS.readBinFile path
  let h := sha256Bytes bytes
  let dest := s.casPath h
  if let .ok true ← (path.isSameFile dest).toBaseIO then return h
  unless ← linkAtomic path dest do
    unless ← dest.pathExists do
      writeBinAtomic dest bytes
      IO.FS.writeFile (copyMarker dest) ""
  return h

/-- Makes `dest` blob `h` (a hard link of it, through a temporary link renamed onto `dest`; a copy where the file
system refuses the link), after checking its SHA-256. -/
public def Store.restore (s : Store) (h : Sha256) (dest : FilePath) : IO Unit := do
  match ← s.readBlob h with
  | .ok bytes => unless ← linkAtomic (s.casPath h) dest do writeBinAtomic dest bytes
  | .error e => throw <| IO.userError e

/-- Writes entry `name`'s blob again with its own bytes (a new file renamed onto it), so that its status-change time
says when it was last kept: trim ages an entry whose outputs the build service holds by that time (`Store.trim`). -/
public def Store.touch (s : Store) (name : EntryName) : IO Unit := do
  if let .ok bytes ← s.readBlob name then writeBinAtomic (s.casPath name) bytes

/-- The names of the entries the index of `identity` holds, newest first; none if it has no index. -/
public def Store.lookup (s : Store) (identity : Sha256) : IO (Except String (Array EntryName)) := do
  match ← (IO.FS.readFile (s.idxPath identity)).toBaseIO with
  | .error (.noFileOrDirectory ..) => return .ok #[]
  | .error e => return .error s!"index of {identity}: {e}"
  | .ok text =>
    match Json.parse text >>= fromJson? (α := Array Sha256) with
    | .ok names => return .ok (names.extract 0 indexSize)
    | .error e => return .error s!"index of {identity}: {e}"

/-- Why an entry cannot be read: its blob is missing or damaged, it does not parse, or it is of another version. -/
public inductive EntryError where
  | unreadable (why : String)
  | version (v : Nat)

/-- The entry named `name`, read and checked. -/
public def Store.readEntry (s : Store) (name : EntryName) : IO (Except EntryError Entry) := do
  match ← s.readBlob name with
  | .error e => return .error (.unreadable e)
  | .ok bytes =>
    let some text := String.fromUTF8? bytes | return .error (.unreadable s!"entry {name} is not UTF-8")
    let some j := (Json.parse text).toOption | return .error (.unreadable s!"entry {name} is not JSON")
    if let .ok v := j.getObjValAs? Nat "v" then
      unless v == entryVersion do return .error (.version v)
    match Entry.fromJson? j with
    | .ok e => return .ok e
    | .error e => return .error (.unreadable s!"entry {name}: {e}")

/--
Records an entry whose blobs (outputs and records) are in `cas/` already: puts the entry, then puts its name first in
its identity's index, keeping the `indexSize` newest. Returns the entry's name.
-/
public def Store.write (s : Store) (entry : Entry) : IO EntryName := do
  let name ← s.putBytes entry.bytes
  let old ← match ← s.lookup entry.identity with
    | .ok names => pure names
    | .error _ => pure #[]
  let names := #[name] ++ old.filter (· != name) |>.extract 0 indexSize
  writeBinAtomic (s.idxPath entry.identity) (canonicalJson (toJson names)).toUTF8
  return name

/-- The control, or why it cannot be read. -/
public def Store.control (s : Store) : IO (Except String Control) := do
  match ← (IO.FS.readFile s.ctlPath).toBaseIO with
  | .error (.noFileOrDirectory ..) => return .ok {}
  | .error e => return .error s!"ctl/cutoff: {e}"
  | .ok text => return Json.parse text >>= Control.fromJson?

public def Store.setControl (s : Store) (c : Control) : IO Unit :=
  writeBinAtomic s.ctlPath (canonicalJson c.toJson).toUTF8

/-- How long trim keeps what no build directory holds (`Store.trim`), in seconds. -/
public structure TrimPolicy where
  /-- A blob with one link left (its build directories' files gone) for this long supersedes its entry; an unnamed
  blob with one link for this long goes (`LAKE_USAGE_TRIM_AGE`, a day). -/
  age : Nat := 86400
  /-- An entry whose outputs the build service holds (no local `olean` blob) goes this long after it was last kept;
  a blob the store had to copy (`copyMarker`) is aged by this too (`LAKE_USAGE_TRIM_HELD_AGE`, seven days). -/
  heldAge : Nat := 604800

/-- What one trim removed. -/
public structure TrimReport where
  entries : Nat := 0
  blobs : Nat := 0
  bytes : Nat := 0

/-- Seconds from `t` to `now`; 0 when `t` is later. -/
def secondsSince (now t : IO.FS.SystemTime) : Nat := (now.sec - t.sec).toNat

/-- Every blob entry `e` names: its outputs, its records and its other blobs. -/
def Entry.blobs (e : Entry) : Array Sha256 :=
  #[e.trace, e.contrib] ++ e.reads.toArray ++ e.times.toArray ++ e.commands.toArray ++ e.outputs.filterMap (·.2)

/-- Whether a store file's name is a writer's temporary file (`tmpBeside`). -/
def isTmpName (name : String) : Bool := (name.splitOn ".tmp.").length > 1

/-- Whether entry `name` (`e?`, `none` when its blob cannot be read) is superseded as of `now` under `p`
(`Store.trim`). -/
def Store.entrySuperseded (s : Store) (now : IO.FS.SystemTime) (p : TrimPolicy) (name : EntryName)
    (e? : Option Entry) : IO Bool := do
  let some e := e? | return true
  let meta? (path : FilePath) : IO (Option IO.FS.Metadata) := return (← path.metadata.toBaseIO).toOption
  -- An entry whose outputs the build service holds (no local `olean` blob) is aged since it was last kept
  let held ← match e.output? "olean" with
    | none => pure true
    | some h => pure (← meta? (s.casPath h)).isNone
  if held then
    let some m ← meta? (s.casPath name) | return true
    return secondsSince now m.statusChanged ≥ p.heldAge
  -- Each output file's blob; the log is a record the store wrote, which no build directory holds
  for (part, h?) in e.outputs do
    let some h := h? | continue
    if part == "log" then continue
    let blob := s.casPath h
    let some m ← meta? blob | return true
    if ← (copyMarker blob).pathExists then
      if secondsSince now m.statusChanged ≥ p.heldAge then return true
    else if m.numLinks ≤ 1 && secondsSince now m.statusChanged ≥ p.age then
      return true
  return false

/-- A blob that trim plans to remove (`Store.trimPlan`), with the link count and status-change time it was planned
on. -/
public structure TrimCandidate where
  path : FilePath
  numLinks : UInt64
  statusChanged : IO.FS.SystemTime
  byteSize : UInt64

/-- The blobs of `cas/` that trim removes as of `now` under `p` (`Store.trim`), given the names that remaining entries
name (`named`): each one no name keeps, with one link (no build directory holds it) for `p.age`, or a copy
(`copyMarker`) for `p.heldAge`, by its status-change time. -/
public def Store.trimPlan (s : Store) (now : IO.FS.SystemTime) (p : TrimPolicy) (named : Std.HashSet String) :
    IO (Array TrimCandidate) := do
  let casDir := s.root / "cas"
  unless ← casDir.isDir do return #[]
  let mut out := #[]
  for d in ← casDir.readDir do
    let name := d.fileName
    if isTmpName name || name.endsWith ".copy" || named.contains name then continue
    let .ok m ← d.path.metadata.toBaseIO | continue
    let copied ← (copyMarker d.path).pathExists
    let old := secondsSince now m.statusChanged ≥ (if copied then p.heldAge else p.age)
    if old && (copied || m.numLinks ≤ 1) then
      out := out.push {path := d.path, numLinks := m.numLinks, statusChanged := m.statusChanged, byteSize := m.byteSize}
  return out

/-- Removes each planned blob (`Store.trimPlan`) whose link count and status-change time are still the ones it was
planned on: a second look at deletion time, as pivot's collector makes, so that a blob a build linked since the plan (a
keep's restore, a put) or one written again stays. Returns how many blobs and bytes it removed. -/
public def trimApply (cands : Array TrimCandidate) : IO (Nat × Nat) := do
  let mut blobs := 0
  let mut bytes := 0
  for c in cands do
    let .ok m ← c.path.metadata.toBaseIO | continue
    unless m.numLinks == c.numLinks && m.statusChanged == c.statusChanged do continue
    if let .ok () ← (IO.FS.removeFile c.path).toBaseIO then
      blobs := blobs + 1
      bytes := bytes + c.byteSize.toNat
      discard <| (removeFileIfExists (copyMarker c.path)).toBaseIO
  return (blobs, bytes)

/--
Removes what no build directory holds any more, as of `now` under policy `p` (C4, "Trim"). An entry is current while
a build directory holds all of its outputs: each output blob (`Store.putFile`) is a hard link of a build directory's
file, so its link count falls to one when every build directory's file is gone, and that drop sets its status-change
time. An entry is superseded when one of its output blobs has had one link for `p.age` (by that time, never by its
modification time, so that an entry superseded a minute ago stays however old its outputs are), when an output blob
it names is missing (it cannot be kept), when its blob cannot be read, or, for an entry whose outputs the build service
holds (no local `olean` blob), when it was last kept (`Store.touch`) `p.heldAge` ago; a blob the store had to copy
(`copyMarker`) is aged by `p.heldAge`, since its link count says nothing. Superseded entries leave their indexes, and
a blob goes when no remaining entry names it and it has had one link for `p.age` (`p.heldAge` for a copy): so a blob
an entry shares with a current one stays, and a blob a build put moments ago, whose entry is not written yet, stays.
A blob that is gone makes a keep that read its entry before compile (`store-unreadable`); a lost index line loses a
keep, never soundness.
-/
public def Store.trim (s : Store) (now : IO.FS.SystemTime) (p : TrimPolicy := {}) : IO TrimReport := do
  let idxDir := s.root / "idx"
  unless ← idxDir.isDir do return {}
  -- Each index and its entries, each entry read once
  let mut indexes : Array (FilePath × Array EntryName) := #[]
  let mut entries : Std.HashMap String (EntryName × Option Entry) := {}
  for d in ← idxDir.readDir do
    if isTmpName d.fileName then continue
    let .ok text ← (IO.FS.readFile d.path).toBaseIO | continue
    let .ok names := Json.parse text >>= fromJson? (α := Array Sha256) | continue
    indexes := indexes.push (d.path, names)
    for n in names do
      unless entries.contains n.hex do
        let e? := match ← s.readEntry n with
          | .ok e => some e
          | .error _ => none
        entries := entries.insert n.hex (n, e?)
  -- Which entries are superseded
  let mut superseded : Std.HashSet String := {}
  for (key, (name, e?)) in entries.toList do
    if ← s.entrySuperseded now p name e? then superseded := superseded.insert key
  -- The blobs the remaining entries name, and their own blobs
  let mut named : Std.HashSet String := {}
  for (key, (_, e?)) in entries.toList do
    if superseded.contains key then continue
    if let some e := e? then
      named := named.insert key
      for h in e.blobs do named := named.insert h.hex
  let mut report : TrimReport := {}
  -- The indexes without the superseded entries
  for (path, names) in indexes do
    let keep := names.filter fun n => !superseded.contains n.hex
    if keep.size == names.size then continue
    if keep.isEmpty then
      discard <| (removeFileIfExists path).toBaseIO
    else
      writeBinAtomic path (canonicalJson (toJson keep)).toUTF8
  report := {report with entries := superseded.size}
  -- The blobs no remaining entry names, each with one link for long enough, removed only if unchanged since then
  let (blobs, bytes) ← trimApply (← s.trimPlan now p named)
  return {report with blobs, bytes}

end Lake.Usage
