/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lake.Build.Usage.Store
public import Lake.Build.Usage.Manifest
import Lake.Util.IO
import Lake.Util.Url
import Init.Data.String.Legacy
import Std.Data.HashMap

/-!
# Store retention (`lake cache usage-gc`)

A blob is referenced when an index (`idx/`) names it as an entry, when an entry an index names names it, or when a
manifest (`manifests/`) younger than 30 days names it. A collection (`collect`) first lists `cas/`, then reads every
index and manifest. It marks each blob nothing references (`gc/unreferenced/<sha256>`, `Mark`) with the time it first saw
it so and the generation it had then, removes the mark of a blob referenced again or rewritten since, and deletes a
blob only when its mark is older than the limit (7 days), and only if the blob still has the generation and
metageneration it listed. So a blob that loses its last reference stays at least the limit, whatever its age, and a
writer that reuses a marked blob rewrites it first (`SharedStore.refresh`, `Store.putBytes`), which the deletion's
precondition then sees. It also deletes each manifest older than 30 days.

The shared backend is a Cloud Storage bucket: the listing is its XML API's, from the usage endpoint's origin and bucket
(`<origin>/<bucket>[/<prefix>]`, the path-style URL Lake's services use). The local backend keeps its marks in the
store's own directory, compares a blob's inode and modification time where the shared one compares its generation and
metageneration, and holds the store's collection lock (`gc.lock`); Lake runs it at a build's start at most once a day
(`dailyLocalCollection`).
-/

open Lean System

namespace Lake.Usage

/--
One object a listing names (`Backend.list`): its name below the listed directory, its generation and metageneration
(in the local backend: its inode and its modification time), its size, and when it was last written, in seconds since
the epoch.
-/
public structure Listed where
  name : String
  generation : String
  metageneration : String
  size : Nat
  written : Int

/-- The mark of a blob nothing references (`gc/unreferenced/<sha256>`): when a collection first saw it so, in seconds
since the epoch, and the generation it had then. -/
public structure Mark where
  first : Int
  generation : String

def Mark.toJson (m : Mark) : Json :=
  Json.mkObj [("v", Lean.toJson 1), ("first", Lean.toJson m.first), ("generation", Lean.toJson m.generation)]

def Mark.fromJson? (j : Json) : Except String Mark := do
  checkVersion "mark" j 1
  exactKeys "mark" j #["first", "generation", "v"]
  return {first := ← j.getObjValAs? Int "first", generation := ← j.getObjValAs? String "generation"}

/-- What a collection lists, reads and changes of one backend of a store. -/
public structure Backend where
  /-- Every object below the directory `dir` (`cas`, `idx`, `manifests`, `gc/unreferenced`), by its name below it. -/
  list : (dir : String) → IO (Except String (Array Listed))
  /-- The bytes of the object at `path` below the store's root; `none` if there is none. -/
  read : (path : String) → IO (Except String (Option ByteArray))
  /-- Creates the mark of the blob `name` (`gc/unreferenced/<name>`); one that is there is left as it is. -/
  putMark : (name : String) → Mark → IO (Except String Unit)
  /-- Removes the mark of the blob `name`, if there is one. -/
  removeMark : (name : String) → IO (Except String Unit)
  /-- Deletes the object at `path` only if it is still `listed`, both generations: `false` if it changed or is gone. -/
  delete : (path : String) → (listed : Listed) → IO (Except String Bool)

/-- What one collection did. -/
public structure GcReport where
  listed : Nat := 0
  listedBytes : Nat := 0
  referenced : Nat := 0
  marked : Nat := 0
  unmarked : Nat := 0
  deleted : Nat := 0
  freed : Nat := 0
  kept : Nat := 0
  manifestsDeleted : Nat := 0

public def GcReport.line (r : GcReport) : String :=
  s!"usage-gc: listed {r.listed} blobs ({r.listedBytes} bytes), {r.referenced} referenced; marked {r.marked}, \
    unmarked {r.unmarked}; deleted {r.deleted} ({r.freed} bytes freed); {r.kept} kept by their preconditions; \
    {r.manifestsDeleted} manifests older than 30 days deleted"

/-- How long a manifest names the blobs it names, in seconds: 30 days. -/
public def manifestLifetime : Int := 30 * 86400

/--
The digests a manifest's row names: its entry, each blob the row names, and each blob its inline entry names
(`Entry.blobNames`, the `commands` record included).
-/
public def ManifestModule.blobs (m : ManifestModule) : Array Sha256 :=
  let named := (#[m.entry, m.trace, m.contrib, m.times, m.reads] ++ m.parts.map (·.2)).filterMap (·.map (·.sha256))
  match m.entryBytes.map (Json.parse · >>= Entry.fromJson?) with
  | some (.ok entry) => named ++ entry.blobNames
  | _ => named

/-- How many reads of a backend a collection runs at once (`mapBounded`). -/
def readWidth : Nat := 16

/-- `f` of each element of `xs`, in order, running at most `width` of them at once. -/
def mapBounded (xs : Array α) (f : α → IO β) (width : Nat := readWidth) : IO (Array β) := do
  let mut out := #[]
  let mut i := 0
  while i < xs.size do
    let tasks ← (xs.extract i (i + width)).mapM fun x => IO.asTask (f x)
    for t in tasks do out := out.push (← IO.ofExcept (← IO.wait t))
    i := i + width
  return out

/--
A collection of `b` at the time `now` (seconds since the epoch) that deletes what was marked more than
`unreferencedFor` seconds before (module doc). With `hold?`, it waits, once it has listed and read everything and
before it changes anything, until that file exists, having created `<hold>.waiting`: a test changes the store there,
as a writer can while a collection runs. An index, manifest or entry that it cannot read stops it before it deletes
anything: it never deletes what it could not tell is unreferenced.
-/
public def collect (b : Backend) (now unreferencedFor : Int) (hold? : Option FilePath := none) :
    IO (Except String GcReport) := do
  let cas ← match ← b.list "cas" with
    | .ok l => pure l
    | .error e => return .error s!"cas/: {e}"
  let idx ← match ← b.list "idx" with
    | .ok l => pure l
    | .error e => return .error s!"idx/: {e}"
  let mut entries : Std.HashSet String := {}
  for (i, read) in (← mapBounded idx (fun i => do return (i, ← b.read s!"idx/{i.name}"))) do
    let bytes ← match read with
      | .ok (some bytes) => pure bytes
      | .ok none => continue
      | .error e => return .error s!"idx/{i.name}: {e}"
    match (String.fromUTF8? bytes).elim (.error "not UTF-8") Json.parse >>= fromJson? (α := Array Sha256) with
    | .ok names => for n in names do entries := entries.insert n.hex
    | .error e => return .error s!"idx/{i.name}: {e}"
  let manifests ← match ← b.list "manifests" with
    | .ok l => pure l
    | .error e => return .error s!"manifests/: {e}"
  let mut refs : Std.HashSet String := {}
  let old := manifests.filter fun m => now - m.written > manifestLifetime
  let young := manifests.filter fun m => now - m.written ≤ manifestLifetime
  for (m, read) in (← mapBounded young (fun m => do return (m, ← b.read s!"manifests/{m.name}"))) do
    let bytes ← match read with
      | .ok (some bytes) => pure bytes
      | .ok none => continue
      | .error e => return .error s!"manifests/{m.name}: {e}"
    match Manifest.ofBytes? bytes with
    | .ok manifest =>
      for (_, row) in manifest.rows do
        for h in row.blobs do refs := refs.insert h.hex
    | .error e => return .error s!"manifests/{m.name}: {e}"
  for (e, read) in (← mapBounded entries.toArray (fun e => do return (e, ← b.read s!"cas/{e}"))) do
    refs := refs.insert e
    let bytes ← match read with
      | .ok (some bytes) => pure bytes
      | .ok none => continue
      | .error err => return .error s!"cas/{e}: {err}"
    match (String.fromUTF8? bytes).elim (.error "not UTF-8") Json.parse >>= Entry.fromJson? with
    | .ok entry => for h in entry.blobNames do refs := refs.insert h.hex
    | .error err => return .error s!"entry {e}: {err}"
  let markList ← match ← b.list "gc/unreferenced" with
    | .ok l => pure l
    | .error e => return .error s!"gc/unreferenced/: {e}"
  let mut marks : Std.HashMap String Mark := {}
  for (l, read) in (← mapBounded markList (fun l => do return (l, ← b.read s!"gc/unreferenced/{l.name}"))) do
    -- a mark that cannot be read counts as none: the blob is marked again, which only delays its deletion
    let .ok (some bytes) := read | continue
    if let .ok m := (String.fromUTF8? bytes).elim (.error "not UTF-8") Json.parse >>= Mark.fromJson? then
      marks := marks.insert l.name m
  if let some hold := hold? then
    IO.FS.writeFile (hold.toString ++ ".waiting") ""
    let deadline := (← IO.monoMsNow) + 600000
    while !(← hold.pathExists) do
      if (← IO.monoMsNow) > deadline then return .error s!"{hold} did not appear within 10 minutes"
      IO.sleep 50
  let mut r : GcReport := {listed := cas.size, listedBytes := cas.foldl (· + ·.size) 0}
  let fail (e : String) : IO (Except String GcReport) := return .error e
  for blob in cas do
    let mark? := marks[blob.name]?
    if refs.contains blob.name then
      r := {r with referenced := r.referenced + 1}
      if mark?.isSome then
        if let .error e ← b.removeMark blob.name then return ← fail e
        r := {r with unmarked := r.unmarked + 1}
      continue
    match mark? with
    | none =>
      if let .error e ← b.putMark blob.name {first := now, generation := blob.generation} then return ← fail e
      r := {r with marked := r.marked + 1}
    | some m =>
      if m.generation != blob.generation then
        -- rewritten since it was marked: a writer reused it, so its time starts again
        if let .error e ← b.removeMark blob.name then return ← fail e
        if let .error e ← b.putMark blob.name {first := now, generation := blob.generation} then return ← fail e
        r := {r with unmarked := r.unmarked + 1, marked := r.marked + 1}
      else if now - m.first > unreferencedFor then
        match ← b.delete s!"cas/{blob.name}" blob with
        | .ok true =>
          if let .error e ← b.removeMark blob.name then return ← fail e
          r := {r with deleted := r.deleted + 1, freed := r.freed + blob.size}
        | .ok false => r := {r with kept := r.kept + 1}
        | .error e => return ← fail e
  let listedNames : Std.HashSet String := cas.foldl (·.insert ·.name) {}
  for (name, _) in marks do
    unless listedNames.contains name do
      if let .error e ← b.removeMark name then return ← fail e
  for m in old do
    match ← b.delete s!"manifests/{m.name}" m with
    | .ok true => r := {r with manifestsDeleted := r.manifestsDeleted + 1}
    | .ok false => pure ()
    | .error e => return ← fail e
  return .ok r

/-! ## The shared backend -/

/-- Seconds since the epoch of a Cloud Storage time, `YYYY-MM-DDTHH:MM:SS[.fff]Z`. -/
def parseUtcTime? (s : String) : Option Int := do
  let s := (s.splitOn ".")[0]!
  let s := if s.endsWith "Z" then (s.dropEnd 1).toString else s
  let [date, time] := s.splitOn "T" | none
  let [y, mo, d] := date.splitOn "-" | none
  let [h, mi, se] := time.splitOn ":" | none
  let (y, mo, d, h, mi, se) := (← y.toNat?, ← mo.toNat?, ← d.toNat?, ← h.toNat?, ← mi.toNat?, ← se.toNat?)
  -- days from the civil date (Howard Hinnant's algorithm), for years after 0
  let (y, mo, d, h, mi, se) : Int × Int × Int × Int × Int × Int := (y, mo, d, h, mi, se)
  let y := if mo ≤ 2 then y - 1 else y
  let era := y / 400
  let yoe := y - era * 400
  let mp := if mo > 2 then mo - 3 else mo + 9
  let doy := (153 * mp + 2) / 5 + d - 1
  let doe := yoe * 365 + yoe / 4 - yoe / 100 + doy
  let days := era * 146097 + doe - 719468
  return days * 86400 + h * 3600 + mi * 60 + se

/-- The text of each element `tag` in `xml`, in order. -/
def xmlValues (xml tag : String) : Array String :=
  ((xml.splitOn s!"<{tag}>").drop 1).toArray.map fun part => (part.splitOn s!"</{tag}>")[0]!

/--
The listing URL of the shared store's bucket and the key prefix of its root (`usage/v1/` below the usage endpoint's
path in the bucket), from a path-style usage endpoint `<origin>/<bucket>[/<prefix>]`.
-/
def SharedStore.bucket? (s : SharedStore) : Option (String × String) := do
  let endpoint ← s.service.usageEndpoint?
  let origin ← urlOrigin? endpoint
  let parts := ((endpoint.drop origin.length).toString.splitOn "/").filter (!·.isEmpty)
  let bucket ← parts[0]?
  let sub := "/".intercalate (parts.drop 1)
  return (s!"{origin}/{bucket}", (if sub.isEmpty then "" else sub ++ "/") ++ storeLayout ++ "/")

/-- Every object of the shared store below `dir`, from the bucket's listing, page by page. -/
public def SharedStore.list (s : SharedStore) (dir : String) : IO (Except String (Array Listed)) := do
  let some (bucketUrl, root) := s.bucket? | return .error s!"{s.root}: no bucket to list"
  let keyPrefix := s!"{root}{dir}/"
  let mut out := #[]
  let mut marker := ""
  repeat
    let url := s!"{bucketUrl}?prefix={uriEncode keyPrefix}&marker={uriEncode marker}"
    let page ← IO.FS.withTempFile fun _ tmp => do
      match ← tryLog (s.getFile url tmp fun _ => pure ()) with
      | .ok true => return Except.ok (← IO.FS.readFile tmp)
      | .ok false => return .error s!"{url}: HTTP 404"
      | .error e => return .error e
    let xml ← match page with
      | .ok xml => pure xml
      | .error e => return .error e
    for c in xmlValues xml "Contents" do
      let some key := (xmlValues c "Key")[0]? | return .error s!"{url}: a listed object has no key"
      let some name := key.dropPrefix? keyPrefix | continue
      out := out.push {
        name := name.toString, generation := ((xmlValues c "Generation")[0]?).getD ""
        metageneration := ((xmlValues c "MetaGeneration")[0]?).getD ""
        size := (((xmlValues c "Size")[0]?).bind String.toNat?).getD 0
        written := (((xmlValues c "LastModified")[0]?).bind parseUtcTime?).getD 0 }
    unless xml.contains "<IsTruncated>true</IsTruncated>" do break
    let next := ((xmlValues xml "NextMarker")[0]?).getD ((out.back?.map (keyPrefix ++ ·.name)).getD "")
    if next.isEmpty || next == marker then return .error s!"{url}: a truncated listing names no next marker"
    marker := next
  return .ok out

/-- The names of the blobs a collection marked (`gc/unreferenced/`), which a writer refreshes when it reuses them. -/
public def SharedStore.marked (s : SharedStore) : IO (Except String (Std.HashSet String)) := do
  return (← s.list "gc/unreferenced").map fun l => l.foldl (·.insert ·.name) {}

/-- The shared store as a collection reads and changes it (`collect`). -/
public def SharedStore.backend (s : SharedStore) : Backend where
  list := s.list
  read := s.getObject?
  putMark name m := do return ← tryLog do
    let url := s.service.remoteUsageUrl s!"gc/unreferenced/{name}"
    let r ← s.service.putRemoteObjectIf url (canonicalJson m.toJson) "0"
    unless r.code == 200 || r.code == 201 || r.code == 412 do error s!"{url}: HTTP {r.code}"
  removeMark name := do return ← tryLog do
    let url := s.service.remoteUsageUrl s!"gc/unreferenced/{name}"
    let r ← s.service.deleteRemoteObjectIf url none none
    unless r.code == 200 || r.code == 204 || r.code == 404 do error s!"{url}: HTTP {r.code}"
  delete path listed := do return ← tryLog do
    let url := s.service.remoteUsageUrl path
    let r ← s.service.deleteRemoteObjectIf url (some listed.generation) (some listed.metageneration)
    if r.code == 200 || r.code == 204 then return true
    if r.code == 412 || r.code == 404 then return false
    error s!"{url}: HTTP {r.code}"

/-! ## The local backend -/

/-- An object of the local store as a listing gives it: its inode and modification time stand for its generations. -/
def listedOf (name : String) (m : IO.FS.Metadata) : Listed :=
  { name, generation := toString m.inode, metageneration := s!"{m.modified.sec}.{m.modified.nsec}"
    size := m.byteSize.toNat, written := m.modified.sec }

/-- The local store at `root` as a collection reads and changes it (`collect`). -/
public def localBackend (root : FilePath) : Backend where
  list dir := do
    let base := root / dir
    unless (← base.isDir) do return .ok #[]
    match ← (base.walkDir).toBaseIO with
    | .error e => return .error s!"{base}: {e}"
    | .ok files =>
      let mut out := #[]
      for f in files do
        let some rel := (f.toString.dropPrefix? (base.toString ++ "/")).map (·.toString) | continue
        -- a blob or a mark is named by its SHA-256, a manifest by `<commit>/<builder>.json`: anything else is a
        -- temporary file of a write in progress
        unless (Sha256.ofHex? rel).isSome || (dir == "manifests" && rel.endsWith ".json") do continue
        match ← f.metadata.toBaseIO with
        | .ok m => if m.type matches .file then out := out.push (listedOf rel m)
        | .error (.noFileOrDirectory ..) => pure ()
        | .error e => return .error s!"{f}: {e}"
      return .ok out
  read path := do
    match ← (IO.FS.readBinFile (root / path)).toBaseIO with
    | .ok bytes => return .ok (some bytes)
    | .error (.noFileOrDirectory ..) => return .ok none
    | .error e => return .error s!"{root / path}: {e}"
  putMark name m := do
    let file := root / "gc" / "unreferenced" / name
    if ← file.pathExists then return .ok ()
    return (← (writeBinAtomic file (canonicalJson m.toJson).toUTF8).toBaseIO).mapError toString
  removeMark name := do
    return (← (removeFileIfExists (root / "gc" / "unreferenced" / name)).toBaseIO).mapError toString
  -- The check and the removal are one step for a writer: the file moves to a tomb name first, and the tomb (what was
  -- moved, whatever the path held at the moment of the move) is checked; a writer's file that is not the listed one is
  -- put back, unless a writer has put a fresh copy at the path since, which then stays
  delete path listed := do
    let file := root / path
    let tomb := root / s!"{path}.gc-tomb"
    match ← (IO.FS.rename file tomb).toBaseIO with
    | .error (.noFileOrDirectory ..) => return .ok false
    | .error e => return .error s!"{file}: {e}"
    | .ok _ =>
      let m ← match ← tomb.metadata.toBaseIO with
        | .ok m => pure m
        | .error e => return .error s!"{tomb}: {e}"
      let moved := listedOf listed.name m
      if moved.generation == listed.generation && moved.metageneration == listed.metageneration then
        match ← (IO.FS.removeFile tomb).toBaseIO with
        | .ok _ => return .ok true
        | .error e => return .error s!"{tomb}: {e}"
      -- not the listed file: a writer's, which goes back unless a fresher copy is at the path already
      let back ← if (← file.pathExists) then (IO.FS.removeFile tomb).toBaseIO else (IO.FS.rename tomb file).toBaseIO
      match back with
      | .ok _ => return .ok false
      | .error e => return .error s!"{file}: {e}"

/--
Runs `act` holding the local store's collection lock (`gc.lock` in `root`), which one collection of the store holds at
a time: `none` without running it when another holds it and `wait` is false.
-/
public def withCollectionLock (root : FilePath) (wait : Bool) (act : IO α) : IO (Option α) := do
  IO.FS.createDirAll root
  let h ← IO.FS.Handle.mk (root / "gc.lock") .append
  unless (← h.tryLock) do
    unless wait do return none
    h.lock
  try some <$> act finally h.unlock

/-- How long a blob that nothing references stays, in seconds, by default: 7 days. -/
public def defaultUnreferencedFor : Int := 7 * 86400

/--
The collection of the local store at `root` that a build runs at its start (`lake cache usage-gc --local`): only for a
store that holds blobs, at most once a day, after the marker `gc/last-run` (whose modification time is the last run),
and only when no other collection of the store runs. It changes nothing a build reads before the build's decisions, and
a failure fails no build: the next day's run tries again.
-/
public def dailyLocalCollection (root : FilePath) : BaseIO Unit := do
  let marker := root / "gc" / "last-run"
  let run : IO Unit := do
    unless (← (root / "cas").isDir) do return
    let now ← wallClockSecs
    if let .ok m ← marker.metadata.toBaseIO then
      if now - m.modified.sec < 86400 then return
    discard <| withCollectionLock root (wait := false) do
      if let .error e ← collect (localBackend root) now defaultUnreferencedFor then
        IO.eprintln s!"warning: the daily collection of the usage store {root} stopped: {e}"
      writeBinAtomic marker (toString now).toUTF8
  if let .error e ← run.toBaseIO then
    discard <| (IO.eprintln s!"warning: the daily collection of the usage store {root} failed: {e}").toBaseIO

end Lake.Usage
