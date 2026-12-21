/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lake.Build.Trace
public import Std.Data.HashSet
import Lean.Data.Json
import Lake.Util.JsonObject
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

Not in a record (`ModuleReads.ofLeanRecord`): the handed inputs, the header's load of the imports Lake builds (and,
with the usage cutoff off, any read of their artifacts), files under the toolchain (by real path), under the temporary
directory, and under the compile's own directory. A file that a `needs` declaration also puts in the key (an
`input_file` or `input_dir`) stays in the record: keying it twice is redundant, not wrong, and a trace's caption is no
typed path (a custom target's trace can name a file whose content it does not hold). Not seen by the record: a raw
system call (e.g., in a precompiled extern), and the reads of a program the compile runs, past the program's own file.
-/

namespace Lake
open Lean System

/-- The format version of a module's read record (`ModuleReads`); Lake reads a record of another version as unknown. -/
public def moduleReadsVersion : Nat := 2

/--
The files that a module's compile read outside the inputs Lake handed it, each with its fingerprint (`readFingerprint`),
sorted by path. A path under the module's package directory is relative to it, so that the record holds in another
checkout of the workspace. A record that is not `known` comes in two kinds. A lost one (Lake could not read it, or a
built module has none) keys the module with a value no other build has, so that it compiles until a compile writes a
record Lake can read. The record of a compile on the build service that read a file of the action's input root that
Lake did not hand it (`staged`: a file or directory the service's client staged, which Lake does not model) keys it with a value no
other build has too: the next build in service mode sends its request again, and the service's action digest decides
(its action cache answers when nothing changed), while a tree outside service mode compiles it. Nothing keeps or
restores a module with a record of any of these kinds across a changed input (`ModulePreSetup.readsKnown`).
-/
public structure ModuleReads where
  known : Bool := true
  /-- With `known` false: the names in the action's input root of the files that a compile on the build service read
  and Lake did not hand it, present or missing (`ModuleReads.ofServiceRecord`). -/
  staged : Array String := #[]
  files : Array (String × String) := #[]
  deriving Inhabited, BEq, Repr

/-- A record Lake lost or could not read. -/
public def ModuleReads.unknown : ModuleReads := {known := false}

/-- The record as JSON: `{"version": moduleReadsVersion, "known": …, "staged": [name, …], "files": [[path, fingerprint],
…]}`. -/
public def ModuleReads.toJson (self : ModuleReads) : Json :=
  Json.mkObj [("version", Lean.toJson moduleReadsVersion), ("known", Lean.toJson self.known),
    ("staged", Lean.toJson self.staged), ("files", Lean.toJson (self.files.map fun (p, f) => #[p, f]))]

/-- The keys of a read record (`ModuleReads.toJson`), each of which `ModuleReads.fromJson?` reads. -/
def moduleReadsKeys : Array String := #["files", "known", "staged", "version"]

/-- Reads a record of this format version that holds no key but `moduleReadsKeys`: a record with another key, which
a writer this Lake does not know wrote, is not read without that key. -/
public def ModuleReads.fromJson? (j : Json) : Except String ModuleReads := do
  let v ← j.getObjValAs? Nat "version"
  unless v == moduleReadsVersion do throw s!"read record of version {v}"
  unless (← JsonObject.fromJson? j).keysIn moduleReadsKeys do throw "read record with a key this Lake does not read"
  let files ← j.getObjValAs? (Array (Array String)) "files"
  let files ← files.mapM fun e =>
    if h : e.size = 2 then pure (e[0], e[1]) else throw "malformed read record entry"
  let known ← j.getObjValAs? Bool "known"
  let staged ← j.getObjValAs? (Array String) "staged"
  return {known := known && staged.isEmpty, staged, files}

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
fingerprint otherwise; for a lost record, and for the record of a service compile that read files Lake did not hand it
(`staged`), a value no other build has.
-/
public def ModuleReads.trace? (self : ModuleReads) : BaseIO (Option BuildTrace) := do
  unless self.known do
    let nonce ← IO.monoNanosNow
    let bytes := (← (IO.getRandomBytes 8).toBaseIO).toOption.getD .empty
    let salt := bytes.foldl (fun acc b => acc * 256 + b.toNat) 0
    let what := if self.staged.isEmpty then "unknown" else "staged"
    return some <| .ofHash (Hash.ofString s!"{what} read record {nonce} {salt}") s!"reads: {what}"
  if self.files.isEmpty then return none
  return some <| self.files.foldl (init := .nil "reads") fun t (p, f) =>
    t.mix (.ofHash (Hash.ofString s!"{p}\n{f}") s!"read: {p} {f}")

/-- `path` with `.` components and empty ones dropped and `..` resolved against the components before it. -/
public def normalizePath (path : FilePath) : String := Id.run do
  let s := path.toString
  let mut out : Array String := #[]
  for c in s.splitOn "/" do
    if c == "" || c == "." then continue
    if c == ".." && !out.isEmpty then out := out.pop else out := out.push c
  let body := "/".intercalate out.toList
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
The record of a compile from the file `lean --reads` wrote (`Lean.ReadRecord`): the paths it read, less the handed
inputs `handed` (absolute and normalized: the source, the setup, plugins, dynlibs), the paths
under each directory of `dropDirs`, the toolchain's files, and the handed imports' artifacts `imports` where their key
covers them, and the package's directory `pkgDir` made the base of the paths under it; each with its fingerprint now.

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
  unless j.getObjValAs? Nat "version" matches .ok 4 do return (.unknown, false)
  let .ok reads := j.getObjValAs? (Array (Array String)) "reads" | return (.unknown, false)
  let .ok (sysroot : String) := j.getObjValAs? String "sysroot" | return (.unknown, false)
  let .ok (libDir : String) := j.getObjValAs? String "libDir" | return (.unknown, false)
  let toolDirs ← (toolDirs ++ #[sysroot, libDir]).mapM fun (d : String) => realPathOrSelf (FilePath.mk d)
  let mut files : Array (String × String) := #[]
  let mut seen : Std.HashSet String := {}
  let mut unchanged := true
  for r in reads do
    let some (r0 : String) := r[0]? | return (.unknown, false)
    let some (state : String) := r[1]? | return (.unknown, false)
    let some (phases : String) := r[2]? | return (.unknown, false)
    let p := normalizePath r0
    if handed.contains p || dropDirs.any (isUnder · p) then continue
    if imports.contains p && !(cutoff && phases.contains 'c') then continue
    let rp ← realPathOrSelf p
    if toolDirs.any (isUnder · rp) then continue
    -- Two spellings of one path (e.g., with `..`) are one file, fingerprinted once; each spelling's state is checked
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

/--
The record of a compile on the build service from the file `lean --reads` wrote there (`Lean.ReadRecord`, version 4,
whose `cwd` is the action's input root), in Lake's terms. A path outside the input root is left out: the runner image's
files, which the service's pairing binds, and the remote toolchain, keyed by its identity. A path of the input root
that Lake handed the action (`handed`: each name in the input root with its local path; the outputs are among them) is
left out too, except a compile-time read of an import's artifact (`imports`) with the usage cutoff on (`cutoff`),
which is keyed by the local artifact's fingerprint, as `ofLeanRecord` keys it; such a file is relative to the
package's directory `pkgDir` when it is under it. A directory of the input root's layout (the root, or a directory
that holds a handed name), when the compile only looked it up, is left out as well. Any other path of the input root,
present or missing (a file the client staged: a declared file or directory, an import's source; a listing of a
directory of the layout, which shows the client's files with Lake's), is `staged`: the record is not known, and the
next build in service mode sends the module's request again instead of keeping it (`ModuleReads.trace?`). A missing or
unreadable file, or one of another version, is an unknown record.
-/
public def ModuleReads.ofServiceRecord (file : FilePath) (handed : Std.HashMap String FilePath)
    (imports : Std.HashSet String) (cutoff : Bool) (pkgDir : String) : IO ModuleReads := do
  let .ok text ← (IO.FS.readFile file).toBaseIO | return .unknown
  let .ok j := Json.parse text | return .unknown
  unless j.getObjValAs? Nat "version" matches .ok 4 do return .unknown
  let .ok reads := j.getObjValAs? (Array (Array String)) "reads" | return .unknown
  let .ok (cwd : String) := j.getObjValAs? String "cwd" | return .unknown
  let root := normalizePath cwd
  let mut layout : Std.HashSet String := {""}
  for (name, _) in handed do
    let parts := name.splitOn "/"
    for n in [1:parts.length] do
      layout := layout.insert ("/".intercalate (parts.take n))
  let mut files : Array (String × String) := #[]
  let mut staged : Array String := #[]
  for r in reads do
    let some (r0 : String) := r[0]? | return .unknown
    let some (phases : String) := r[2]? | return .unknown
    let p := normalizePath r0
    unless isUnder root p do continue
    let name := match p.dropPrefix? (root ++ "/") with
      | some rest => rest.toString
      | none => ""
    if let some loc := handed[name]? then
      if imports.contains name && cutoff && phases.contains 'c' then
        let l := normalizePath loc
        let rel := match l.dropPrefix? (pkgDir ++ "/") with
          | some rest => rest.toString
          | none => l
        files := files.push (rel, ← readFingerprint loc)
    else if !(layout.contains name && !phases.contains 'l') then
      staged := staged.push name
  if staged.isEmpty then
    return {files := files.qsort (fun a b => compare a.1 b.1 == .lt)}
  return {known := false, staged := staged.qsort (fun a b => compare a b == .lt)}

end Lake
