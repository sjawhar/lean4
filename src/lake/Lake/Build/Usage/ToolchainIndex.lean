/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lake.Build.Usage.Store
import Lean.CompactedRegion
import Lean.Util.RuntimeDigest
import Lean.Data.Json
public import Lean.Util.ToolchainDigest
import Lake.Util.IO
import Std.Time.DateTime.Timestamp
import Init.Data.String.TakeDrop
import Init.Data.String.Search

/-!
# The stored toolchain index

A build's decisions and self-checks read the records of their closures and index them (`Memo`). For a closure that
imports `Lean`, that is 2,433 records to decode and about 3.2 million items to index, about 27 s, while the toolchain's
records do not change under one toolchain. So the store keeps the toolchain part of a build's memo, and the next build
seeds its memo with it (`ToolchainIndex.load`): the decoded records, the index of their items, the names two of them
declare, and the stamps and SHA-256 of their files, by path relative to the toolchain's `lib/lean`, so a toolchain
moved or linked elsewhere seeds the same entries. The build's own records go into the memo on top, as before, so
lookups and answers are those of a memo built from the records (C1, C5).

Layout under the store's root:

- `tci/<key>.json`, the pointer: the blob's file name, its SHA-256, and its stamp as it was when that hash was taken, if
  it had settled (`sha256FileStamped`).
- `tci/blobs/i<random>`, the blob: the `ToolchainIndex`, written as one compacted region (`CompactedRegion.save`), as
  an `.olean` is, and mapped on load, never freed (`mappedIndexes`). The save writes it under a name no pointer names,
  and never renames it: it waits until the blob's status-change time has settled, hashes it, and only then writes the
  pointer with that stamp, so the next build maps it without hashing it again.
- `tci/lake/<sha256 of a path>.json`: the SHA-256 and settled stamp of a file mapped into the Lake process, as read
  through a descriptor proved to be the mapped object, hashed again only when that descriptor's stamp changes.
- `tci/<key>.writing`: made exclusively by the build that saves a new blob, so builds that find no blob at once do not
  each spend the save; one older than five minutes is ignored. No build waits on it.

The key (`keyOf`) is the SHA-256 of the toolchain's compiler digest, of the manifest's projection of its contribution
records (each `.qcontrib` path with its exact SHA-256: the records are written after the compiler digest, which does not
bind them), of the bytes of every executable file mapped into the Lake process (the blob's layout is Lake's and
Lean's code), and of the format number. Each mapped file is read through a descriptor the runtime proved to be the
mapped object (`Lean.ModuleUsage.mappedCode`: the same device and inode, or a one-page mapping of the descriptor that
the kernel names as it names the first); a mapping that no file at its path is (deleted, replaced, bound over), or a
file that changed while it was hashed, gives no key, and the build uses no stored index.

A build maps the blob only while a stat of it gives the pointer's settled stamp both before and after the mapping: the
pointer names a blob only after its hash was taken under a settled stamp, and nothing writes the blob after that, so
only a write to it in place could change its bytes, and such a write moves its status-change time. Any other stamp
hashes the blob again; a hash that differs discards it, and a stamp that has not settled maps nothing in that build.
Without a stored index the build indexes the records as it would without the store, and saves a new blob at its end
when its memo holds more than the seeded one (`ToolchainIndex.save`). Every other file here is written as a private
temporary file renamed into place. A save removes the blobs no pointer names that are older than an hour; a build that
has mapped one keeps its mapping when the file is unlinked. `lake usage index verify` rebuilds the index afresh for the
views the stored one holds and lists every difference (`ToolchainIndex.verify`).
-/

open Lean Lean.ModuleUsage System

namespace Lake.Usage

/-- The format of the stored toolchain index, raised whenever `ToolchainIndex`, or a type its maps hold, changes: 3 since
`Contributor` holds the kinds byte (`Contributor.kinds`, the ambiguous-declarer rule). -/
public def toolchainIndexFormat : Nat := 3

/-- The toolchain part of a build's `Memo` (see the module docstring). -/
public structure ToolchainIndex where
  /-- The key it was saved under (`keyOf`), checked after the mapping: the header of the blob. -/
  key : String
  index : PersistentHashMap Question (Array Contributor)
  indexed : PersistentHashSet String
  /-- For each name a constant's `exact` item of a record declares, how many records declare it. -/
  declarers : PersistentHashMap Name Nat
  /-- The names two records declare (`Memo.duplicated`). -/
  duplicated : PersistentHashSet Name
  contribs : PersistentHashMap String Contrib
  files : PersistentHashMap String FileDigest

/-- The regions of the toolchain indexes this process mapped. They are never freed: the memo's maps point into them. -/
builtin_initialize mappedIndexes : IO.Ref (Array CompactedRegion) ← IO.mkRef #[]

/-- How a build found the stored index (`ToolchainIndex.load`): the pointer it looked at, and what it seeded. -/
public structure ToolchainIndexState where
  /-- The pointer of this toolchain and Lake, `none` when there is no key (and nothing is saved). -/
  pointer? : Option FilePath := none
  /-- The key (`keyOf`), which a saved blob holds. -/
  key : String := ""
  /-- The toolchain's record directory (`lib/lean` under its root), with a trailing separator. -/
  recordDir : String := ""
  /-- How many views and records the seeded memo held: the build saves a new blob when its memo holds more. -/
  seededViews : Nat := 0
  seededRecords : Nat := 0
  /-- The stored blob holds, but its stamp has not settled: the build maps nothing, and saves nothing either. -/
  skipSave : Bool := false
  /-- What `lake build -v` reports about the index, at the build's end. -/
  note : String := ""
  deriving Inhabited

/-! ## Hash records -/

def stampJson (s : FileStamp) : Json :=
  Json.mkObj [("dev", toJson s.dev.toNat), ("ino", toJson s.ino.toNat), ("size", toJson s.size.toNat),
    ("mtimeSec", toJson s.mtimeSec.toNat), ("mtimeNsec", toJson s.mtimeNsec.toNat),
    ("ctimeSec", toJson s.ctimeSec.toNat), ("ctimeNsec", toJson s.ctimeNsec.toNat), ("kind", toJson s.kind.toNat)]

def stampOfJson? (j : Json) : Except String FileStamp := do
  let f (k : String) : Except String UInt64 := return (← j.getObjValAs? Nat k).toUInt64
  return {
    dev := ← f "dev", ino := ← f "ino", size := ← f "size", mtimeSec := ← f "mtimeSec"
    mtimeNsec := ← f "mtimeNsec", ctimeSec := ← f "ctimeSec", ctimeNsec := ← f "ctimeNsec", kind := ← f "kind" }

/-- A SHA-256, with the stamp of the file it was taken from if that stamp had settled; for a pointer, also the name of
the blob's file under `tci/blobs` (`none`: the SHA-256 names it, as in a pointer the test of a forged blob writes). -/
structure HashRecord where
  sha256 : String
  stamp? : Option FileStamp
  file? : Option String := none

/-- The name of the blob's file under `tci/blobs` that a pointer `r` names. -/
def HashRecord.blobName (r : HashRecord) : String := r.file?.getD r.sha256

def HashRecord.json (r : HashRecord) : Json :=
  Json.mkObj <| [("sha256", toJson r.sha256), ("stamp", r.stamp?.elim Json.null stampJson)] ++
    r.file?.toList.map (("file", toJson ·))

def HashRecord.ofJson? (j : Json) : Except String HashRecord := do
  let stamp? ← match j.getObjValD "stamp" with
    | .null => pure none
    | s => some <$> stampOfJson? s
  let file? ← match j.getObjValD "file" with
    | .null => pure none
    | f => some <$> (fromJson? f : Except String String)
  -- a name with a separator, or `..`, would leave `tci/blobs`: such a pointer is not read
  if let some f := file? then
    unless !f.isEmpty && f != "." && f != ".." && !f.contains '/' && !f.contains '\\' do
      throw s!"the blob name {f} is not a file name"
  return {sha256 := ← j.getObjValAs? String "sha256", stamp?, file?}

/-- Writes `text` to `path` as a private temporary file renamed into place. -/
def writeReplacing (path : FilePath) (text : String) : IO Unit := do
  if let some dir := path.parent then IO.FS.createDirAll dir
  let tmp ← uniqueTmpPath path
  IO.FS.writeFile tmp text
  IO.FS.rename tmp path

def readHashRecord? (path : FilePath) : BaseIO (Option HashRecord) := do
  let .ok text ← (IO.FS.readFile path).toBaseIO | return none
  return (Json.parse text >>= HashRecord.ofJson?).toOption

/-! ## The key -/

/-- A stamp as `Lean.ModuleUsage.mappedCode` gives it: 64 bytes, eight little-endian 64-bit words in the order of
`FileStamp`'s fields. -/
def stampOfBytes? (b : ByteArray) : Option FileStamp := do
  guard (b.size == 64)
  let w (i : Nat) : UInt64 := (List.range 8).foldl (init := 0) fun acc k =>
    acc ||| ((b.get! (8 * i + k)).toUInt64 <<< (8 * k).toUInt64)
  return {
    dev := w 0
    ino := w 1
    size := w 2
    mtimeSec := w 3
    mtimeNsec := w 4
    ctimeSec := w 5
    ctimeNsec := w 6
    kind := w 7 }

/--
The SHA-256 of the bytes of every executable file mapped into this process, in the order of their hashes, each read
through a descriptor the runtime proved to be the mapped object (`Lean.ModuleUsage.mappedCode`), and hashed only when
that descriptor's stamp is not the settled one its record keeps (`tci/lake/`); or why there is none: a mapping no file
at its path is, or a file that changed while it was hashed.
-/
def mappedCodeDigest (tci : FilePath) : IO (Except String String) := do
  -- the realtime clock, read before the descriptors' stamps
  let start := (← Std.Time.Timestamp.now).toNanosecondsSinceUnixEpoch.val
  let files ← match ← mappedCode with
    | .ok fs => pure fs
    | .error e => return .error e
  let mut hashes : Array String := #[]
  for h : i in [0:files.size] do
    let (path, bytes) := files[i]
    let some stamp := stampOfBytes? bytes | return .error s!"{path}: an unreadable stamp"
    let record := tci / "lake" / s!"{(sha256Bytes path.toUTF8).hex}.json"
    let old? ← readHashRecord? record
    if let some old := old? then
      if old.stamp? == some stamp then
        hashes := hashes.push old.sha256
        continue
    let (sha, after) ← match ← mappedCodeSha256 i with
      | .ok r => pure r
      | .error e => return .error s!"{path}: {e}"
    unless stampOfBytes? after == some stamp do return .error s!"{path}: the mapped file changed while it was hashed"
    let ctime : Int := stamp.ctimeSec.toNat * 1000000000 + stamp.ctimeNsec.toNat
    let settled := stampSettled false 0 stamp.ctimeNsec 0 (Int64.ofInt (start - ctime))
    let r : HashRecord := {sha256 := sha, stamp? := if settled then some stamp else none}
    unless old?.any (fun o => o.sha256 == r.sha256 && o.stamp? == r.stamp?) do
      discard <| (writeReplacing record r.json.compress).toBaseIO
    hashes := hashes.push sha
  if hashes.isEmpty then return .error "this process maps no executable file"
  return .ok (sha256Bytes (String.join (hashes.qsort (· < ·)).toList).toUTF8).hex

/-- The manifest's projection of the toolchain's contribution records: each `.qcontrib` path it lists, in its order,
with its exact SHA-256. -/
def recordsProjection (man : Toolchain.Manifest) : String :=
  String.join <| man.paths.toList.filterMap fun p =>
    if p.endsWith ".qcontrib" then some s!"{p}\t{(man.exact? p).getD "-"}\n" else none

/-- The key of the toolchain at `root`, whose manifest is `man`, and of this Lake process (see the module docstring),
or why there is none. -/
def keyOf (tci root : FilePath) (man : Toolchain.Manifest) : IO (Except String String) := do
  let compiler ← match ← Toolchain.readCompilerDigest root with
    | .ok d => pure d
    | .error e => return .error e
  let code ← match ← mappedCodeDigest tci with
    | .ok d => pure d
    | .error e => return .error e
  let text := s!"compiler {compiler}\nrecords {(sha256Bytes (recordsProjection man).toUTF8).hex}\ncode {code}\n\
    format {toolchainIndexFormat}\n"
  return .ok (sha256Bytes text.toUTF8).hex

/-! ## Load -/

/-- The SHA-256 prefix of a `Memo.indexed` slot, `<sha256>:<view key>`. -/
def slotSha (slot : String) : String := (slot.takeWhile (· != ':')).copy

/-- The SHA-256 of each toolchain record in `files`, the record files under `recordDir`. -/
def toolchainShas (files : PersistentHashMap String FileDigest) (recordDir : String) : Std.HashSet String :=
  files.foldl (init := {}) fun s path d =>
    if path.startsWith recordDir && path.endsWith ".qcontrib" then s.insert d.sha256.hex else s

/-- Maps the blob at `blob` if a stat of it gives `stamp` both before and after the mapping. -/
def mapUnderStamp (blob : FilePath) (stamp : FileStamp) : IO (Except String ToolchainIndex) := do
  unless (← fileStamp blob) == some stamp do return .error "its stamp changed"
  let (t, region) ← unsafe (CompactedRegion.read (α := ToolchainIndex) blob #[] : IO (ToolchainIndex × CompactedRegion))
  -- the region is never freed, whether or not it is used: nothing may point into a freed region
  mappedIndexes.modify (·.push region)
  unless (← fileStamp blob) == some stamp do return .error "its stamp changed while it was mapped"
  return .ok t

/-- What `ToolchainIndex.load` found at the key, before seeding. -/
inductive Found where
  | ok (t : ToolchainIndex) (blob : FilePath)
  | missing (why : String)
  /-- The blob holds the pointer's SHA-256, and its stamp has not settled. -/
  | unsettled (blob : FilePath)

/-- The stored index the pointer `tci/<key>.json` names, if it holds: see the module docstring. -/
def findStored (tci : FilePath) (key : String) : IO Found := do
  let pointer := tci / s!"{key}.json"
  let some ptr ← readHashRecord? pointer | return .missing "none stored for this toolchain and Lake"
  let blob := tci / "blobs" / ptr.blobName
  let mismatch := s!"{blob} is missing or does not hold the SHA-256 its pointer names; the build indexes the records \
    and saves a new one"
  let stamp ← match ptr.stamp? with
    | some s => if (← fileStamp blob) == some s then pure (some s) else rehash blob pointer ptr mismatch
    | none => rehash blob pointer ptr mismatch
  let some stamp := stamp | return .unsettled blob
  match ← (mapUnderStamp blob stamp).toBaseIO with
  | .ok (.ok t) =>
    if t.key == key then return .ok t blob
    return .missing s!"{blob} holds the index of another key; the build indexes the records and saves a new one"
  | .ok (.error why) => return .missing s!"{blob} could not be mapped ({why}); the build indexes the records"
  | .error e => return .missing s!"{blob} could not be mapped ({e}); the build indexes the records"
where
  /-- Hashes the blob: its settled stamp, which it writes into the pointer, or `none` if the stamp has not settled. -/
  rehash (blob pointer : FilePath) (ptr : HashRecord) (mismatch : String) : IO (Option FileStamp) := do
    let .ok (sha, stamp?) ← (sha256FileStamped blob).toBaseIO | throw <| IO.userError mismatch
    unless sha.hex == ptr.sha256 do throw <| IO.userError mismatch
    let some stamp := stamp? | return none
    writeReplacing pointer (HashRecord.json {ptr with stamp? := some stamp}).compress
    return some stamp

/-- Sets `memo`'s maps to `t`'s, its record paths under `recordDir` (the toolchain's `lib/lean` with a trailing
separator): the build's own records then go on top, as into an empty memo. -/
public def ToolchainIndex.seed (memo : Memo) (t : ToolchainIndex) (recordDir : String) : BaseIO Unit := do
  memo.index.set t.index
  memo.indexed.set t.indexed
  memo.declarers.set t.declarers
  memo.duplicated.set t.duplicated
  memo.contribs.set t.contribs
  memo.files.set (t.files.foldl (init := {}) fun m rel d => m.insert (recordDir ++ rel) d)

/--
Seeds `memo` with the stored index of the toolchain at `root`, whose manifest as the build read it is `manifest`, and of
this Lake process, if the store at `storeRoot` holds a good one (see the module docstring), and the memo's manifest with
`manifest`. Fails no build: a missing, unsettled or mismatched index leaves the memo's maps empty and says why in the
state's note.
-/
public def ToolchainIndex.load (storeRoot root : FilePath) (manifest : Except String Toolchain.Manifest)
    (memo : Memo) : BaseIO ToolchainIndexState := do
  let tci := storeRoot / "tci"
  let recordDir := (root / "lib" / "lean").toString ++ "/"
  let man ← match manifest with
    | .ok m => pure m
    | .error e => return {recordDir, note := s!"toolchain index: no key ({e})"}
  memo.toolchain.set (some (root.toString, man.exact?))
  let key ← match ← (keyOf tci root man).toBaseIO with
    | .ok (.ok k) => pure k
    | .ok (.error e) | .error e => return {recordDir, note := s!"toolchain index: no key ({e})"}
  let base : ToolchainIndexState := {pointer? := some (tci / s!"{key}.json"), key, recordDir}
  match ← (findStored tci key).toBaseIO with
  | .error e => return {base with note := s!"toolchain index: {e}"}
  | .ok (.missing why) => return {base with note := s!"toolchain index: {why}"}
  | .ok (.unsettled blob) =>
    return {base with skipSave := true, note := s!"toolchain index: {blob} has not settled; the build indexes the records"}
  | .ok (.ok t blob) =>
    ToolchainIndex.seed memo t recordDir
    let records := t.contribs.foldl (fun n _ _ => n + 1) 0
    let views := t.indexed.fold (fun n _ => n + 1) 0
    return {base with
      seededViews := views, seededRecords := records
      note := s!"toolchain index: mapped {blob} ({records} records, {views} views)" }

/-! ## Save -/

/-- The declarer counts and the names two records declare, of `index`: a constant's `exact` item has one key per name,
so its contributors are all the records that declare the name. -/
def declarersOf (index : PersistentHashMap Question (Array Contributor)) :
    PersistentHashMap Name Nat × PersistentHashSet Name :=
  index.foldl (init := ({}, {})) fun (declarers, duplicated) q cs =>
    match q.kind == .const && q.field == .exact, q.names[0]? with
    | true, some n =>
      let modules := cs.foldl (fun ms c => if ms.contains c.module then ms else ms.push c.module) #[]
      (declarers.insert n modules.size, if modules.size ≥ 2 then duplicated.insert n else duplicated)
    | _, _ => (declarers, duplicated)

/-- The toolchain part of `memo` (see `ToolchainIndex`): the records under `recordDir`, their views, their items, and
the names two of them declare. -/
public def ToolchainIndex.ofMemo (memo : Memo) (key recordDir : String) : BaseIO ToolchainIndex := do
  let files0 ← memo.files.get
  let shas := toolchainShas files0 recordDir
  let files := files0.foldl (init := {}) fun m path d =>
    if path.startsWith recordDir && path.endsWith ".qcontrib" then m.insert (path.drop recordDir.length).copy d else m
  let contribs := (← memo.contribs.get).foldl (init := {}) fun m sha c => if shas.contains sha then m.insert sha c else m
  let indexed := (← memo.indexed.get).fold (init := {}) fun s slot =>
    if shas.contains (slotSha slot) then s.insert slot else s
  let index := (← memo.index.get).foldl (init := ({} : PersistentHashMap Question (Array Contributor)))
    fun index q cs =>
      let cs := cs.filter (shas.contains ·.contrib)
      if cs.isEmpty then index else index.insert q cs
  let (declarers, duplicated) := declarersOf index
  return {key, index, indexed, declarers, duplicated, contribs, files}

/-- Makes `marker` exclusively, or removes it and makes it again when it is older than five minutes; `false` while
another build holds a young one. -/
def claimMarker (marker : FilePath) : IO Bool := do
  let make : IO Bool := do
    match ← (IO.FS.Handle.mk marker .writeNew).toBaseIO with
    | .ok _ => return true
    | .error _ => return false
  if ← make then return true
  let .ok md ← marker.metadata.toBaseIO | return ← make
  let now := (← Std.Time.Timestamp.now).toNanosecondsSinceUnixEpoch.val / 1000000000
  if now - md.modified.sec < 300 then return false
  discard <| (IO.FS.removeFile marker).toBaseIO
  make

/-- Removes the blobs of `tci/blobs` that no pointer of `tci` names and that are older than an hour. -/
def removeUnnamedBlobs (tci : FilePath) : IO Unit := do
  let mut named : Std.HashSet String := {}
  for e in ← tci.readDir do
    if e.fileName.endsWith ".json" then
      if let some r ← readHashRecord? e.path then named := named.insert r.blobName
  let now := (← Std.Time.Timestamp.now).toNanosecondsSinceUnixEpoch.val / 1000000000
  for e in ← (tci / "blobs").readDir do
    if named.contains e.fileName then continue
    let .ok md ← e.path.metadata.toBaseIO | continue
    if now - md.modified.sec > 3600 then
      discard <| (IO.FS.removeFile e.path).toBaseIO

/-- Waits, for at most five seconds, until the status-change time of the file at `path` lies far enough in the past
that a hash starting now takes its stamp with it (`sha256FileStamped`: `stampSettled` by its general bound, 2 s). -/
def waitSettled (path : FilePath) : IO Unit := do
  for _ in [0:50] do
    let some s ← fileStamp path | return
    let now := (← Std.Time.Timestamp.now).toNanosecondsSinceUnixEpoch.val
    let ctime : Int := s.ctimeSec.toNat * 1000000000 + s.ctimeNsec.toNat
    if stampSettled false 0 s.ctimeNsec 0 (Int64.ofInt (now - ctime)) then return
    IO.sleep 100

/--
At a build's end: when its memo holds toolchain records or views the seeded index did not (`ToolchainIndexState`), and
no other build is saving one (`tci/<key>.writing`), saves the toolchain part of the memo as a new blob, points the key's
pointer at it, and removes the blobs no pointer names that are older than an hour. Returns what `lake build -v`
reports, or `none` when there was nothing to save.
-/
public def ToolchainIndex.save (storeRoot : FilePath) (state : ToolchainIndexState) (memo : Memo) :
    IO (Option String) := do
  let some pointer := state.pointer? | return none
  if state.skipSave then return none
  let shas := toolchainShas (← memo.files.get) state.recordDir
  let views := (← memo.indexed.get).fold (init := 0) fun n slot => if shas.contains (slotSha slot) then n + 1 else n
  if shas.size ≤ state.seededRecords && views ≤ state.seededViews then return none
  let tci := storeRoot / "tci"
  let blobs := tci / "blobs"
  IO.FS.createDirAll blobs
  let marker := pointer.withExtension "writing"
  unless ← claimMarker marker do return some "toolchain index: another build is saving it; not saved"
  let saved ← (writeBlob blobs pointer tci shas.size views).toBaseIO
  discard <| (IO.FS.removeFile marker).toBaseIO
  match saved with
  | .ok note => return some note
  | .error e => throw e
where
  /-- Writes the toolchain part of `memo` as a blob under a new random name in `blobs`, hashes it once its stamp has
  settled, and points `pointer` at it with that stamp. -/
  writeBlob (blobs pointer tci : FilePath) (records views : Nat) : IO String := do
    let t ← ToolchainIndex.ofMemo memo state.key state.recordDir
    -- The blob keeps the name it is written under: a rename would move its status-change time after the hash, so the
    -- stamp the pointer holds would not have settled, and the next build would hash the whole blob again (about 2 s
    -- for the 581 MB index of MachCSL's toolchain). No pointer names it until its hash is taken.
    let r := (← IO.getRandomBytes 16).foldl (init := 0) fun r b => r * 256 + b.toNat
    let name := s!"i{String.ofList (Nat.toDigits 16 r)}"
    let blob := blobs / name
    try
      discard <| (unsafe (CompactedRegion.save blob `lakeToolchainIndex t #[] none : IO Compactor))
      waitSettled blob
      let (sha, stamp?) ← sha256FileStamped blob
      writeReplacing pointer (HashRecord.json {sha256 := sha.hex, stamp?, file? := some name}).compress
      removeUnnamedBlobs tci
      return s!"toolchain index: saved {blob} ({records} records, {views} views)"
    catch e =>
      discard <| (IO.FS.removeFile blob).toBaseIO
      throw e

/-! ## Verify -/

def allViews : Array View := #[.plain, .exported, .private, .ir]

def viewOfTag? (tag : String) : Option View := allViews.find? (toString ·.tag == tag)

/-- The items a record's view slot holds, from the slot's view key (`itemsKey` or `initsKey`), or `none` if the key
names no view of this format. -/
def slotItems? (c : Contrib) (key : String) : Option (Array (Question × Digest)) :=
  match key.splitOn ":" with
  | ["inits", l, i, r] => do
    let l ← viewOfTag? l
    let i ← viewOfTag? i
    let initRuntime ← match r with | "true" => some true | "false" => some false | _ => none
    return (c.initsItem? l i initRuntime).toArray.map fun d => (({kind := .inits} : Question).itemKey, d)
  | [t, e] => do
    let v ← viewOfTag? t
    let isExported ← match e with | "true" => some true | "false" => some false | _ => none
    return c.items v isExported
  | _ => none

/--
`lake usage index verify`: maps the stored index of the toolchain at `root` and this Lake process in the store at
`storeRoot`, builds it afresh from the record files for the views it holds, and returns the lines that list every
difference (see `S1Ledger-index-interface.md`) with the exit code: 0 with none, 1 with some, 2 when there is no stored
index to verify.
-/
public def ToolchainIndex.verify (storeRoot root : FilePath) : IO (Array String × UInt32) := do
  let tci := storeRoot / "tci"
  let recordDir := (root / "lib" / "lean").toString ++ "/"
  let man ← match ← Toolchain.readManifest root with
    | .ok m => pure m
    | .error e => return (#[s!"index: no key ({e})"], 2)
  let key ← match ← keyOf tci root man with
    | .ok k => pure k
    | .error e => return (#[s!"index: no key ({e})"], 2)
  let (t, blob) ← match ← (findStored tci key).toBaseIO with
    | .ok (.ok t blob) => pure (t, blob)
    | .ok (.missing why) => return (#[s!"index: {why}"], 2)
    | .ok (.unsettled blob) => return (#[s!"index: {blob} has not settled; nothing is verified"], 2)
    | .error e => return (#[s!"index: {e}"], 2)
  let records := t.contribs.foldl (fun n _ _ => n + 1) 0
  let nviews := t.indexed.fold (fun n _ => n + 1) 0
  let mut out := #[s!"index: {blob} ({records} records, {nviews} views)"]
  let mut differences := 0
  -- each record afresh from its file, by the SHA-256 the stored index holds for it
  let mut fresh : Std.HashMap String Contrib := {}
  for (rel, d) in t.files.toList do
    let path := recordDir ++ rel
    let bytes ← IO.FS.readBinFile path
    let sha := (sha256Bytes bytes).hex
    if sha != d.sha256.hex then
      out := out.push s!"record changed: {path} (stored {d.sha256.hex}, file {sha})"
      differences := differences + 1
      continue
    match Contrib.decode? bytes with
    | .ok c => fresh := fresh.insert sha c
    | .error e =>
      out := out.push s!"record changed: {path} (stored {d.sha256.hex}, file {sha}: {e})"
      differences := differences + 1
  -- each stored view slot's items afresh, as `Memo.indexItems` adds them
  let mut expected : Std.HashMap Question (Array Contributor) := {}
  let mut contributors := 0
  for slot in t.indexed.toList do
    let sha := slotSha slot
    let key := (slot.drop (sha.length + 1)).copy
    let some c := fresh[sha]? | continue
    let some items := slotItems? c key |
      out := out.push s!"extra: view {slot} names no view of this format"
      differences := differences + 1
      continue
    for (q, d) in items do
      let c' : Contributor := {module := c.module, contrib := sha, view := key, digest := d}
      expected := expected.insert q (((expected.get? q).getD #[]).push c')
      contributors := contributors + 1
  let render (q : Question) (c : Contributor) : String := s!"{q} {c.module} {c.view} {c.digest.hex}"
  let same (a b : Contributor) : Bool :=
    a.module == b.module && a.contrib == b.contrib && a.view == b.view && a.digest == b.digest
  for (q, cs) in expected.toList do
    let stored := (t.index.find? q).getD #[]
    for c in cs do
      unless stored.any (same c) do
        out := out.push s!"missing: {render q c}"
        differences := differences + 1
  for (q, cs) in t.index.toList do
    let exp := (expected.get? q).getD #[]
    for c in cs do
      unless exp.any (same c) do
        out := out.push s!"extra: {render q c}"
        differences := differences + 1
  let freshIndex := expected.fold (init := ({} : PersistentHashMap Question (Array Contributor))) fun m q cs => m.insert q cs
  let (declarers, duplicated) := declarersOf freshIndex
  let mut counts := 0
  for (n, m) in declarers.toList do
    counts := counts + 1
    let s := (t.declarers.find? n).getD 0
    if s != m then
      out := out.push s!"declarers: {n} stored {s} fresh {m}"
      differences := differences + 1
  for (n, s) in t.declarers.toList do
    if (declarers.find? n).isNone then
      out := out.push s!"declarers: {n} stored {s} fresh 0"
      differences := differences + 1
  for n in duplicated.toList ++ t.duplicated.toList do
    if duplicated.contains n != t.duplicated.contains n then
      out := out.push s!"duplicated: {n} stored {t.duplicated.contains n} fresh {duplicated.contains n}"
      differences := differences + 1
  out := out.push s!"verified: {nviews} views, {contributors} contributors, {counts} declarer counts, \
    {differences} differences"
  return (out, if differences == 0 then 0 else 1)

end Lake.Usage
