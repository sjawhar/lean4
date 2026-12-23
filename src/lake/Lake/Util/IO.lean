/-
Copyright (c) 2021 Mac Malone. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Authors: Mac Malone
-/
module

prelude
public import Init.System.IO
import Init.Data.ToString.Macro
import Std.Time.DateTime.Timestamp
public import Std.Sync.Mutex
public import Lean.Data.Json
public import Std.Data.HashMap
public import Std.Data.HashSet
import Lake.Util.Sha256
import Init.Data.String.Search
import Init.Data.String.TakeDrop
import Init.Data.String.Legacy
import Init.Data.String.Pattern.String
import Init.While
import Init.Data.Range
public import Init.Data.Array.Subarray
import Init.Data.Slice.Array.Iterator

open System

set_option doc.verso true

namespace Lake

/-- A status-change or modification time in nanoseconds. -/
public def timeNs (t : IO.FS.SystemTime) : Nat :=
  t.sec.toNat * 1000000000 + t.nsec.toNat

/-! # Check-only mode

The background check of a resident Lake process runs the function of each kept key with Lake's
checks, and each site that would write a file, spawn a process or call a cache or the build service
does nothing in this mode.
-/

/--
Whether check-only mode is on. It is a global flag, not a field of the build context, because the
sites include plain {lean}`IO` functions that read no context, and because no build runs while the
background check runs. A regular {lit}`initialize`, not {lit}`builtin_initialize`: scripts that import these
helpers and run in the interpreter ({lit}`lean --run`) run only regular initializers, and an interpreted
read of a {lit}`builtin_initialize` reference of Lake fails there.
-/
public initialize checkOnly : IO.Ref Bool ← IO.mkRef false

@[inline] public def getCheckOnly : BaseIO Bool :=
  checkOnly.get

/-! # The carry of the link record

A tree's link record (in the Lake cache's {lit}`links/`) names each hard link that Lake made, so that a resident Lake
process counts those links as Lake's own.

The check of a build's own tree's stamp lines ({lit}`<key>.dirs.jsonl` in the Lake cache's {lit}`links/`, which the
link record's flush in {lit}`Build/Run.lean` writes). Each act that can change a name in a directory under a package's
build directory or the Lake cache calls {lit}`linkCarryCheck` right before its change: the first such act of a build
runs the check, and each other waits until it has ended. The flush keeps the {lit}`k` of each directory that the
check found as its latest stamp line gives it. A build that makes no such act runs no check.
-/

namespace LinkRecord

/-- The records' directory of the Lake cache at {lit}`cacheDir`. -/
public def recordDir (cacheDir : FilePath) : FilePath :=
  cacheDir / "links"

/-- The key of the tree whose root is {lit}`root` (the first 32 hexadecimal digits of the SHA-256 of its real path),
with that real path. -/
public def treeKey (root : FilePath) : IO (String × FilePath) := do
  let real ← IO.FS.realPath root
  return (((sha256Bytes real.toString.toUTF8).hex.take 32).toString, real)

public def natOf (j : Lean.Json) (k : String) : Option Nat :=
  (j.getObjValAs? Nat k).toOption

public def strOf (j : Lean.Json) (k : String) : Option String :=
  (j.getObjValAs? String k).toOption

/-- The lines of {lit}`text` that are not empty. -/
public def textLines (text : String) : Array String :=
  (text.splitOn "\n").foldl (fun (ls : Array String) l => if l.isEmpty then ls else ls.push l) #[]

/-- The header of a file's lines, where it is the link record's ({lit}`v` 1). -/
public def headerOf (ls : Array String) : Option Lean.Json :=
  ls[0]?.bind (Lean.Json.parse · |>.toOption) |>.filter (natOf · "v" == some 1)

/- The record's lines as `Json.compress` writes them (`nameLine`, `stampLine`: keys in order, numbers with no sign,
fraction or leading `0`, strings with no escape) are read here without `Json.parse`, and give the values that it
gives; any other line goes to `Json.parse`. -/

/-- The index after the bytes {lit}`lit` where {lit}`bs` holds them from {lit}`i`. -/
public def litAt (bs : ByteArray) (i : Nat) (lit : ByteArray) : Option Nat := Id.run do
  if i + lit.size > bs.size then return none
  for k in [0:lit.size] do
    if bs.get! (i + k) != lit.get! k then return none
  return some (i + lit.size)

/-- The natural number that the decimal digits of {lit}`bs` from {lit}`i` write, and the index after them; none where
there is no digit or a leading {lit}`0`. -/
public def natAt (bs : ByteArray) (i : Nat) : Option (Nat × Nat) := Id.run do
  let mut j := i
  let mut n := 0
  while j < bs.size do
    let b := bs.get! j
    unless 48 ≤ b && b ≤ 57 do break
    n := n * 10 + (b - 48).toNat
    j := j + 1
  if j == i || (j > i + 1 && bs.get! i == 48) then return none
  return some (n, j)

/-- The string whose content starts at {lit}`i` in {lit}`bs`, with no escape or control character, and the index
after its closing quote. -/
public def strAt (bs : ByteArray) (i : Nat) : Option (String × Nat) := Id.run do
  let mut j := i
  while j < bs.size do
    let b := bs.get! j
    if b == 34 then break
    if b == 92 || b < 32 then return none
    j := j + 1
  if j ≥ bs.size then return none
  return (String.fromUTF8? (bs.extract i j)).map (·, j + 1)

def stampLits : Array ByteArray :=
  #["{\"c\":", ",\"d\":", ",\"dir\":\"", ",\"f\":", ",\"i\":", ",\"k\":", "}"].map String.toUTF8

/-- A stamp line's {lit}`dir`, {lit}`d`, {lit}`i`, {lit}`c`, {lit}`f` and {lit}`k`, where the bytes of {lit}`bs` from
{lit}`lo` to {lit}`hi` are such a line as the flush writes it. -/
public def stampFields? (bs : ByteArray) (lo hi : Nat) : Option (String × Nat × Nat × Nat × Nat × Nat) := do
  let i ← litAt bs lo stampLits[0]!
  let (c, i) ← natAt bs i
  let i ← litAt bs i stampLits[1]!
  let (d, i) ← natAt bs i
  let i ← litAt bs i stampLits[2]!
  let (dir, i) ← strAt bs i
  let i ← litAt bs i stampLits[3]!
  let (f, i) ← natAt bs i
  let i ← litAt bs i stampLits[4]!
  let (ino, i) ← natAt bs i
  let i ← litAt bs i stampLits[5]!
  let (k, i) ← natAt bs i
  let i ← litAt bs i stampLits[6]!
  if i != hi then none
  return (dir, d, ino, c, f, k)

/-- A stamp line's fields, read as {lit}`stampFields?` reads them, else by {lit}`Json.parse`. -/
public def stampOf? (l : String) : Option (String × Nat × Nat × Nat × Nat × Nat) := Id.run do
  let bs := l.toUTF8
  if let some x := stampFields? bs 0 bs.size then return some x
  let some j := (Lean.Json.parse l).toOption | return none
  let some dir := strOf j "dir" | return none
  let (some d, some i, some c, some f, some k) :=
    (natOf j "d", natOf j "i", natOf j "c", natOf j "f", natOf j "k") | return none
  return some (dir, d, i, c, f, k)

/-- A stamp line as read. -/
public structure Stamp where
  d : Nat
  i : Nat
  c : Nat
  f : Nat
  k : Nat
  deriving Inhabited

/-- Each directory's latest stamp line (the largest {lit}`f`; of two, the later) among the lines {lit}`ls`. -/
public def latestOf (ls : Subarray String) : Std.HashMap String Stamp := Id.run do
  let mut latest : Std.HashMap String Stamp := {}
  for l in ls do
    let some (dir, d, i, c, f, k) := stampOf? l | continue
    if (latest[dir]?).all (·.f ≤ f) then latest := latest.insert dir {d, i, c, f, k}
  return latest

/-- The carry's check: each directory of the tree's own {lit}`.dirs.jsonl` whose latest stamp line the check found as
the directory is (device, inode, status-change time), with that line's {lit}`f` and {lit}`k`, and the directories
whose latest line the check found changed. -/
public structure Carry where
  held : Std.HashMap String (Nat × Nat) := {}
  changed : Std.HashSet String := {}
  /-- The check's time, in nanoseconds. -/
  ns : Nat := 0
  /-- The act that ran the check (the {lit}`trigger` that it gave {lit}`linkCarryCheck`). -/
  trigger : String := ""
  deriving Inhabited

/-- What a build's flush did. -/
public structure Flush where
  /-- Whether the build's check ran. -/
  check : Bool := false
  /-- The act that ran it. -/
  trigger? : Option String := none
  /-- The check's time (the watch log's {lit}`carryNs`). -/
  carryNs : Nat := 0
  /-- The count of names that the flush took. -/
  names : Nat := 0
  error? : Option String := none
  deriving Inhabited

/-- The carry of the build that runs: its tree (its Lake cache directory and root), which {lit}`beginLinkBuild` sets,
the check once it ran, and what the last flush did. -/
public structure CarryState where
  tree? : Option (FilePath × FilePath) := none
  carry? : Option Carry := none
  lastFlush : Flush := {}
  deriving Inhabited

end LinkRecord

open LinkRecord in
-- Whether this build's check of the link record ran: read before the lock of `linkCarryState`
public builtin_initialize linkCarryDone : IO.Ref Bool ← IO.mkRef false

open LinkRecord in
-- The carry of the build that runs (`LinkRecord.CarryState`)
public builtin_initialize linkCarryState : Std.Mutex CarryState ← Std.Mutex.new {}

namespace LinkRecord

/-- Sets the tree of the build that starts, whose check has not run. -/
public def beginLinkBuild (cacheDir root : FilePath) : BaseIO Unit := do
  linkCarryState.atomically (modify fun s => {s with tree? := some (cacheDir, root), carry? := none})
  linkCarryDone.set false

def carryCheck (cacheDir root : FilePath) : BaseIO Carry := do
  let t0 ← IO.monoNanosNow
  let done (c : Carry) : BaseIO Carry := do return {c with ns := (← IO.monoNanosNow) - t0}
  let .ok (key, _) ← (treeKey root).toBaseIO | done {}
  let .ok text ← (IO.FS.readFile (recordDir cacheDir / s!"{key}.dirs.jsonl")).toBaseIO | done {}
  let ls := textLines text
  if (headerOf ls).isNone then
    return (← done {})
  let mut held : Std.HashMap String (Nat × Nat) := {}
  let mut changed : Std.HashSet String := {}
  for (dir, s) in latestOf ls[1:] do
    match ← (FilePath.mk dir).symlinkMetadata.toBaseIO with
    | .ok md =>
      if md.device.toNat == s.d && md.inode.toNat == s.i && timeNs md.statusChanged == s.c then
        held := held.insert dir (s.f, s.k)
      else changed := changed.insert dir
    | .error _ => changed := changed.insert dir
  done {held, changed}

end LinkRecord

open LinkRecord in
/--
The check of the link record of the build's tree ("the carry"), which each act that can change a name in a directory
under a package's build directory or the Lake cache calls right before its first change of a name, {lit}`trigger`
naming the act: the build's first call reads the tree's own stamp lines once and {lit}`lstat`s each stamped directory,
a call while it runs waits for its end, and each later call returns at once. A call outside a build stores an empty
carry, which the next build's start resets.
-/
public def linkCarryCheck (trigger : String) : BaseIO Unit := do
  if ← getCheckOnly then return
  if ← linkCarryDone.get then return
  linkCarryState.atomically do
    let s ← get
    if s.carry?.isSome then return
    let mut c : Carry := {}
    if let some (cacheDir, root) := s.tree? then
      c ← carryCheck cacheDir root
    set {s with carry? := some {c with trigger}}
  linkCarryDone.set true

/-- Creates any missing parent directories of {lean}`path`. -/
public def createParentDirs (path : FilePath) : IO Unit := do
  if ← getCheckOnly then return
  if let some dir := path.parent then IO.FS.createDirAll dir

/--
Remove the file at {lean}`path` if it exists. A removal waits on the link record's check ({lit}`linkCarryCheck`);
where no file has the name, nothing changes and no check runs.
-/
public def removeFileIfExists (path : FilePath) : IO Unit := do
  if ← getCheckOnly then return
  if (← path.symlinkMetadata.toBaseIO) matches .error (.noFileOrDirectory ..) then return
  linkCarryCheck "removeFileIfExists"
  try IO.FS.removeFile path catch
    | .noFileOrDirectory .. => pure ()
    | e => throw e

/-- Counts the temporary names returned in this process, so that each is new. -/
builtin_initialize tmpPathCount : IO.Ref Nat ← IO.mkRef 0

/--
Returns a new suffix for a temporary file, {lit}`.<pid>.<n>.<random>.tmp`, where {lit}`<n>` counts
the suffixes that this process returned, and {lit}`<random>` is 64 random bits in hexadecimal.
Appended to a path, it names a temporary file next to it (see {lit}`uniqueTmpPath`). No other call
in this process returns the same suffix. A call in another process returns it only by chance, also
in one with the same process ID (e.g., in another container that shares the directory, or on
another host). A caller that must not use another process's file creates the file with
{lean}`IO.FS.Mode.writeNew`.
-/
public def uniqueTmpSuffix : IO String := do
  let n ← tmpPathCount.modifyGet fun n => (n, n + 1)
  let r := (← IO.getRandomBytes 8).foldl (init := 0) fun r b => r * 256 + b.toNat
  return s!".{← IO.Process.getPID}.{n}.{String.ofList (Nat.toDigits 16 r)}.tmp"

/--
Returns a new temporary path next to {lean}`path`, {lit}`<path>.<pid>.<n>.<random>.tmp`: the path
followed by {lean}`uniqueTmpSuffix`, with the same uniqueness.
-/
public def uniqueTmpPath (path : FilePath) : IO FilePath :=
  return path.toString ++ (← uniqueTmpSuffix)

/-- Writes {lean}`content` to a new temporary file next to {lean}`path`, then releases its handle. -/
partial def writeBinFileToNewTmp (path : FilePath) (content : ByteArray) : IO FilePath := do
  if ← getCheckOnly then throw <| IO.userError "check-only mode cannot create a temporary file"
  let tmp ← uniqueTmpPath path
  let h ← try IO.FS.Handle.mk tmp .writeNew catch
    | .alreadyExists .. => return ← writeBinFileToNewTmp path content
    | e => throw e
  try
    h.write content
    h.flush
  catch e =>
    removeFileIfExists tmp
    throw e
  return tmp

/--
Writes {lean}`content` to a new temporary file next to {lean}`path` and hard-links that to
{lean}`path`, unless a file already has the name. If the hard link fails for another reason than
an existing file, renames the temporary file to {lean}`path` if {lean}`renameIfNoLink` is set, and
otherwise returns the link's error. Removes the temporary file on every path.
-/
def publishNewFile (path : FilePath) (content : ByteArray) (renameIfNoLink : Bool) :
    IO (Except IO.Error Unit) := do
  if ← getCheckOnly then return .error <| IO.userError "check-only mode cannot publish a file"
  if (← path.pathExists) then return .ok ()
  let tmp ← writeBinFileToNewTmp path content
  -- `tmp` is this call's own file, so it removes it on every path
  try
    match (← (IO.FS.hardLink tmp path).toBaseIO) with
    | .ok _ | .error (.alreadyExists ..) => return .ok () -- or another process created `path` first
    | .error e =>
      unless renameIfNoLink do return .error e
      IO.FS.rename tmp path
      return .ok ()
  finally
    discard <| (removeFileIfExists tmp).toBaseIO

/--
Writes the bytes of {lean}`content` to the new file {lean}`path`, unless a file already has that
name. Returns {lean}`Except.ok` if a file has the name afterwards (this call's, or one that had
it, which it keeps), or the error of the hard link if that failed for another reason than an
existing file; then this call wrote nothing.

The name never holds part of {lean}`content`. The bytes go to a new temporary file next to
{lean}`path` (see {lean}`uniqueTmpPath`), which is then hard-linked to {lean}`path` and removed. A
hard link publishes a whole file, and never replaces one, so the first of two concurrent writers
wins. A write that fails (e.g., on a full disk) leaves no file; one that stops part way (e.g., when
the process is killed) leaves only the temporary file.

Where the hard link fails (e.g., the file system cannot hard-link), nothing else publishes a whole
file without replacing one: a file created under the name holds part of the bytes until the write
ends, and keeps that part if the write fails or stops. So the call then writes nothing.

The bytes are flushed to the operating system, not synced to the disk: after a power loss, the
name can hold a file whose data the disk did not keep.
-/
public def writeBinFileIfNew (path : FilePath) (content : ByteArray) : IO (Except IO.Error Unit) :=
  publishNewFile path content (renameIfNoLink := false)

/--
Writes the UTF-8 encoded string {lean}`content` to the new file {lean}`path`, unless a file already
has that name, as {lean}`writeBinFileIfNew` writes bytes: the name never holds part of
{lean}`content`. Where the hard link fails for another reason than an existing file (e.g., the file
system cannot hard-link), this renames the temporary file to {lean}`path`, which still publishes a
whole file, but replaces a file that another writer put under the name in the meantime. So it suits
whole files that are equivalent for one name, such as Lake's input-to-output mappings: a reader gets
one of them, whole.
-/
public def writeFileIfNew (path : FilePath) (content : String) : IO Unit :=
  discard <| publishNewFile path content.toUTF8 (renameIfNoLink := true)

/--
Writes the bytes of {lean}`content` to {lean}`path`, replacing a file that has the name. The bytes
go to a new temporary file next to {lean}`path`, which is then renamed to it, so the name holds
either its old file or all of {lean}`content`, and needs no hard link.
-/
public def writeBinFileReplacing (path : FilePath) (content : ByteArray) : IO Unit := do
  if ← getCheckOnly then return
  let tmp ← writeBinFileToNewTmp path content
  try
    IO.FS.rename tmp path
  finally
    discard <| (removeFileIfExists tmp).toBaseIO

/-- The wall-clock time, in whole seconds since the Unix epoch (e.g., for the `at` of a status file). -/
public def wallClockSecs : IO Int := do
  return Std.Time.Internal.UnitVal.val (α := 1) (← Std.Time.Timestamp.now).toSecondsSinceUnixEpoch

/--
Waits until {lean}`task` has finished or the monotonic clock reaches {lean}`deadline` (in
milliseconds), looking every 20 ms. Returns whether the task finished.
-/
public partial def waitUntil (task : Task α) (deadline : Nat) : BaseIO Bool := do
  if ← IO.hasFinished task then
    return true
  if (← IO.monoMsNow) ≥ deadline then
    return false
  IO.sleep 20
  waitUntil task deadline

/--
Writes {lean}`content` to the file {lean}`path` (created, or truncated) and flushes it before
returning, so that a failed write is reported here. {lean}`IO.FS.writeFile` leaves the content, or
its last part, in the stream's buffer, and the handle's finalizer ignores the error of that
buffer's write when it closes the file (e.g., on a full disk): a caller that then renames the
file would publish part of it.

The bytes are flushed to the operating system, not synced to the disk, and an error that only
closing the file would report is not seen: after a power loss, the file can hold less than
{lean}`content`.
-/
public def writeFileFlushed (path : FilePath) (content : String) : IO Unit := do
  let h ← IO.FS.Handle.mk path .write
  h.putStr content
  h.flush

/--
Writes the bytes {lean}`content` to the file {lean}`path` as {lean}`writeFileFlushed` writes a
string: it flushes them before returning, so that a failed write is reported here and not
discarded by the handle's finalizer. The bytes are flushed to the operating system, not synced to
the disk.
-/
public def writeBinFileFlushed (path : FilePath) (content : ByteArray) : IO Unit := do
  if ← getCheckOnly then throw <| IO.userError "check-only mode cannot write a file"
  let h ← IO.FS.Handle.mk path .write
  h.write content
  h.flush

/--
Replaces the contents of {lean}`path` with {lean}`content`: writes a temporary file next to it
(see {lean}`uniqueTmpPath`) and renames it into place, so that a reader sees either the old or
the new contents, never a part. The temporary file is flushed to the operating system, not
synced, before the rename (see {lean}`writeFileFlushed`), so a write that fails is reported and
renames nothing.
-/
public def writeFileAtomic (path : FilePath) (content : String) : IO Unit := do
  createParentDirs path
  let tmp ← uniqueTmpPath path
  try
    writeFileFlushed tmp content
    IO.FS.rename tmp path
  finally
    discard <| (removeFileIfExists tmp).toBaseIO

/--
Remove a directory and all its contents.
Like {lean}`IO.FS.removeDirAll`, but does not fail if {lean}`path` does not exist
or if a file is first deleted by a racing process. The removal of the directory waits on the link record's check
({lit}`linkCarryCheck`), as each removal of a file in it does.
-/
public partial def removeDirAllIfExists (path : FilePath) : IO Unit := do
  if ← getCheckOnly then return
  let ents ← try path.readDir catch
    | .noFileOrDirectory .. => return -- path did not exist or something else was faster
    | e => throw e
  for ent in ents do
    -- Do not follow symlinks
    let mdata ← try ent.path.symlinkMetadata catch
      | .noFileOrDirectory .. => continue -- something else was faster
      | e => throw e
    if mdata.type == .dir then
      removeDirAllIfExists ent.path
    else
      removeFileIfExists ent.path
  linkCarryCheck "removeDirAllIfExists"
  try IO.FS.removeDir path catch
    | .noFileOrDirectory .. => return -- something else was faster
    | e => throw e

/--
Copy a file from {lean}`src` to {lean}`dst`, reporting a write of {lean}`dst` that fails: the bytes
are flushed to the operating system, not synced (see {lean}`writeBinFileFlushed`).
-/
public def copyFile (src dst : FilePath) : IO Unit := do
  if ← getCheckOnly then return
  let contents ← IO.FS.readBinFile src
  writeBinFileFlushed dst contents

/-- Copy a directory and all its contents from {lean}`src` to {lean}`dst`. -/
public partial def copyDirAll (src dst : FilePath) : IO Unit := do
  if ← getCheckOnly then return
  IO.FS.createDirAll dst
  let ents ← src.readDir
  for ent in ents do
    let srcPath := src / ent.fileName
    let dstPath := dst / ent.fileName
    if (← srcPath.isDir) then
      copyDirAll srcPath dstPath
    else
      copyFile srcPath dstPath

/-- Returns the normalized real path of a file if it exists. Otherwise, returns {lean}`""`. -/
public def resolvePath (path : FilePath) : BaseIO FilePath := do
  match (← (IO.FS.realPath path).toBaseIO) with
  | .ok path =>
    -- Real path does not guarantee the file exists on Windows
    if (← path.pathExists) then
      return path.normalize
    else
      return ""
  | _ =>
    return ""

/-- Returns the normalized real path of a file if and only if it exists. -/
@[inline] public def resolvePath? (path : FilePath) : BaseIO (Option FilePath) := do
  let path ← resolvePath path
  return if path.toString.isEmpty then none else some path

/-- One name that a hard link of Lake made, as the link record holds it: its absolute path, the file's device and inode,
the device and inode of the name's directory, and the file's status-change time in nanoseconds, read once the operation
that the link is part of ended. -/
public structure LinkName where
  path : FilePath
  dev : UInt64
  ino : UInt64
  pdev : UInt64
  pino : UInt64
  ctime : Nat

/-- The names that this process's hard links made since the last flush of its tree's record. -/
builtin_initialize linkNames : Std.Mutex (List LinkName) ← Std.Mutex.new []

/-- A hard link that {lit}`hardLinkRecorded` made, from {lit}`orig` at {lit}`link`. -/
public structure LinkMade where
  orig : FilePath
  link : FilePath

/-- The one way that Lake makes a hard link: {lean}`IO.FS.hardLink orig link`, which throws as that does, after the
link record's check ({lit}`linkCarryCheck`). Where the link is made, the caller puts the new name into the
record with `LinkMade.record` once the operation that the link is part of (a rename into place, a mode change) ends;
an existing name or an error records nothing. -/
public def hardLinkRecorded (orig link : FilePath) : IO LinkMade := do
  if ← getCheckOnly then throw <| IO.userError "check-only mode cannot create a hard link"
  linkCarryCheck "hardLinkRecorded"
  IO.FS.hardLink orig link
  return {orig, link}

/-- The absolute form of {lean}`p` that the record holds and its reader compares: below the current directory where
{lean}`p` is relative, with no {lit}`.` component. -/
public def absolutePath (p : FilePath) : IO FilePath := do
  let p ← if p.isAbsolute then pure p else do return (← IO.currentDir) / p
  return FilePath.mk ("/" ++ "/".intercalate (p.components.filter fun c => c != "." && c != ""))

def linkNameOf (path : FilePath) (md : IO.FS.Metadata) : IO LinkName := do
  let dir := path.parent.getD "/"
  let d ← dir.symlinkMetadata
  return {path, dev := md.device, ino := md.inode, pdev := d.device, pino := d.inode,
          ctime := timeNs md.statusChanged}

/-- Puts the name that the link {lean}`m` made into this process's list, as it stands at {lean}`name` (the link's own,
or where the operation that the link is part of moved it). Where the file has exactly two links, the name it started
from goes in too, since no other name of the file exists. A failed read leaves the name out: a link that no record
names only marks keys. -/
public def LinkMade.record (m : LinkMade) (name : FilePath := m.link) : BaseIO Unit := do
  discard <| (show IO Unit from do
    let name ← absolutePath name
    let md ← name.symlinkMetadata
    let mut names := #[← linkNameOf name md]
    if md.numLinks == 2 then
      let orig ← absolutePath m.orig
      if orig != name then names := names.push (← linkNameOf orig md)
    linkNames.atomically (m := IO) (modify fun xs => names.foldl (fun xs n => n :: xs) xs)).toBaseIO

/-- Takes the names of this process's list, leaving it empty. -/
public def takeLinkNames : BaseIO (Array LinkName) := do
  let names ← linkNames.atomically (modifyGet fun a => (a, []))
  return names.reverse.toArray
