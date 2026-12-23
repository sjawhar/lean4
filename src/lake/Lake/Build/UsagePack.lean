/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lean.Util.ModuleUsage.Basic
public import Lake.Util.RemoteRecord
import Std.Time.DateTime.Timestamp
import Init.System.Platform

/-!
# Packed usage-cutoff sidecars

With usage cutoff, a module has four records beside its `.olean`: the `.usage` and the `.resolved` that Lean writes
(`Lean.ModuleUsage.writeUsage`), the `.usekey` that Lake makes from the part of it the compile wrote
(`Lake.Module.acceptUsekey`), and the key's importer views, `.usekeyviews`, which the key names by their digest. Lake
keeps the four in one file, the module's pack `X.usepack` (`packOf`), so that a build with the cutoff on writes,
restores and links one file per module more than a build with it off, and no `.hash` file for it.

The pack is a header line, then the parts it holds in this order: the `.usekey`, the `.usekeyviews`, the `.usage`, the
`.resolved`. The header is ASCII: `lake-usepack 3 k=<entry> w=<entry> u=<entry> v=<entry>` and a newline, where `k`,
`w`, `u` and `v` name the `.usekey`, the `.usekeyviews`, the `.usage` and the `.resolved`. An entry is one of:

* `<size>:<digest>`: the pack holds the part. `<size>` is its length in bytes, `<digest>` the 32 hex digits of
  `Lean.ModuleUsage.Digest.ofBytes` of its bytes (the first 128 bits of their SHA-256).
* `<size>@<sha256>` (`w`, `u` and `v` only): the pack does not hold the part. It is the build service's blob with the
  64 hex digits `<sha256>` as its SHA-256 and `<size>` as its length (`Lake.RemoteExec.Digest`), which a reader fetches
  by that digest when it reads the record; its digest is the first 32 of those hex digits.
* `-`: the module has no such record.

The `.usekey` comes first, so that an importer, which reads only the keys of its imports, reads only the start of each
pack (`readPrefixStamped`). The specification is `doc/dev/usepack.md`.

The rest of Lake names a record by the path it had as a file of its own (`X.usekey`, `X.usekeyviews`, `X.usage`,
`X.resolved`): the sidecar path, from which `packOf` finds the pack and `Part.ofSidecar?` the part. `readSidecar` reads
a part from the pack if the pack exists, and otherwise the file at the sidecar path itself, the layout Lake wrote before
packs, so that a tree built then is read as it was. A pack that is not one of this format and version, whose size is
not the one its header records, whose part does not have the digest its header records, or which is larger than Lake
reads of a record file (`maxWhole`), is read as `invalid`, whichever record is asked for: the module's records are then
absent, so the cutoff never skips the module on them and its importers take it to have no usage record. A part the
pack does not hold is read as `remote`: the caller fetches it (`Lake.readSidecarBytes?`), and a part it cannot fetch is
absent.
-/

open System Lean

namespace Lake.UsagePack

/-- The extension of a module's pack. -/
public def ext : String := "usepack"

/-- The first word of a pack's header. -/
def magic : String := "lake-usepack"

/-- The pack format version, the second word of the header; a pack of another version is `invalid`. Version 1 held
every part it named; version 2 had no part for the key's importer views (`views`). -/
def version : Nat := 3

/-- No header is longer: the two words, a held `.usekey` and three parts the pack does not hold, each of at most 20 size
digits (325 bytes with its newline). -/
def maxHeader : Nat := 512

/-- A part of a pack: the record a module once kept in the file of that extension. -/
public inductive Part
  | usekey
  /-- The importer views of the `.usekey` (`.usekeyviews`, `doc/dev/usekey.md`), which the key names by its digest. -/
  | views
  | usage
  | resolved
  deriving BEq, Inhabited

/-- The length in characters of the fixed ASCII record suffix of `s` (`.usekey`, `.usekeyviews`, `.usage`,
`.resolved`), or zero if it has none. -/
def recordSuffixSize (s : String) : Nat :=
  if s.endsWith ".usekey" then 7 else
  if s.endsWith ".usekeyviews" then 12 else
  if s.endsWith ".usage" then 6 else
  if s.endsWith ".resolved" then 9 else 0

/-- The part named by the sidecar's extension (`.usekey`, `.usekeyviews`, `.usage`, `.resolved`), if any. -/
public def Part.ofSidecar? (sidecar : FilePath) : Option Part :=
  if !System.Platform.isWindows && recordSuffixSize sidecar.toString == 0 then none else
  match sidecar.extension with
  | some "usekey" => some .usekey
  | some "usekeyviews" => some .views
  | some "usage" => some .usage
  | some "resolved" => some .resolved
  | _ => none

/-- The path string with its record suffix replaced by `.usepack`, when this equals `FilePath.withExtension ext`.
Returns `none` on Windows, for a non-record filename, and for a direct child of the POSIX root. -/
def replaceRecordExt? (s : String) : Option String := do
  guard !System.Platform.isWindows
  let n := recordSuffixSize s
  guard (n != 0)
  let stem := s.dropEnd n
  guard (!stem.isEmpty && !stem.endsWith '/' && (!stem.startsWith '/' || (stem.drop 1).contains '/'))
  return stem.copy ++ ("." ++ ext)

/-- The pack path, exactly `sidecar.withExtension ext`. -/
public def packOf (sidecar : FilePath) : FilePath :=
  match replaceRecordExt? sidecar.toString with
  | some pack => ⟨pack⟩
  | none => sidecar.withExtension ext

/-- A part as a header records it: its size, its digest (32 hex digits), and, for a part the pack does not hold, the
SHA-256 (64 hex digits) of the build service's blob of its bytes. -/
structure Entry where
  size : Nat
  digest : String
  remote? : Option String := none

/-- The size a part takes in the pack: none for a part it does not hold. -/
def Entry.held (e : Entry) : Nat :=
  if e.remote?.isSome then 0 else e.size

/-- A pack's header. -/
structure Header where
  /-- The length of the header line, its newline included: where the first part starts. -/
  length : Nat
  usekey? : Option Entry
  views? : Option Entry
  usage? : Option Entry
  resolved? : Option Entry

/-- A record that a pack keeps: its bytes, held in the pack, or the build service's blob of its bytes. -/
public inductive PartData where
  | held (bytes : ByteArray)
  | remote (digest : RemoteExec.Digest)

/-- The bytes of a pack of the given parts. A `.usekey` is always held. -/
public def encode (usekey? : Option ByteArray) (views? usage? resolved? : Option PartData) : ByteArray :=
  let field (tag : String) (part? : Option PartData) : String :=
    match part? with
    | none => s!" {tag}=-"
    | some (.held b) => s!" {tag}={b.size}:{(ModuleUsage.Digest.ofBytes b).hex}"
    | some (.remote d) => s!" {tag}={d.size}@{d.hash}"
  let bytes (part? : Option PartData) : ByteArray :=
    match part? with
    | some (.held b) => b
    | _ => .empty
  let usekey? := usekey?.map PartData.held
  let line := s!"{magic} {version}" ++ field "k" usekey? ++ field "w" views? ++ field "u" usage? ++
    field "v" resolved? ++ "\n"
  line.toUTF8 ++ bytes usekey? ++ bytes views? ++ bytes usage? ++ bytes resolved?

/-- Writes the pack `pack` of the given parts as a new file renamed over it (`ModuleUsage.writeFileReplacing`), never
through the file at `pack`, which can be a read-only link to a cache entry. -/
public def write (pack : FilePath) (usekey? : Option ByteArray) (views? usage? resolved? : Option PartData) :
    IO Unit :=
  ModuleUsage.writeFileReplacing pack (encode usekey? views? usage? resolved?)

/-- The first word of the usage index's file for a compact record that the build service holds (`compactFileBytes`). -/
def compactRefMagic : String := "lake-compact-ref"

/--
The bytes of the file beside a usage-index entry for its compact usage record (`Lake.Cache.writeUsageIndex`): the
record's own bytes, or, for a record the build service holds (`PartData.remote`), the line
`lake-compact-ref 1 <sha256>/<size>` and a newline, which names it by the service's digest (`compactRef?`), so that a
lookup fetches it only when it reads it. A record's own bytes start with its format's magic, never with this line.
-/
public def compactFileBytes : PartData → ByteArray
  | .held bytes => bytes
  | .remote d => s!"{compactRefMagic} 1 {d}\n".toUTF8

/-- The pieces of `bytes` between the bytes `sep`, in order (empty pieces included). -/
def splitBytes (bytes : List UInt8) (sep : UInt8) : List (List UInt8) :=
  let (cur, done) := bytes.foldl (init := ([], [])) fun (cur, done) b =>
    if b == sep then ([], cur.reverse :: done) else (b :: cur, done)
  (cur.reverse :: done).reverse

/-- The build service's digest that the bytes of a compact record's file name (`compactFileBytes`), if they are such a
line, exactly: the line `compactFileBytes` writes for that digest, byte for byte. -/
public def compactRef? (bytes : ByteArray) : Option RemoteExec.Digest := do
  let n := bytes.size
  guard (n > 0 && bytes[n - 1]! == 10)
  let [m, v, d] := splitBytes (bytes.extract 0 (n - 1)).data.toList ' '.toUInt8 | none
  guard (m == compactRefMagic.toUTF8.data.toList && v == ['1'.toUInt8])
  let digest ← RemoteExec.Digest.ofString? (← String.fromUTF8? ⟨d.toArray⟩)
  guard ((compactFileBytes (.remote digest)).data == bytes.data)
  return digest

/-- The number that the decimal digits `ds` write, if they are one or more decimal digits. -/
def decimal? (ds : List UInt8) : Option Nat := do
  guard !ds.isEmpty
  ds.foldlM (init := 0) fun n d => do
    guard ('0'.toUInt8 ≤ d && d ≤ '9'.toUInt8)
    return 10 * n + (d - '0'.toUInt8).toNat

/-- Whether `d` is `n` lowercase hex digits. -/
def lowerHex (d : List UInt8) (n : Nat) : Bool :=
  d.length == n && d.all fun b => ('0'.toUInt8 ≤ b && b ≤ '9'.toUInt8) || ('a'.toUInt8 ≤ b && b ≤ 'f'.toUInt8)

/-- The entry `<tag>=<size>:<digest>`, `<tag>=<size>@<sha256>` (with `remote`) or `<tag>=-` (`none`), or nothing if
`w` is none of these. -/
def parseEntry? (tag : UInt8) (w : List UInt8) (remote : Bool) : Option (Option Entry) := do
  let t :: e :: rest := w | none
  guard (t == tag && e == '='.toUInt8)
  if rest == ['-'.toUInt8] then return none
  if let [n, d] := splitBytes rest ':'.toUInt8 then
    let size ← decimal? n
    guard (lowerHex d 32)
    return some {size, digest := ← String.fromUTF8? ⟨d.toArray⟩}
  guard remote
  let [n, d] := splitBytes rest '@'.toUInt8 | none
  let size ← decimal? n
  guard (lowerHex d 64)
  let sha ← String.fromUTF8? ⟨d.toArray⟩
  return some {size, digest := (sha.take 32).copy, remote? := some sha}

/-- The header at the start of `bytes`, if they begin with a whole header line of this format and version. -/
def Header.parse? (bytes : ByteArray) : Option Header := do
  let limit := min bytes.size maxHeader
  let nl ← (List.range limit).find? (bytes[·]! == 10)
  let [m, v, k, w, u, r] := splitBytes (bytes.extract 0 nl).data.toList ' '.toUInt8 | none
  guard (m == magic.toUTF8.data.toList && v == (toString version).toUTF8.data.toList)
  let usekey? ← parseEntry? 'k'.toUInt8 k (remote := false)
  let views? ← parseEntry? 'w'.toUInt8 w (remote := true)
  let usage? ← parseEntry? 'u'.toUInt8 u (remote := true)
  let resolved? ← parseEntry? 'v'.toUInt8 r (remote := true)
  return {length := nl + 1, usekey?, views?, usage?, resolved?}

/-- The size of the pack the header describes. -/
def Header.total (h : Header) : Nat :=
  h.length + (h.usekey?.map (·.held)).getD 0 + (h.views?.map (·.held)).getD 0 + (h.usage?.map (·.held)).getD 0 +
    (h.resolved?.map (·.held)).getD 0

/-- Where part `p` starts in the pack (where it would start, for a part the pack does not hold), with its entry, if the
header names it. -/
def Header.span? (h : Header) (p : Part) : Option (Nat × Entry) :=
  let k := (h.usekey?.map (·.held)).getD 0
  let w := (h.views?.map (·.held)).getD 0
  let u := (h.usage?.map (·.held)).getD 0
  match p with
  | .usekey => h.usekey?.map (h.length, ·)
  | .views => h.views?.map (h.length + k, ·)
  | .usage => h.usage?.map (h.length + k + w, ·)
  | .resolved => h.resolved?.map (h.length + k + w + u, ·)

/-- What a read of one record found (`readSidecar`). -/
public inductive Read
  /-- The record's bytes, their digest (`Lean.ModuleUsage.Digest.ofBytes`), and the stamp of the file they were read
  from if it stands for them. -/
  | found (bytes : ByteArray) (digest : ModuleUsage.Digest) (stamp? : Option ModuleUsage.FileStamp)
  /-- The pack does not hold the record: it is the build service's blob `digest`, which the caller fetches to read it.
  The stamp is the pack's, if it stands for the pack's bytes, which name the blob. -/
  | remote (digest : RemoteExec.Digest) (stamp? : Option ModuleUsage.FileStamp)
  /-- Neither a pack nor a file of the record's own exists, or the pack does not hold the record. -/
  | absent
  /-- The pack exists and is not one this Lake can read, for the reason given. -/
  | invalid (pack : FilePath) (reason : String)

/--
The largest pack Lake reads: the bound of `Lean.ModuleUsage.readFileStamped`, which reads a pack whole and refuses a
larger file (`max_stamped_read`, `src/library/usage_digest.cpp`), so that a damaged record cannot make Lake allocate
without bound. The `.usage` of a module whose closure has about 4,900 workspace modules is about 3 MB.
-/
public def maxWhole : Nat := 256 * 1024 * 1024

/-- What a read finds of a pack larger than `maxWhole`. -/
def tooLarge (pack : FilePath) : Read :=
  .invalid pack s!"it is larger than the {maxWhole} bytes that Lake reads of a record file"

/--
Whether `e` is the refusal of `Lean.ModuleUsage.readFileStamped` to read a file larger than its bound: the error
that `too_large_error` of `src/library/usage_digest.cpp` makes, and no other (an error of the file system is never
taken for it). The text names Lean's bound, which `maxWhole` restates by value: if the two ever differ, a refusal is
not taken for this one and fails the build, which is seen, where a pack read by one bound and refused by the other
would not be.
-/
def refusedAsTooLarge : IO.Error → Bool
  | .userError msg => msg == s!"larger than {maxWhole} bytes"
  | _ => false

/--
Part `p` of the pack whose first bytes are `bytes`, if they reach that far, for a pack of `size` bytes: `absent` if
the header names no `p`, `remote` if the pack does not hold it, `invalid` if the pack is larger than `maxWhole`, if the
bytes are not a pack of this format and size, or if the part does not have the digest the header records. The stamp
`stamp?` goes with the part's bytes, or with the digest that names them. Every read of a pack decides through this
function, whether it read the start of the pack or all of it.
-/
public def partOf (pack : FilePath) (bytes : ByteArray) (size : Nat) (p : Part)
    (stamp? : Option ModuleUsage.FileStamp) : Read := Id.run do
  if size > maxWhole then return tooLarge pack
  let some h := Header.parse? bytes | return .invalid pack "not a pack of this format"
  unless h.total == size do return .invalid pack s!"its header records {h.total} bytes, the file has {size}"
  let some (start, e) := h.span? p | return .absent
  if let some sha := e.remote? then return .remote {hash := sha, size := e.size} stamp?
  unless start + e.size ≤ bytes.size do return .invalid pack "it ends before its part"
  let part := bytes.extract start (start + e.size)
  let digest := ModuleUsage.Digest.ofBytes part
  unless digest.hex == e.digest do return .invalid pack "a part does not have the digest its header records"
  return .found part digest stamp?

/-- Up to `n` more bytes read from `h` after `acc`, fewer only at the file's end. -/
partial def readUpTo (h : IO.FS.Handle) (n : Nat) (acc : ByteArray := .empty) : IO ByteArray := do
  if acc.size ≥ n then return acc
  let chunk ← h.read (n - acc.size).toUSize
  if chunk.isEmpty then return acc
  readUpTo h n (acc ++ chunk)

/-- How long before a read began the status-change time of the file read must lie for the stamp taken around the read
to stand for its bytes: the general bound of `Lean.ModuleUsage.stampSettled`, which holds on every file system. -/
def settleNs : Int := 2000000000

/--
The first bytes of the pack at `pack`, its header and its `.usekey`, with the pack's size and with its stamp if that
stands for the bytes: the stamp is the same before the read and after it, and its status-change time lay more than
`settleNs` before the read began (as `Lean.ModuleUsage.readFileStamped` judges a whole read, by the bound it uses on a
file system whose clock it cannot read). The stamps are the path's, taken around an open of it, not the opened
file's: they stand for the bytes where the file at the path is only replaced by a rename over it (as Lake and Lean
write records), which gives it a new status-change time; a switch of the path to another file and back between the
two stats, such as of a symlinked parent directory, is not seen. The size is the stamp's from before the read (a stat
it takes anyway; only where no stamp can be read, as on Windows, the file's metadata). The `.usekey` is read only if
it ends within that size and the pack is no larger than `maxWhole`: otherwise the header does not describe a pack
Lake reads, nothing past the first bytes is read, so no length a header claims is ever allocated that the pack's size
and `maxWhole` do not bound, and `readSidecar` reads the pack as `invalid`. Throws if the pack cannot be opened or
read (`noFileOrDirectory` if it does not exist).
-/
def readPrefixStamped (pack : FilePath) : IO (ByteArray × Nat × Option ModuleUsage.FileStamp) := do
  let start := (← Std.Time.Timestamp.now).toNanosecondsSinceUnixEpoch.val
  let before? ← ModuleUsage.fileStamp pack
  let h ← IO.FS.Handle.mk pack .read
  let size ← match before? with
    | some s => pure s.size.toNat
    | none => pure (← pack.metadata).byteSize.toNat
  let head ← readUpTo h maxHeader
  let want := match Header.parse? head with
    | some hdr => hdr.length + (hdr.usekey?.map (·.size)).getD 0
    | none => 0
  let bytes ← if want ≤ head.size || want > size || size > maxWhole then pure head else readUpTo h want head
  let after? ← ModuleUsage.fileStamp pack
  let stamp? := before?.filter fun s =>
    after? == some s && start - (s.ctimeSec.toNat * 1000000000 + s.ctimeNsec.toNat : Int) > settleNs
  return (bytes, size, stamp?)

/--
Reads the record that the sidecar path `sidecar` names (`Part.ofSidecar?`): from its pack (`packOf`) if that exists,
otherwise from the file at `sidecar`, the layout before packs. A `.usekey` is read with the start of its pack only
(`readPrefixStamped`), the other parts with the whole pack (`Lean.ModuleUsage.readFileStamped`). A pack larger than
`maxWhole` is `invalid` for every part, as any other pack this Lake cannot read: by its size (`partOf`: the key read
has the file's size, a whole read the size of what it read), or because the whole read refused it for its size
(`refusedAsTooLarge`: that error alone, with no second look at the path). Throws if a file exists but cannot be read
for any other reason.
-/
public def readSidecar (sidecar : FilePath) : IO Read := do
  let pack := packOf sidecar
  let some p := Part.ofSidecar? sidecar | return ← own
  let read? : Except IO.Error Read ← if p == .usekey then
      (do let (bytes, size, stamp?) ← readPrefixStamped pack; return partOf pack bytes size p stamp?).toBaseIO
    else
      (do let (bytes, stamp?) ← ModuleUsage.readFileStamped pack; return partOf pack bytes bytes.size p stamp?).toBaseIO
  match read? with
  | .ok r => return r
  | .error (.noFileOrDirectory ..) => own
  | .error e => if refusedAsTooLarge e then return tooLarge pack else throw e
where
  own : IO Read := do
    match (← (ModuleUsage.readFileStamped sidecar).toBaseIO) with
    | .ok (bytes, stamp?) => return .found bytes (ModuleUsage.Digest.ofBytes bytes) stamp?
    | .error (.noFileOrDirectory ..) => return .absent
    | .error e => throw e

/-- The bytes of the record `sidecar` names (`readSidecar`), or `none` if it is absent, its pack is invalid, or its pack
does not hold it (`Read.remote`: a reader in a job fetches it, `Lake.readSidecarBytes?`). -/
public def readSidecarBytes? (sidecar : FilePath) : IO (Option ByteArray) := do
  match (← readSidecar sidecar) with
  | .found bytes .. => return some bytes
  | _ => return none

/-- The file that `readSidecar sidecar` reads: the pack, if it exists, else the file at `sidecar`. -/
public def sidecarFile (sidecar : FilePath) : IO FilePath := do
  let pack := packOf sidecar
  return if (Part.ofSidecar? sidecar).isSome && (← pack.pathExists) then pack else sidecar

/-- The pack of the record named by `path`, or `none` for a non-record path. -/
public def recordPack? (path : FilePath) : Option FilePath :=
  if (Part.ofSidecar? path).isSome then some (packOf path) else none

/-- The pack's stamp when `pack?` names a pack with a stamp; otherwise the stamp of `path` itself. -/
public def stampVia (path : FilePath) (pack? : Option FilePath) : IO (Option ModuleUsage.FileStamp) := do
  if let some pack := pack? then
    if let some s ← ModuleUsage.fileStamp pack then return some s
  ModuleUsage.fileStamp path

/-- The stamp of the file that `readSidecar sidecar` reads: its pack when it has a stamp, otherwise the sidecar. -/
public def sidecarStamp (sidecar : FilePath) : IO (Option ModuleUsage.FileStamp) :=
  stampVia sidecar (recordPack? sidecar)

/--
`sidecarStamp` of the `.usekey` record path `usekey`, but `none` when its pack holds no `.usekey` or is not a pack of
this format: a module whose compile made no key had no `.usekey` file before packs either, and a reader that compares
the times of keys (in the trees that have it, `Lake.changedDirectImport?`) reads such a module's records instead.
-/
public def usekeyStamp (usekey : FilePath) : IO (Option ModuleUsage.FileStamp) := do
  let pack := packOf usekey
  match (← (do readUpTo (← IO.FS.Handle.mk pack .read) maxHeader : IO ByteArray).toBaseIO) with
  | .ok head =>
    let some hdr := Header.parse? head | return none
    if hdr.usekey?.isNone then return none
    ModuleUsage.fileStamp pack
  | .error (.noFileOrDirectory ..) => ModuleUsage.fileStamp usekey
  | .error _ => return none

end Lake.UsagePack
