/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lake.Build.Trace
public import Std.Data.HashSet
import Lean.Data.Json
import Init.Data.Array.QSort
import Init.Data.String.Search
import Init.Data.String.TakeDrop
import Init.Data.String.Legacy
import Init.Data.String.Length

/-! # Read records

A module's compile reads files besides the inputs Lake hands it: compile-time code reads them (`include_str`,
`IO.FS.readFile`, a directory listing, a program it runs), and the header resolves imports through `LEAN_PATH`.
`lean --reads=file` writes the paths it read (`Lean.ReadRecord`), as a C compiler writes its dependency file (`-MD`).
Lake keeps, in the module's build directory, the files of that record it keys, each with its fingerprint when the
compile ended (`ModuleReads`, `Module.readsFile`), and on the next build mixes each file's current fingerprint into the
module's local trace (`ModuleReads.trace`, in `Module.recFetchPreSetup`), so that a change of such a file compiles the
module again, and a file that is missing now is fingerprinted as missing. A compile that read other files than its key
named, none of them changed while it ran, extends the key with its own record (`Module.buildLean`); a cache entry is
written only for outputs whose record is the one the key they are cached under covers, and a compile that read a file
that changed while it ran publishes outputs that the next build compiles again.

Every compile writes the record, a known empty one included, and the record is one of the module's outputs
(`ModuleOutputDescrs.reads?`): cached, restored and archived with the others. A module that has outputs and no record
compiles (`ModuleReads.load`): a missing record never stands for a clean one.

Not in a record (`ModuleReads.ofLeanRecord`): the handed inputs but the source, the header's load of the imports Lake
builds (and, with the usage cutoff off, any read of their artifacts), files under the toolchain (by real path), under
the temporary directory, and under the compile's own directory, each only for a read whose spelling resolves
completely, by real paths (a read that does not resolve is recorded, so that its later appearance changes the key). A
compile-time read of the module's own source stays in the record, keyed by its bytes: Lake's source hash leaves line
endings out. A file that a `needs` declaration also puts in the key (an
`input_file` or `input_dir`) stays in the record: keying it twice is redundant, not wrong, and a trace's caption is no
typed path (a custom target's trace can name a file whose content it does not hold). Not seen by the record: a raw
system call (e.g., in a precompiled extern), and the reads of a program the compile runs, past the program's own file.
-/

namespace Lake
open Lean System

/-- The format version of a module's read record (`ModuleReads`); Lake reads a record of another version as unknown. -/
public def moduleReadsVersion : Nat := 1

/--
The files that a module's compile read outside the inputs Lake handed it, each with its fingerprint (`readFingerprint`),
sorted by path. A path under the module's package directory is relative to it, so that the record holds in another
checkout of the workspace. A record that is not `known` comes in two kinds. A lost one (Lake could not read it, or a
built module has none) keys the module with a value no other build has, so that it compiles until a compile writes a
record Lake can read. The marker of a compile whose reads were not recorded (`notRecorded`: a compile on the build
service, whose input root holds only the inputs Lake hands it) keys it with a stable value, so that an exact replay
with every input unchanged stays up to date. Nothing keeps or restores a module with either kind across a changed
input (`ModulePreSetup.readsKnown`).
-/
public structure ModuleReads where
  known : Bool := true
  /-- With `known` false: the explicit marker of a compile whose reads were not recorded, rather than a lost record. -/
  notRecorded : Bool := false
  files : Array (String × String) := #[]
  deriving Inhabited, BEq, Repr

/-- A record Lake lost or could not read. -/
public def ModuleReads.unknown : ModuleReads := {known := false}

/-- The marker of a compile whose reads were not recorded (`ModuleReads`). -/
public def ModuleReads.notRecordedMarker : ModuleReads := {known := false, notRecorded := true}

/--
The record as JSON: `{"version": moduleReadsVersion, "known": …, "recorded": …, "files": [[path, fingerprint], …]}`;
`recorded` is false only for the marker of a compile whose reads were not recorded.
-/
public def ModuleReads.toJson (self : ModuleReads) : Json :=
  Json.mkObj [("version", Lean.toJson moduleReadsVersion), ("known", Lean.toJson self.known),
    ("recorded", Lean.toJson !self.notRecorded), ("files", Lean.toJson (self.files.map fun (p, f) => #[p, f]))]

public def ModuleReads.fromJson? (j : Json) : Except String ModuleReads := do
  let v ← j.getObjValAs? Nat "version"
  unless v == moduleReadsVersion do throw s!"read record of version {v}"
  let files ← j.getObjValAs? (Array (Array String)) "files"
  let files ← files.mapM fun e =>
    if h : e.size = 2 then pure (e[0], e[1]) else throw "malformed read record entry"
  let known ← j.getObjValAs? Bool "known"
  let notRecorded := !known && (j.getObjValAs? Bool "recorded").toOption == some false
  return {known, notRecorded, files}

/--
Reads the module's record at `file`. A record that cannot be read or is of another version is unknown, and so is a
missing one, unless `fresh`: the module has never been built in this tree (it has no trace), and a missing record
then is the record of a compile that read nothing besides its handed inputs, the key under which a cache entry of
such a compile is found (its restore brings the record back). A module that has outputs and no record compiles: the
record is written with every compile's outputs, a known empty one included, so a missing one never stands for a
clean one.
-/
public def ModuleReads.load (file : FilePath) (fresh : Bool) : BaseIO ModuleReads := do
  match ← (IO.FS.readFile file).toBaseIO with
  | .error (.noFileOrDirectory ..) => return if fresh then {} else .unknown
  | .error _ => return .unknown
  | .ok text =>
    match Json.parse text >>= ModuleReads.fromJson? with
    | .ok r => return r
    | .error _ => return .unknown

/--
Writes the record to `file`, a known record with no files included. A file already there goes first: it can be a
link to the Lake cache's copy of an earlier record (a restore links outputs), which writing in place would change.
-/
public def ModuleReads.save (self : ModuleReads) (file : FilePath) : IO Unit := do
  match ← (IO.FS.removeFile file).toBaseIO with
  | .ok _ | .error (.noFileOrDirectory ..) => pure ()
  | .error e => throw e
  IO.FS.writeFile file self.toJson.compress

/--
The fingerprint of a read file: `absent`; `file:` and the hash of its bytes; `dir:` and the hash of its entries' names,
sorted (a directory listing); or `other`.
-/
public def readFingerprint (path : FilePath) : IO String := do
  match ← path.metadata.toBaseIO with
  | .error _ => return "absent"
  | .ok m =>
    match m.type with
    | .file => return s!"file:{(← computeBinFileHash path).hex}"
    | .dir =>
      let names := (← path.readDir).map (·.fileName) |>.qsort (fun a b => compare a b == .lt)
      return s!"dir:{(Hash.ofString ("\n".intercalate names.toList)).hex}"
    | _ => return "other"

/-- The path of a record's file: relative ones are under the package's directory `pkgDir`. -/
public def ModuleReads.resolve (pkgDir : FilePath) (p : String) : FilePath :=
  if p.startsWith "/" then p else pkgDir / p

/-- The same files with their fingerprints now. An unknown record stays unknown. -/
public def ModuleReads.refresh (self : ModuleReads) (pkgDir : FilePath) : IO ModuleReads := do
  unless self.known do return self
  return {files := ← self.files.mapM fun (p, _) => return (p, ← readFingerprint (ModuleReads.resolve pkgDir p))}

/--
The trace a record adds to the module's local trace: none for a known record with no files; each file's path and
fingerprint otherwise; for the marker of a compile whose reads were not recorded, a stable value; for a lost record, a
value no other build has.
-/
public def ModuleReads.trace? (self : ModuleReads) : BaseIO (Option BuildTrace) := do
  unless self.known do
    if self.notRecorded then
      return some <| .ofHash (Hash.ofString "read record: not recorded") "reads: not recorded"
    let nonce ← IO.monoNanosNow
    let bytes := (← (IO.getRandomBytes 8).toBaseIO).toOption.getD .empty
    let salt := bytes.foldl (fun acc b => acc * 256 + b.toNat) 0
    return some <| .ofHash (Hash.ofString s!"unknown read record {nonce} {salt}") "reads: unknown"
  if self.files.isEmpty then return none
  return some <| self.files.foldl (init := .nil "reads") fun t (p, f) =>
    t.mix (.ofHash (Hash.ofString s!"{p}\n{f}") s!"read: {p} {f}")

/--
`path` with `.` components and empty ones dropped: the same file as `path`. Its `..` components stay, since the
filesystem resolves a `..` after a link against the link's target, not against the component before it.
-/
public def normalizePath (path : FilePath) : String := Id.run do
  let s := path.toString
  let parts := (s.splitOn "/").filter fun c => c != "" && c != "."
  let body := "/".intercalate parts
  return if s.startsWith "/" then "/" ++ body else body

/-- Whether `path` is `dir` or under it (both normalized). -/
def isUnder (dir path : String) : Bool :=
  path == dir || path.startsWith (if dir.endsWith "/" then dir else dir ++ "/")

/--
The state of a file, as the runtime's read record writes it (`read_state` in `src/runtime/io.cpp`): `absent`, or
`<kind>:<size>:<sec>.<nsec>` of its modification time, with the kind `file`, `dir` or `other`.
-/
public def readState (path : FilePath) : IO String := do
  match ← path.metadata.toBaseIO with
  | .error _ => return "absent"
  | .ok m =>
    let kind := match m.type with | .file => "file" | .dir => "dir" | _ => "other"
    let nsec := toString m.modified.nsec
    let nsec := "".pushn '0' (9 - nsec.length) ++ nsec
    return s!"{kind}:{m.byteSize}:{m.modified.sec}.{nsec}"

/-- The real path of `p` (`IO.FS.realPath`), normalized; `p` itself, normalized, if it has none (e.g., it is missing). -/
public def realPathOrSelf (p : FilePath) : BaseIO String := do
  match ← (IO.FS.realPath p).toBaseIO with
  | .ok r => return normalizePath r
  | .error _ => return normalizePath p

/--
The real path that `path` (normalized) resolves to through the filesystem now, if it resolves completely: the real
path of the file it names; for a name at which nothing exists, not even a link, in a directory that resolves, that
directory's real path with the name. `none` when any other component does not resolve: a missing directory, a dangling
or looping link, an error other than a missing name. Only a path that resolves is ever left out of a record.
-/
def resolvedRealPath? (path : String) : BaseIO (Option String) := do
  if let .ok r ← (IO.FS.realPath path).toBaseIO then return some (normalizePath r)
  let fp := FilePath.mk path
  match ← fp.symlinkMetadata.toBaseIO with
  | .error (.noFileOrDirectory ..) => pure ()
  | _ => return none
  let (some parent, some name) := (fp.parent, fp.fileName) | return none
  if name == ".." then return none
  match ← (IO.FS.realPath parent).toBaseIO with
  | .ok r => return some (normalizePath (r / name))
  | .error _ => return none

/-- The real paths of `paths` (`realPathOrSelf`). -/
def realPaths (paths : Std.HashSet String) : BaseIO (Std.HashSet String) := do
  let mut out : Std.HashSet String := {}
  for p in paths do
    out := out.insert (← realPathOrSelf (FilePath.mk p))
  return out

/--
The record of a compile from the file `lean --reads` wrote (`Lean.ReadRecord`): the paths it read, less the handed
inputs `handed` (absolute and normalized: the setup, plugins, dynlibs; not the source, whose bytes a compile-time read
of it keys, since Lake's source hash leaves line endings out), the paths
under each directory of `dropDirs`, the toolchain's files, and the handed imports' artifacts `imports` where their key
covers them, and the package's directory `pkgDir` made the base of the paths under it; each with its fingerprint now.

The record keeps each read's own spelling (only `.` and empty components dropped), and the key fingerprints what that
spelling resolves to through the filesystem at each check (`ModuleReads.refresh`): a link pointed elsewhere, or a file
created where none was, changes the key. A read is left out only when its spelling resolves completely
(`resolvedRealPath?`) to a real path in a left-out set: the same spelling as a handed file or import artifact, or the
real path of one, or a real path under the real path of a left-out directory or the toolchain. A read whose spelling
does not resolve (a missing directory, a dangling or looping link) is never left out: it is recorded, an existence
probe included, so that its later appearance changes the key. No path is left out by its lexical prefix, nor by
cancelling a `..` against the component before it, since after a link `..` leads under the link's target.

An import artifact the header resolves that is not one of `imports` (e.g., a prebuilt `.olean` on the search path,
which Lake does not build) stays in the record and is keyed by its bytes. The header's load of one of `imports` is
left out (the import is keyed as Lake keys a module it builds), and so is a compile-time read of one with the usage
cutoff off (`cutoff`: its bytes are in the key already); with the cutoff on, the usage record stands for its bytes and
does not see such a read, so the read stays in the record. A file is the toolchain's when its real path is under the
real path of a directory of `toolDirs` (Lake's view of the toolchain) or of the toolchain and library directories the
record names (those `lean` ran from): the toolchain is keyed as a whole, by its identity, also when it is a directory
of links, while a file read through a link of the workspace that points elsewhere stays in the record. A missing or
unreadable file, or one of another version, is an unknown record. With it, whether every file of the record is in the
state it was in just before the compile first read it (`readState`, after the fingerprint): whether no file of it
changed while the compile ran.
-/
public def ModuleReads.ofLeanRecord (file : FilePath) (handed imports : Std.HashSet String) (cutoff : Bool)
    (dropDirs toolDirs : Array String) (pkgDir : String) : IO (ModuleReads × Bool) := do
  let .ok text ← (IO.FS.readFile file).toBaseIO | return (.unknown, false)
  let .ok j := Json.parse text | return (.unknown, false)
  unless j.getObjValAs? Nat "version" matches .ok 3 do return (.unknown, false)
  let .ok reads := j.getObjValAs? (Array (Array String)) "reads" | return (.unknown, false)
  let .ok (sysroot : String) := j.getObjValAs? String "sysroot" | return (.unknown, false)
  let .ok (libDir : String) := j.getObjValAs? String "libDir" | return (.unknown, false)
  let toolDirs ← (toolDirs ++ #[sysroot, libDir]).mapM fun (d : String) => realPathOrSelf (FilePath.mk d)
  let dropDirs ← dropDirs.mapM fun (d : String) => realPathOrSelf (FilePath.mk d)
  let mut files : Array (String × String) := #[]
  let mut seen : Std.HashSet String := {}
  let mut unchanged := true
  -- The handed files and import artifacts by their real paths, made once, when a read needs them
  let mut real? : Option (Std.HashSet String × Std.HashSet String) := none
  for r in reads do
    let some (r0 : String) := r[0]? | return (.unknown, false)
    let some (state : String) := r[1]? | return (.unknown, false)
    let some (phases : String) := r[2]? | return (.unknown, false)
    let p := normalizePath r0
    if let some rp ← resolvedRealPath? p then
      if dropDirs.any (isUnder · rp) || toolDirs.any (isUnder · rp) then continue
      let importOut := !(cutoff && phases.contains 'c')
      -- A spelling of a handed file that resolves now resolves to that file
      if handed.contains p || (importOut && imports.contains p) then continue
      if real?.isNone then
        real? := some (← realPaths handed, ← realPaths imports)
      if let some (h, i) := real? then
        if h.contains rp || (importOut && i.contains rp) then continue
    -- A spelling read twice is fingerprinted once; the state of each read is checked
    if seen.contains p then
      unchanged := unchanged && (← readState p) == state
      continue
    seen := seen.insert p
    let rel := match p.dropPrefix? (pkgDir ++ "/") with
      | some rest => rest.toString
      | none => p
    -- The fingerprint first, then the state: a file whose state after the fingerprint is the one before its first
    -- read had, when fingerprinted, the content the compile read
    let fp ← readFingerprint p
    unchanged := unchanged && (← readState p) == state
    files := files.push (rel, fp)
  return ({files := files.qsort (fun a b => compare a.1 b.1 == .lt)}, unchanged)

end Lake
