/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lake.Build.Usage.Store
import Lean.CompactedRegion
import Lean.Data.Json
import Lean.Util.ToolchainDigest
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
declare, and the stamps and SHA-256 of their files. The build's own records go into the memo on top, as before, so
lookups and answers are those of a memo built from the records (C1, C5).

Layout under the store's root:

- `tci/<key>.json`, the pointer: the blob's SHA-256, and the blob's stamp as it was when that hash was taken, if it had
  settled (`sha256FileStamped`).
- `tci/blobs/<sha256>`, the blob: the `ToolchainIndex`, written as one compacted region (`CompactedRegion.save`), as an
  `.olean` is, and mapped on load, never freed (`mappedIndexes`).
- `tci/lake/<sha256 of a path>.json`: the SHA-256 and settled stamp of a file mapped into the Lake process, hashed
  again only when its stamp changes.
- `tci/<key>.writing`: made exclusively by the build that saves a new blob, so builds that find no blob at once do not
  each spend the save; one older than five minutes is ignored. No build waits on it.

The key (`keyOf`) is the SHA-256 of the toolchain's compiler digest, of the manifest's projection of its contribution
records (each `.qcontrib` path with its exact SHA-256: the records are written after the compiler digest, which does not
bind them), of the bytes of every executable file mapped into the Lake process (the blob's layout is Lake's and
Lean's code), and of the format number. A mapping whose file is deleted, or whose device and inode are not those of the
file now at its path, gives no key, and the build uses no stored index.

A build maps the blob only while a stat of it gives the pointer's settled stamp both before and after the mapping: blob
names are their SHA-256 and a blob is only ever renamed into place, so only a write to the mapped file in place could
change its bytes, and such a write moves its status-change time. Any other stamp hashes the blob again; a hash that
differs discards it, and a stamp that has not settled maps nothing in that build. Without a stored index the build
indexes the records as it would without the store, and saves a new blob at its end when its memo holds more than the
seeded one (`ToolchainIndex.save`). Every file here is written as a private temporary file renamed into place. A save
removes the blobs no pointer names that are older than an hour; a build that has mapped one keeps its mapping when the
file is unlinked. `lake usage index verify` rebuilds the index afresh for the views the stored one holds and lists every
difference (`ToolchainIndex.verify`).
-/

open Lean Lean.ModuleUsage System

namespace Lake.Usage

/-- The format of the stored toolchain index, raised whenever `ToolchainIndex`, or a type its maps hold, changes. -/
public def toolchainIndexFormat : Nat := 1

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

/-- The realtime clock when this process initialized Lake's modules, after the loader mapped its executable files. -/
builtin_initialize lakeStartNs : Int ← do return (← Std.Time.Timestamp.now).toNanosecondsSinceUnixEpoch.val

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

/-- A SHA-256, with the stamp of the file it was taken from if that stamp had settled. -/
structure HashRecord where
  sha256 : String
  stamp? : Option FileStamp

def HashRecord.json (r : HashRecord) : Json :=
  Json.mkObj [("sha256", toJson r.sha256), ("stamp", r.stamp?.elim Json.null stampJson)]

def HashRecord.ofJson? (j : Json) : Except String HashRecord := do
  let stamp? ← match j.getObjValD "stamp" with
    | .null => pure none
    | s => some <$> stampOfJson? s
  return {sha256 := ← j.getObjValAs? String "sha256", stamp?}

/-- Writes `text` to `path` as a private temporary file renamed into place. -/
def writeReplacing (path : FilePath) (text : String) : IO Unit := do
  if let some dir := path.parent then IO.FS.createDirAll dir
  let tmp ← uniqueTmpPath path
  IO.FS.writeFile tmp text
  IO.FS.rename tmp path

def readHashRecord? (path : FilePath) : BaseIO (Option HashRecord) := do
  let .ok text ← (IO.FS.readFile path).toBaseIO | return none
  return (Json.parse text >>= HashRecord.ofJson?).toOption

/--
The SHA-256 of the file at `file`, hashed only when a stat of it does not give the settled stamp that `record` keeps from
an earlier hash; when it hashed, writes the new record, with the new stamp if it settled (`sha256FileStamped`). `none`
if the file cannot be read.
-/
def hashUnderStamp (file record : FilePath) : IO (Option HashRecord) := do
  let old? ← readHashRecord? record
  if let some old := old? then
    if let some s := old.stamp? then
      if (← fileStamp file) == some s then return some old
  let .ok (sha, stamp?) ← (sha256FileStamped file).toBaseIO | return none
  let r : HashRecord := {sha256 := sha.hex, stamp?}
  unless old?.any (fun o => o.sha256 == r.sha256 && o.stamp? == r.stamp?) do
    discard <| (writeReplacing record r.json.compress).toBaseIO
  return some r

/-! ## The key -/

/-- Linux's `makedev`, as `/proc/self/maps` prints a device (`major:minor`, hexadecimal) and `stat` gives it. -/
def makedev (major minor : Nat) : UInt64 :=
  (((major % 0x1000) <<< 8) ||| (minor % 0x100) ||| ((minor >>> 8) <<< 20) ||| ((major >>> 12) <<< 44)).toUInt64

def hexNat? (s : String) : Option Nat :=
  s.foldl (init := some 0) fun acc c => acc.bind fun n =>
    if '0' ≤ c && c ≤ '9' then some (16 * n + (c.toNat - '0'.toNat))
    else if 'a' ≤ c && c ≤ 'f' then some (16 * n + (c.toNat - 'a'.toNat + 10))
    else none

/--
Whether the file whose stamp is `stamp` is the object a mapping names by device `dev` and inode `ino`: the same device
and inode; or, where they differ (on overlayfs, as in most containers, the kernel names a mapping by the underlying
file, which a stat through the overlay does not give), a status-change time settled before this process initialized
(`lakeStartNs`, `stampSettled`'s general bound): replacing or rewriting the file at the path since sets a later one.
-/
def isMappedObject (stamp : FileStamp) (dev ino : UInt64) : Bool :=
  stamp.dev == dev && stamp.ino == ino ||
    let ctime : Int := stamp.ctimeSec.toNat * 1000000000 + stamp.ctimeNsec.toNat
    stampSettled false 0 stamp.ctimeNsec 0 (Int64.ofInt (lakeStartNs - ctime))

/--
The SHA-256 of the bytes of every executable file mapped into this process (`/proc/self/maps`), each hashed under its
stamp (`tci/lake/`), in the order of their hashes; or why there is none: no map to read, or a mapping whose file is
deleted, or that is not the file now at its path (`isMappedObject`).
-/
def mappedCodeDigest (tci : FilePath) : IO (Except String String) := do
  let .ok maps ← (IO.FS.readFile "/proc/self/maps").toBaseIO | return .error "/proc/self/maps cannot be read"
  let mut seen : Std.HashSet String := {}
  let mut hashes : Array String := #[]
  for line in maps.splitOn "\n" do
    let fields := (line.splitOn " ").filter (· != "")
    let [_, perms, _, dev, ino, _] := fields.take 6 | continue
    unless perms.contains 'x' do continue
    -- the path is everything after the first `/` of the line
    let path := match line.splitOn "/" with
      | _ :: rest@(_ :: _) => some ("/" ++ "/".intercalate rest)
      | _ => none
    let some path := path | continue
    if path.endsWith " (deleted)" then return .error s!"{path}: mapped, and deleted since"
    if seen.contains path then continue
    seen := seen.insert path
    let some devNat := (match dev.splitOn ":" with
      | [ma, mi] => do let ma ← hexNat? ma; let mi ← hexNat? mi; pure (makedev ma mi)
      | _ => none) | return .error s!"{path}: an unreadable device in /proc/self/maps"
    let some inoNat := ino.toNat? | return .error s!"{path}: an unreadable inode in /proc/self/maps"
    let some stamp ← fileStamp path | return .error s!"{path}: mapped, and cannot be stat'ed"
    unless isMappedObject stamp devNat inoNat.toUInt64 do
      return .error s!"{path}: mapped, and another file is at its path now"
    let some r ← hashUnderStamp path (tci / "lake" / s!"{(sha256Bytes path.toUTF8).hex}.json") |
      return .error s!"{path}: mapped, and cannot be read"
    -- the file hashed must still be the one mapped
    unless (← fileStamp path).any (isMappedObject · devNat inoNat.toUInt64) do
      return .error s!"{path}: mapped, and another file is at its path now"
    hashes := hashes.push r.sha256
  if hashes.isEmpty then return .error "/proc/self/maps lists no executable file"
  return .ok (sha256Bytes (String.join (hashes.qsort (· < ·)).toList).toUTF8).hex

/-- The manifest's projection of the toolchain's contribution records: each `.qcontrib` path it lists, in its order,
with its exact SHA-256. -/
def recordsProjection (man : Toolchain.Manifest) : String :=
  String.join <| man.paths.toList.filterMap fun p =>
    if p.endsWith ".qcontrib" then some s!"{p}\t{(man.exact? p).getD "-"}\n" else none

/-- The key of the toolchain at `root` and of this Lake process (see the module docstring), with the manifest read for
it, or why there is none. -/
def keyOf (tci root : FilePath) : IO (Except String (String × Toolchain.Manifest)) := do
  let compiler ← match ← Toolchain.readCompilerDigest root with
    | .ok d => pure d
    | .error e => return .error e
  let man ← match ← Toolchain.readManifest root with
    | .ok m => pure m
    | .error e => return .error e
  let code ← match ← mappedCodeDigest tci with
    | .ok d => pure d
    | .error e => return .error e
  let text := s!"compiler {compiler}\nrecords {(sha256Bytes (recordsProjection man).toUTF8).hex}\ncode {code}\n\
    format {toolchainIndexFormat}\n"
  return .ok ((sha256Bytes text.toUTF8).hex, man)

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
  let blob := tci / "blobs" / ptr.sha256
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
    writeReplacing pointer (HashRecord.json {sha256 := sha.hex, stamp? := some stamp}).compress
    return some stamp

/-- Sets `memo`'s maps to `t`'s: the build's own records then go on top, as into an empty memo. -/
public def ToolchainIndex.seed (memo : Memo) (t : ToolchainIndex) : BaseIO Unit := do
  memo.index.set t.index
  memo.indexed.set t.indexed
  memo.declarers.set t.declarers
  memo.duplicated.set t.duplicated
  memo.contribs.set t.contribs
  memo.files.set t.files

/--
Seeds `memo` with the stored index of the toolchain at `root` and this Lake process, if the store at `storeRoot` holds a
good one (see the module docstring), and the memo's manifest with the manifest read for the key. Fails no build: a
missing, unsettled or mismatched index leaves the memo's maps empty and says why in the state's note.
-/
public def ToolchainIndex.load (storeRoot root : FilePath) (memo : Memo) : BaseIO ToolchainIndexState := do
  let tci := storeRoot / "tci"
  let recordDir := (root / "lib" / "lean").toString ++ "/"
  let (key, man) ← match ← (keyOf tci root).toBaseIO with
    | .ok (.ok r) => pure r
    | .ok (.error e) | .error e => return {recordDir, note := s!"toolchain index: no key ({e})"}
  memo.toolchain.set (some (root.toString, man.exact?))
  let base : ToolchainIndexState := {pointer? := some (tci / s!"{key}.json"), key, recordDir}
  match ← (findStored tci key).toBaseIO with
  | .error e => return {base with note := s!"toolchain index: {e}"}
  | .ok (.missing why) => return {base with note := s!"toolchain index: {why}"}
  | .ok (.unsettled blob) =>
    return {base with skipSave := true, note := s!"toolchain index: {blob} has not settled; the build indexes the records"}
  | .ok (.ok t blob) =>
    ToolchainIndex.seed memo t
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
    if path.startsWith recordDir && path.endsWith ".qcontrib" then m.insert path d else m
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
      if let some r ← readHashRecord? e.path then named := named.insert r.sha256
  let now := (← Std.Time.Timestamp.now).toNanosecondsSinceUnixEpoch.val / 1000000000
  for e in ← (tci / "blobs").readDir do
    if named.contains e.fileName then continue
    let .ok md ← e.path.metadata.toBaseIO | continue
    if now - md.modified.sec > 3600 then
      discard <| (IO.FS.removeFile e.path).toBaseIO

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
  /-- Writes the toolchain part of `memo` as a blob, renamed into `blobs`, and points `pointer` at it. -/
  writeBlob (blobs pointer tci : FilePath) (records views : Nat) : IO String := do
    let t ← ToolchainIndex.ofMemo memo state.key state.recordDir
    let tmp ← uniqueTmpPath (blobs / "new")
    try
      discard <| (unsafe (CompactedRegion.save tmp `lakeToolchainIndex t #[] none : IO Compactor))
      let sha ← Lake.sha256File tmp
      let blob := blobs / sha.hex
      IO.FS.rename tmp blob
      -- the stamp after the rename has not settled: the next build that maps the blob hashes it once and keeps its stamp
      writeReplacing pointer (HashRecord.json {sha256 := sha.hex, stamp? := none}).compress
      removeUnnamedBlobs tci
      return s!"toolchain index: saved {blob} ({records} records, {views} views)"
    catch e =>
      discard <| (IO.FS.removeFile tmp).toBaseIO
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
  let (key, _) ← match ← keyOf tci root with
    | .ok r => pure r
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
  for (path, d) in t.files.toList do
    unless path.startsWith recordDir && path.endsWith ".qcontrib" do continue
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
