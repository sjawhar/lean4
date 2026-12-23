/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lake.Build.Trace
public import Std.Data.HashSet
public import Std.Data.HashMap
import Lean.Data.Json
import Lean.Util.ReadRecord
import Init.Data.Array.QSort
import Init.Data.String.Search
import Init.Data.String.TakeDrop
import Init.Data.String.Legacy
import Init.Data.String.Length

/-! # Read records

A module's compile can observe the file system beyond the inputs Lake hands it: compile-time code reads files
(`include_str`, `IO.FS.readFile`), lists directories, asks whether a path exists or for its metadata, runs programs.
`lean --reads=file` writes every such observation (`Lean.ReadRecord`), as a C compiler writes its dependency file
(`-MD`), and Lake decides from it whether the compile gets a key (`ModuleReads.ofLeanRecord`). An observation is keyed
only when the module's key determines its result, scratch when it is of an object the compile itself allocated, and
any other leaves the module with no key: no usage key, no Lake cache entry, a trace no build matches, and a warning
that names the first such path, so that the module compiles on every build until its compile observes only what its
key determines (`needs` declares a file into the key).

The module's record (`ModuleReads`, `Module.readsFile`) says only which of the two the last compile was, and for a
compile with no key, the first observation that left it without one. It is one of the module's outputs
(`ModuleOutputDescrs.reads?`), cached, restored and archived with the others, and every compile writes it: a module
that has outputs and no record compiles (`ModuleReads.load`).

Not seen by the record: a raw system call (e.g., in a precompiled extern), what a program the compile runs does, past
the program's own file, a descriptor the compile inherited, and a plugin's initialization before the record starts.
-/

namespace Lake
open Lean System

/-- The format version of a module's read record (`ModuleReads`); Lake reads a record of another version as unknown. -/
public def moduleReadsVersion : Nat := 2

/--
Whether a module's last compile observed only what its key determines (`known`). A record that is not `known` comes
in three kinds, each of which keys the module with a value no other build has (`trace?`), so that it compiles until a
compile observes only what its key determines: a compile that made an observation its key does not determine (`first?`
names the first one: its path and operation); and a record Lake lost or could not read, among them one that says its
observations were not recorded (`"recorded": false`), which Lake does not write. Nothing keeps or
restores a module whose record is not known across a changed input (`ModulePreSetup.readsKnown`). The record of a
compile on the build service is read from the record the service returned (`ofServiceRecord`) by the rule of a local
compile (`classify`), with the action's input digests in place of each handed file's identity.
-/
public structure ModuleReads where
  known : Bool := true
  /-- With `known` false: the first observation the key does not determine, as its path and operation. -/
  first? : Option (String × String) := none
  /-- With `known` false: names in the action's input root that a compile on the build service read and Lake did not
  hand it, for the record's trace label (`trace?`). -/
  staged : Array String := #[]
  deriving Inhabited, BEq, Repr

/-- A record Lake lost or could not read. -/
public def ModuleReads.unknown : ModuleReads := {known := false}

/--
The record as JSON: `{"version": moduleReadsVersion, "known": …, "recorded": …, "first": [path, op] | null,
"staged": [name, …]}`;
Lake writes `recorded` true; a record with it false is read as not known.
-/
public def ModuleReads.toJson (self : ModuleReads) : Json :=
  Json.mkObj [("version", Lean.toJson moduleReadsVersion), ("known", Lean.toJson self.known),
    ("recorded", Lean.toJson true),
    ("first", match self.first? with | some (p, op) => Lean.toJson #[p, op] | none => .null),
    ("staged", Lean.toJson self.staged)]

/-- The keys of a read record (`ModuleReads.toJson`), each of which `ModuleReads.fromJson?` reads. -/
def moduleReadsKeys : Array String := #["first", "known", "recorded", "staged", "version"]

/-- Reads a record of this format version that holds no key but `moduleReadsKeys`: a record with another key, which
a writer this Lake does not know wrote, is not read without that key. -/
public def ModuleReads.fromJson? (j : Json) : Except String ModuleReads := do
  let v ← j.getObjValAs? Nat "version"
  unless v == moduleReadsVersion do throw s!"read record of version {v}"
  unless (← j.getObj?).all (fun k _ => moduleReadsKeys.contains k) do
    throw "read record with a key this Lake does not read"
  let known ← j.getObjValAs? Bool "known"
  -- A record that says its observations were not recorded is not known (Lake writes none)
  let recorded := (j.getObjValAs? Bool "recorded").toOption != some false
  let first? ← match j.getObjValD "first" with
    | .null => pure none
    | f => do
      let e : Array String ← Lean.fromJson? f
      if h : e.size = 2 then pure (some (e[0], e[1])) else throw "malformed read record"
  let staged ← j.getObjValAs? (Array String) "staged"
  return {known := known && recorded && staged.isEmpty, first?, staged}

/--
Reads the module's record at `file`. A record that cannot be read or is of another version is unknown, and so is a
missing one, unless `fresh`: the module has never been built in this tree (it has no trace), and a missing record
then is the record of a compile that observed only what its key determines, the key under which a cache entry of such
a compile is found (its restore brings the record back). A module that has outputs and no record compiles: the record
is written with every compile's outputs, so a missing one never stands for a known one.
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
Writes the record to `file`. A file already there goes first: it can be a link to the Lake cache's copy of an earlier
record (a restore links outputs), which writing in place would change.
-/
public def ModuleReads.save (self : ModuleReads) (file : FilePath) : IO Unit := do
  match ← (IO.FS.removeFile file).toBaseIO with
  | .ok _ | .error (.noFileOrDirectory ..) => pure ()
  | .error e => throw e
  IO.FS.writeFile file self.toJson.compress

/--
The trace a record adds to the module's local trace: none for a known record; for a record that is not known, a
value no other build has.
-/
public def ModuleReads.trace? (self : ModuleReads) : BaseIO (Option BuildTrace) := do
  if self.known then return none
  let nonce ← IO.monoNanosNow
  let bytes := (← (IO.getRandomBytes 8).toBaseIO).toOption.getD .empty
  let salt := bytes.foldl (fun acc b => acc * 256 + b.toNat) 0
  let what := if self.staged.isEmpty then "unknown" else "staged"
  return some <| .ofHash (Hash.ofString s!"{what} read record {nonce} {salt}") s!"reads: {what}"

/--
`path` (absolute) lexically normalized: `.` and empty components dropped, and each `..` cancelled against the
component before it; `none` for a `..` with no component before it to cancel. The lexical name is a candidate only:
an observation it names as a keyed file counts as keyed only if the object it reached is the one at that name
(`ModuleReads.ofLeanRecord`), since after a link `..` leads under the link's target.
-/
public def normalizePath (path : FilePath) : Option String := Id.run do
  let s := path.toString
  let mut out : Array String := #[]
  for c in s.splitOn "/" do
    if c == "" || c == "." then continue
    if c == ".." then
      if out.isEmpty then return none
      out := out.pop
    else
      out := out.push c
  let body := "/".intercalate out.toList
  return some (if s.startsWith "/" then "/" ++ body else body)

/-- Whether `path` is `dir` or under it (both normalized). -/
def isUnder (dir path : String) : Bool :=
  path == dir || path.startsWith (if dir.endsWith "/" then dir else dir ++ "/")

/-- The lexical parent of the normalized `path` (`/` for a top-level name). -/
def parentOf (path : String) : String :=
  match (FilePath.mk path).parent with
  | some p => if p.toString.isEmpty then "/" else p.toString
  | none => "/"

/-- The device and inode of the object `path` names now, following links (empty strings if none). -/
def identityOf (path : String) : BaseIO (String × String) := do
  match ← (FilePath.mk path).metadata.toBaseIO with
  | .ok m => return (toString m.device, toString m.inode)
  | .error _ => return ("", "")

/-- A time as a state writes it (`stateOf`): seconds, a dot and nine digits of nanoseconds. -/
def stateTime (t : IO.FS.SystemTime) : String :=
  let ns := toString t.nsec
  s!"{t.sec}.{"".pushn '0' (9 - ns.length)}{ns}"

/-- The kind, size and modification time of a state (`stateOf`), without its status-change time. -/
def stateKindSizeModified (m : IO.FS.Metadata) : String :=
  let kind := match m.type with
    | .dir => "dir"
    | .file => "file"
    | .symlink => "link"
    | _ => "other"
  s!"{kind}:{m.byteSize}:{stateTime m.modified}"

/-- The state of an object as the runtime's read record writes it (`read_state` in `src/runtime/io.cpp`):
`<kind>:<size>:<sec>.<nsec>:<sec>.<nsec>` of its modification and status-change times, with the kind `file`, `dir`,
`link` or `other`. No system call sets the status-change time, so a file put back with its old size and modification
time on a reused inode has another state. -/
public def stateOf (m : IO.FS.Metadata) : String :=
  s!"{stateKindSizeModified m}:{stateTime m.statusChanged}"

/--
`stateOf`, with `racy` for the status-change time: a state that matches no open, so that a compile handed it reads
the file again after it (`Lake.importAtRest`, `ReadVerdict.checkImports`).
-/
public def racyStateOf (m : IO.FS.Metadata) : String :=
  s!"{stateKindSizeModified m}:racy"

/--
What Lake handed a compile, whose observations the key determines (`ModuleReads.classify`), all absolute and normalized:
the files whose raw bytes the key hashes (the setup file, plugins, dynlibs, the `needs` files; on the build service,
every file of the action's input root that Lake handed it); the import artifacts Lake builds and hands it, each with the
device, inode and state (`stateOf`: size, modification and status-change times) of the file Lake took its hash from
(`none` if unknown: a later file of the same device and inode, whose inode came back, has another state); the
toolchain's directories (as spelled and by
their real paths), which the key covers by the toolchain's identity; the compile's stage directory, which Lake creates
new for each compile, with its device and inode (none on the build service); and whether the usage cutoff is on, with
which the key stands for each import's usage, not its bytes.
-/
public structure ReadInputs where
  raw : Std.HashSet String := {}
  /-- The files of the library's `needs` that were absent when Lake took the key, which a failed lookup observes. -/
  absent : Std.HashSet String := {}
  /--
  The variables of the compile's environment whose value its key holds (`Lake.keyedEnvNames`): a read of one is keyed,
  and so is a read of a variable the fixed environment left unset.
  -/
  keyedEnv : Std.HashSet String := {}
  imports : Std.HashMap String (Option (String × String × String)) := {}
  /-- The hash Lake holds for each import artifact of `imports` whose identity it knows. -/
  importHashes : Std.HashMap String Hash := {}
  roots : Array String := #[]
  stage : Option String := none
  stageId : Option (String × String) := none
  cutoff : Bool
  /--
  The directories of the toolchain the compile runs: the record's own `sysroot` and `libDir` count as the toolchain only
  if they are among them, by their real paths now (`identity`), or as spelled (on the build service, the sysroot that
  the request names, whose identity the action's key holds).
  -/
  ranFrom : Array String := #[]
  /--
  Whether the key holds the handed files by their identity, as locally: an open of an import artifact must reach the
  object Lake took its hash from, and a raw file the object at its name after the compile, whose bytes Lake compares
  (`ReadVerdict.check`). On the build service (`false`), the action's input root holds the files by their digests,
  which the action's key holds, so a handed name is the handed bytes.
  -/
  identity : Bool := true
  /--
  The compile's declared outputs: on the build service, the files of the action's input root that it writes (locally
  they are in the stage directory, which is scratch). Their allocation is scratch.
  -/
  outputs : Std.HashSet String := {}
  /--
  On the build service, the directories of the declared outputs below the input root, the stage directory's
  counterpart: what the compile allocates in one is scratch, and a failed lookup in one is scratch only for a declared
  output's name (the input root holds other files there too, which a lookup must not observe unkeyed).
  -/
  outputDirs : Std.HashSet String := {}
  /--
  The `input_dir`s the library needs, each with the sorted names of every entry the key holds (`none` if it did not
  exist): a listing of exactly that directory is keyed if its recorded names are those (a failed one if `none`).
  -/
  listings : Std.HashMap String (Option (Array String)) := {}

/--
The verdict on a compile's record: its record (`ModuleReads`); the first keyed file it reached as another object than
the one its key holds, if any (an import artifact other than the object Lake took its hash from, or a raw file other
than the one at its name after the compile), which leaves the compile with no key; and the keyed files whose bytes it
read (the files of `ReadInputs.raw`), each with the digest of the bytes its reads handed back (the entry's `read`,
empty for a `dlopen` or an `exec`), which the caller checks against the file's bytes after the compile and their hash
before it (`ReadVerdict.check`).
-/
public structure ReadVerdict where
  reads : ModuleReads
  changed? : Option String
  rehash : Array (String × String)
  /--
  The import artifacts whose open reached the object Lake hashed (its device and inode, kind, size and modification
  time) at another status-change time, each with that device and inode and the hash Lake holds for it: a hard link or
  an unlink since (another tree restoring from the same cache, or removed) moves only that, and so does a rewrite in
  place with its size and time put back; the caller hashes the file again (`ReadVerdict.checkImports`).
  -/
  restat : Array (String × String × String × Hash) := #[]

/--
The first keyed file of `v.rehash` that does not hold, after the compile, the bytes it held before (`before`, its hash
then) or, where its reads handed back bytes, does not begin with exactly those bytes (the entry's `read`): a file
rewritten during the compile and back again, which a hash after the compile alone misses, gives a digest that differs.
-/
public def ReadVerdict.check (v : ReadVerdict) (before : String → Option Hash) : BaseIO (Option String) := do
  for (p, read) in v.rehash do
    let .ok bytes ← (IO.FS.readBinFile p).toBaseIO | return some p
    unless before p == some (Hash.ofByteArray bytes) do return some p
    if read.isEmpty then continue
    let [count, hex] := read.splitOn ":" | return some p
    let some n := count.toNat? | return some p
    if n > bytes.size then return some p
    let d := Lean.ReadRecord.digest bytes n.toUSize
    unless hex == String.ofList ((Nat.toDigits 16 d.toNat).leftpad 16 '0') do return some p
  return none

/--
The first import artifact of `v.restat` whose bytes are not the ones Lake hashed, by a read of the file at its path on
the same device and inode, and the paths whose bytes are, each with the reads it took and their milliseconds. A read
during which the stat moves in its status-change time or link count alone (a link or an unlink, as another tree's
restore makes) stands; one during which it moves otherwise is made again, at most twice more. A file rewritten in
place and put back during the compile is beyond this check, as beyond the open's state (an `.olean` is mapped, so the
record has no digest of its bytes). With each path kept comes the object it was read from, where its whole stat stayed
the same across the read, which the caller may store with the hash for the build's later importers.
-/
public def ReadVerdict.checkImports (v : ReadVerdict) :
    BaseIO (Option String × Array (String × Nat × Nat × Option ((UInt64 × UInt64) × String))) := do
  let stat (p : String) : BaseIO (Option (UInt64 × UInt64 × UInt64 × IO.FS.SystemTime × IO.FS.SystemTime)) := do
    match ← (FilePath.mk p).metadata.toBaseIO with
    | .ok m => return some (m.device, m.inode, m.byteSize, m.modified, m.statusChanged)
    | .error _ => return none
  let mut kept := #[]
  for (p, dev, ino, h) in v.restat do
    let mut ok := false
    let mut reads := 0
    let mut obj? := none
    let start ← IO.monoNanosNow
    for _ in [0:3] do
      let before ← stat p
      reads := reads + 1
      let .ok bytes ← (IO.FS.readBinFile p).toBaseIO | break
      let after ← stat p
      -- the device, inode, size and modification time; not the status-change time, which churn moves
      let core (s : Option (UInt64 × UInt64 × UInt64 × IO.FS.SystemTime × IO.FS.SystemTime)) :=
        s.map fun (d, i, n, t, _) => (d, i, n, t)
      unless core before == core after do continue
      ok := (before.map fun (d, i, _) => (toString d, toString i)) == some (dev, ino) && Hash.ofByteArray bytes == h
      if ok && before == after then
        if let .ok m ← (FilePath.mk p).metadata.toBaseIO then
          let o := ((m.device, m.inode), stateOf m)
          if after.map (fun (d, i, _) => (d, i)) == some o.1 then obj? := some o
      break
    unless ok do return (some p, kept)
    kept := kept.push (p, reads, ((← IO.monoNanosNow) - start) / 1000000, obj?)
  return (none, kept)

/-- Whether the states `a` and `b` (`stateOf`) differ in the status-change time alone. -/
public def onlyStatusDiffers (a b : String) : Bool :=
  let pre (s : String) := (s.splitOn ":").dropLast
  a != b && pre a == pre b && (a.splitOn ":").length == 4

/--
The verdict on a record that `lean --reads` wrote (`Lean.ReadRecord`, of version `Lean.ReadRecord.version`), given
what Lake handed the compile (`ReadInputs`); one rule for a local compile and a compile on the build service. Each
observation is, in this order:

* scratch, when it is of an object the compile allocated that is scratch: one at a random name (`mktemp`), the stage
  directory, a declared output, or one created at a fixed name inside a scratch directory, matched by its name, device
  and inode together, or by device and inode inside a scratch directory (an inode freed by a removal can come back as a
  later object's, so the device and inode alone do not tell); a failed lookup of a name in a scratch directory; a
  listing of a scratch directory only if it holds exactly the names the compile created there. A fixed-name
  allocation in a directory that existed before is not scratch: its success observed the name's absence.
* keyed, only when the key determines its result: an `exists` of a handed file or under the toolchain; an `open`,
  `mmap`, `digest`, `dlopen` or `exec` under the toolchain, of a handed raw file, or of a handed import artifact (with
  the usage cutoff on, only the header's load of one: the key holds the import's usage, not its bytes). An import
  artifact's open keys the compile only if it reached the object Lake took the artifact's hash from (its device,
  inode and state, `ReadInputs.imports`; with none recorded, it does not), whatever is at the name after the compile;
  at another status-change time alone, Lake hashes the file again and keys it if its bytes are the ones it hashed
  (`ReadVerdict.restat`); a raw
  file's, only if it reached the object at that name after the compile, whose bytes the caller compares
  (`ReadVerdict.check`). On the build service (no `identity`), a handed name is keyed as it is: the input root holds the
  bytes of the action's input digests. A spelling is compared lexically (`normalizePath`): a handed file is keyed only
  by its own name. A `readdir` of exactly an `input_dir` the library needs is keyed if it returned the names of every
  entry that the key holds (`ReadInputs.listings`), and a failed one if the key holds that the directory did not
  exist; any other listing is not keyed, among them one whose state is `varied` (two listings of the directory that
  returned different names).
  The source is never keyed here: a compile-time read of it as bytes sees line endings, which Lake's source hash leaves
  out.
* else, it leaves the compile with no key; `first?` names the first such observation. So does any operation this rule
  does not name, which is never skipped: among them a `create` that allocated nothing (a write, an append or a save of
  module data over a name that holds an object) of an object the compile did not allocate, a `chmod` or a `chdir`
  outside the compile's own objects, and every `system` entry, a query of the machine's state with no object.

A `remove`, `rmdir`, `rename` or `link` (whose success or failure observes what is at the name) is scratch only in a
scratch directory, or where the compile allocated that object (device and inode) at that very name: it frees or moves
the object, whose inode a later allocation of the compile can reuse. Any other leaves the compile with no key.

A record of another version, or an entry that is not eight strings, is an unknown record. The record leaves out the
observations that the toolchain's identity determines (`Lean.ReadRecord.keyedByToolchain`), and names the fields of the
directories it left them out under (`filtered`; a record without the field is taken to have left them out under both
its `sysroot` and its `libDir`). Each such directory must be under a directory whose observations Lake keys by the
toolchain's identity (the toolchain Lake runs, and those of the record's directories that are it by their real paths,
`ReadInputs.ranFrom`), so that every observation left out is one Lake would have keyed; else the compile gets no key
(`first?` names the directory, with the operation `toolchain`), as an observation under it would have. A wrapped
`lean` (a toolchain of links whose `bin/lean` runs the real one) runs from a `sysroot` Lake does not run but a `libDir`
it does, and its record keeps its key when it left observations out under the `libDir` only. On the build service the
record also leaves out the header's loads of the import artifacts the request handed (`lean --reads-handed`,
`Lean.ReadRecord.keyedAsHanded`; `handed` in `filtered`), which Lake keys there by their names; a local record that
says so gets no key (`first?` is `handed` with the operation `filtered`), since Lake checks each such load against the
object it hashed (`identity`).
-/
public def ModuleReads.classify (j : Json) (inp : ReadInputs) : IO ReadVerdict := do
  let unknown : ReadVerdict := {reads := .unknown, changed? := none, rehash := #[]}
  unless (j.getObjValAs? Nat "version").toOption == some Lean.ReadRecord.version do return unknown
  let .ok (reads : Array (Array String)) := j.getObjValAs? (Array (Array String)) "reads" | return unknown
  unless reads.all (·.size == 8) do return unknown
  -- The toolchain's directories also as the `lean` that ran names them (its `sysroot` and `libDir`), which differ from
  -- Lake's when Lake's toolchain is a directory of links, but only where they are the toolchain of the compile
  let mut roots := inp.roots
  for k in #["sysroot", "libDir"] do
    let accepted? : Option (Array String) ← do
      let .ok (d : String) := j.getObjValAs? String k | pure none
      let some spelled := normalizePath (FilePath.mk d) | pure none
      if !inp.identity then
        pure (if inp.ranFrom.contains spelled then some #[spelled] else none)
      else
        let .ok real ← (IO.FS.realPath (FilePath.mk d)).toBaseIO | pure none
        let some real := normalizePath real | pure none
        pure (if inp.ranFrom.contains real then some #[spelled, real] else none)
    if let some dirs := accepted? then roots := roots ++ dirs
  -- A directory the record left observations out under that is not under one of them: what it left out there is not
  -- what the key holds, and the compile gets no key (`foreign?`)
  let filtered := (j.getObjValAs? (Array String) "filtered").toOption.getD #["sysroot", "libDir"]
  let mut foreign? : Option String := none
  -- The header's loads of the handed import artifacts, left out on the build service (`lean --reads-handed`): Lake keys
  -- them there by their names; locally it checks each against the object it hashed, so a record without them has no key
  let handedLeftOut := filtered.contains "handed"
  for k in filtered do
    if k == "handed" then continue
    let d? := (j.getObjValAs? String k).toOption
    unless (d?.bind fun d => normalizePath (FilePath.mk d)).any (fun d => roots.any (isUnder · d)) do
      foreign? := foreign? <|> some (d?.getD k)
  let underRoot (p : String) : Bool := roots.any (isUnder · p)
  -- The scratch objects (by device and inode) and directories (by name), and the names the compile created in each
  -- directory: creates in the order of their names, so that a directory comes before what is created in it
  let mut scratchIds : Std.HashSet (String × String) := inp.stageId.map ({} : Std.HashSet _).insert |>.getD {}
  let mut scratchDirs : Std.HashSet String :=
    inp.outputDirs.fold (·.insert ·) (inp.stage.map ({} : Std.HashSet _).insert |>.getD {})
  let mut createdIn : Std.HashMap String (Array String) := {}
  -- Each scratch object by the name the compile allocated it at, with its device and inode (the stage by its name)
  let mut createdAt : Std.HashSet (String × String × String) :=
    match inp.stage, inp.stageId with
    | some st, some (d, i) => ({} : Std.HashSet _).insert ((normalizePath st).getD st, d, i)
    | _, _ => {}
  let creates := reads.filter (fun r => r[6]! == "1") |>.qsort (fun a b => a[0]!.length < b[0]!.length)
  for r in creates do
    let some p := normalizePath r[0]! | continue
    if r[1]! == "mktemp" || inp.outputs.contains p || scratchDirs.contains (parentOf p) then
      scratchIds := scratchIds.insert (r[4]!, r[5]!)
      createdAt := createdAt.insert (p, r[4]!, r[5]!)
      if r[3]!.startsWith "dir:" then scratchDirs := scratchDirs.insert p
      let name := (FilePath.mk p).fileName.getD p
      createdIn := createdIn.insert (parentOf p) ((createdIn.getD (parentOf p) #[]).push name)
  let mut first? : Option (String × String) := none
  let mut changed? : Option String := none
  let mut restat : Array (String × String × String × Hash) := #[]
  let mut rehash : Array (String × String) := #[]
  for r in reads do
    let (spelling, op, phases, state, dev, ino, created, read) :=
      (r[0]!, r[1]!, r[2]!, r[3]!, r[4]!, r[5]!, r[6]!, r[7]!)
    -- The process's environment and working directory (`lean_io_record_name`), which name no path: a variable is
    -- keyed where the key holds its value or the fixed environment left it unset; the working directory and the whole
    -- environment name the tree's own paths (the working directory, `LEAN_PATH`), so they never are
    if op == "getenv" then
      unless state == "unset" || inp.keyedEnv.contains spelling do
        if first?.isNone then first? := some (spelling, op)
      continue
    if op == "cwd" || op == "environ" then
      if first?.isNone then first? := some (spelling, op)
      continue
    let p? := normalizePath spelling
    let id := (dev, ino)
    let inScratchDir := (p?.map fun p => scratchDirs.contains (parentOf p) &&
      (!inp.outputDirs.contains (parentOf p) || inp.outputs.contains p)).getD false
    -- A removal, rename or hard link frees or moves its object, whose inode a later allocation of the compile can
    -- reuse: it is scratch only in a scratch directory, or where the compile allocated that object at that very name;
    -- else it leaves the compile with no key
    if op == "remove" || op == "rmdir" || op == "rename" || op == "link" then
      unless inScratchDir || (dev != "" && (p?.map fun p => createdAt.contains (p, dev, ino)).getD false) do
        if first?.isNone then first? := some (spelling, op)
      continue
    -- Scratch. An allocation only where it is one of the scratch allocations itself (by name, device and inode): a
    -- freed object's inode can come back as one, so the device and inode alone do not tell
    if created == "1" && dev != "" && (p?.map fun p => createdAt.contains (p, dev, ino)).getD false then continue
    -- An observation of a scratch object by its device and inode: in a scratch directory, or at the name the compile
    -- allocated it at, since a freed object's inode can come back as a scratch object's
    if created != "1" && dev != "" && scratchIds.contains id &&
        (inScratchDir || (p?.map fun p => createdAt.contains (p, dev, ino)).getD false) then
      if op == "readdir" then
        let names := ((state.drop 5).toString.splitOn "/").filter (!·.isEmpty) |>.toArray
          |>.qsort (fun a b => compare a b == .lt)
        let made := (p?.bind (createdIn.get? ·)).getD #[] |>.qsort (fun a b => compare a b == .lt)
        if names == made then continue
      else
        continue
    if dev == "" && inScratchDir then continue
    -- Keyed
    let keyed ← match p?, op with
      -- A lookup is keyed where it found what the key holds: a handed file or import artifact the key holds the bytes
      -- of, or nothing where the key holds that the file was absent
      | some p, "exists" => pure (underRoot p ||
          if dev == "" then inp.absent.contains p else inp.raw.contains p || inp.imports.contains p)
      | some p, "open" | some p, "mmap" | some p, "digest" | some p, "dlopen" | some p, "exec" =>
        if dev == "" then pure (underRoot p || inp.absent.contains p)
        else if underRoot p then pure true
        else if read == "varied" then
          -- Reads that handed back no prefix of one content (a write, rewind or truncate through the handle, or two
          -- handles that read different bytes): the key determines no bytes they saw
          pure false
        else if inp.raw.contains p then do
          -- The object it reached is the one at that name now, whose bytes are compared after the compile
          if inp.identity then
            unless (← identityOf p) == id do changed? := changed? <|> some p
            rehash := rehash.push (p, read)
          pure true
        else if let some hashed := inp.imports.get? p then
          if inp.cutoff && phases.contains 'c' then pure false
          else do
            -- The object it reached is the one whose hash the key holds: its device and inode, and its state, since an
            -- inode can come back as a later file's
            if inp.identity then
              unless hashed == some (dev, ino, state) do
                match hashed, inp.importHashes.get? p with
                | some (d, i, st), some h =>
                  if d == dev && i == ino && onlyStatusDiffers st state then
                    unless restat.any (·.1 == p) do restat := restat.push (p, dev, ino, h)
                  else changed? := changed? <|> some p
                | _, _ => changed? := changed? <|> some p
            pure true
        else pure false
      | some p, "readdir" => pure <| match inp.listings.get? p with
        | some (some names) => dev != "" && state.startsWith "list:" &&
            (((state.drop 5).toString.splitOn "/").filter (!·.isEmpty) |>.toArray) == names
        | some none => dev == ""
        | none => false
      | _, _ => pure false
    if keyed then continue
    if first?.isNone then first? := some (spelling, op)
  -- A record of another toolchain: what it left out was observed under that toolchain, which the key does not hold
  if first?.isNone then first? := foreign?.map (·, "toolchain")
  -- A local record that left out the handed loads: Lake cannot check the objects they reached
  if first?.isNone && handedLeftOut && inp.identity then first? := some ("handed", "filtered")
  let reads : ModuleReads := match first? with
    | some f => {known := false, first? := some f}
    | none => {}
  let byFile := fun (a b : String × String) => compare a.1 b.1 == .lt || (a.1 == b.1 && compare a.2 b.2 == .lt)
  return {reads, changed?, rehash := rehash.qsort byFile, restat}

/-- The record that `lean --reads` wrote at `file`, parsed, if Lake can read it. -/
def readRecordJson? (file : FilePath) : BaseIO (Option Json) := do
  let .ok text ← (IO.FS.readFile file).toBaseIO | return none
  return (Json.parse text).toOption

/--
`LAKE_READS_CHECK`, for the check of the read record's writer (`Lean.ReadRecord.filterEntries`): a file that takes, for
each record whose observations the writer kept all (`LEAN_READ_RECORD_FULL=1`), one JSON line that compares Lake's
verdict on it (`full`) with its verdict on the record the writer writes from those observations: `same`, whether the
two verdicts are equal (`ReadVerdict`: the record, the changed file and the files to compare); `bad`, how many of the
observations the writer leaves out are not ones Lake keys by the toolchain the record names (an operation of
`Lean.ReadRecord.toolchainKeyedOps` that allocated nothing, whose spelling, normalized, is under the record's `sysroot`
or `libDir` and whose real path is under that same directory's real path, `Lean.ReadRecord.underToolchain`) nor, on the
build service, a header load of an import artifact the request handed (`Lean.ReadRecord.keyedAsHanded`, which the
writer applies there, `lean --reads-handed`),
with the first of them; the record's entries and bytes, kept and left out, how many of those left out are handed loads
(`droppedHanded`), and the fields the written record lists in `filtered`. The writer's planted defect
(`LEAN_READ_RECORD_PLANT`) applies to the record compared, as it does to the record written.
-/
def checkRecordFilter (kind : String) (j : Json) (inp : ReadInputs) (full : ReadVerdict) : IO Unit := do
  let some out ← IO.getEnv "LAKE_READS_CHECK" | return
  let .ok (reads : Array (Array String)) := j.getObjValAs? (Array (Array String)) "reads" | return
  let str (k : String) : String := (j.getObjValAs? String k).toOption.getD ""
  let plant := Lean.ReadRecord.Plant.ofEnv (← IO.getEnv "LEAN_READ_RECORD_PLANT")
  -- The import artifacts the request handed, whose header loads the writer leaves out on the build service
  -- (`lean --reads-handed`), and locally only under the planted defect (`Lean.ReadRecord.Plant.handedLocal`)
  let importNames : Std.HashSet String := inp.imports.fold (init := {}) fun s n _ => s.insert n
  let service := kind == "service"
  let handed? := if service || plant == .handedLocal then some importNames else none
  let (kept, filtered) ← Lean.ReadRecord.filterEntries (str "cwd") (str "sysroot") (str "libDir") reads plant handed?
  let written := (j.setObjVal! "reads" (Lean.toJson kept)).setObjVal! "filtered" (Lean.toJson filtered)
  let v ← ModuleReads.classify written inp
  -- The observations left out, in order: the writer keeps the order of those it keeps
  let mut dropped : Array (Array String) := #[]
  let mut i := 0
  for e in reads do
    if h : i < kept.size then
      if kept[i] == e then
        i := i + 1
        continue
    dropped := dropped.push e
  -- Each of the record's directories with its own real path: an observation is in the toolchain only if its spelling
  -- and its real path are under the same one (`Lean.ReadRecord.underToolchain`)
  let roots ← Lean.ReadRecord.toolchainRoots (str "sysroot") (str "libDir")
  let real (p : String) : IO (Option String) := do
    return (← (IO.FS.realPath (FilePath.mk p)).toBaseIO).toOption.bind normalizePath
  let bad ← dropped.filterM fun e => do
    if service && Lean.ReadRecord.keyedAsHanded importNames e then return false
    let keyedOp := e[6]! != "1" && Lean.ReadRecord.toolchainKeyedOps.contains e[1]!
    let inToolchain := match normalizePath (FilePath.mk e[0]!), ← real e[0]! with
      | some p, some r => Lean.ReadRecord.underToolchain roots p r
      | _, _ => false
    return !(keyedOp && inToolchain)
  let same := full.reads == v.reads && full.changed? == v.changed? && full.rehash == v.rehash
  let line := Json.compress <| Json.mkObj [("kind", Lean.toJson kind), ("same", Lean.toJson same),
    ("bad", Lean.toJson bad.size), ("firstBad", Lean.toJson (bad[0]?.map fun e => (e[0]!, e[1]!))),
    ("entries", Lean.toJson reads.size), ("dropped", Lean.toJson dropped.size),
    ("droppedHanded", Lean.toJson (dropped.filter (Lean.ReadRecord.keyedAsHanded importNames ·)).size),
    ("filtered", Lean.toJson filtered),
    ("bytes", Lean.toJson j.compress.utf8ByteSize), ("bytesKept", Lean.toJson written.compress.utf8ByteSize)]
  let h ← IO.FS.Handle.mk out .append
  h.putStr (line ++ "\n")

/-- The verdict on the record of a local compile at `file` (`ModuleReads.classify`); a missing or unreadable file is an
unknown record. -/
public def ModuleReads.ofLeanRecord (file : FilePath) (inp : ReadInputs) : IO ReadVerdict := do
  let some j ← readRecordJson? file | return {reads := .unknown, changed? := none, rehash := #[]}
  let v ← ModuleReads.classify j inp
  checkRecordFilter "local" j inp v
  return v

/--
Whether `n` is a relative path already in normal form (`normalizePath`): not empty, not absolute, and with no empty,
`.` or `..` component, so that its normal form under a normalized directory `d` is `d ++ "/" ++ n`.
-/
def plainRelative (n : String) : Bool := Id.run do
  let b := n.toUTF8
  if b.size == 0 then return false
  -- `/`, and past the end
  let byte (i : Nat) : UInt8 := if i < b.size then b[i]! else 47
  let mut start := 0
  for i in [0:b.size + 1] do
    if byte i == 47 then
      let len := i - start
      if len == 0 || (len == 1 && byte start == 46) || (len == 2 && byte start == 46 && byte (start + 1) == 46) then
        return false
      start := i + 1
  return true

/--
The name of `p` (normalized) relative to the input root `root` (normalized), as `ModuleReads.ofServiceRecord` joins a
name in normal form to the root: `none` if `p` is not below it, or the root is not known.
-/
def relativeToRoot (root : Option String) (p : String) : Option String :=
  match root with
  | none => none
  | some r =>
    if r.isEmpty then some p
    else if r == "/" then if p.startsWith "/" then some (p.drop 1).toString else none
    else if p.startsWith (r ++ "/") then some (p.drop (r.length + 1)).toString else none

/--
The verdict on the record of a compile on the build service at `file` (`ModuleReads.classify`), whose names are
relative to the action's input root, the record's `cwd`: `handed`, the files Lake handed the action (the source, the
setup, the `needs` files), less those of `notRaw`; `imports`, the import artifacts it handed, `outputs`, the action's
declared outputs, and `sysroot`, the toolchain directory the request names. A handed name is keyed by the action's
input digests, without the identity a local compile checks; anything else the compile observed, under the input root
or not, leaves it with no key, as locally; a read of a variable of `keyedEnv` (`Lake.keyedEnvNames`) is keyed. A
missing or unreadable file, or one without a `cwd`, is an unknown record. With `bytes?`, the record is those bytes,
which the caller read from `file` and checked (`Module.serviceReads`), and `file` is not read again.

An import artifact that only the build service holds (a held output, which has no file here) is keyed by the digest
that Lake's key holds for it, which the action's input digest under its name must be. `unbound` names each that the
request did not hand by that digest (`Lake.heldImportsUnbound`): the compile then gets no key, and `first?` names the
first with the operation `unbound`. The record leaves out the header's loads of the imports the request hands
(`lean --reads-handed`), and the header loads every import, so no entry of the record tells such a load apart.

`classify` looks a handed name up only for an entry of the record, and a request hands every artifact of the closure:
only the names that an entry spells below the input root, and those not in normal form, are made into paths. With
`plain`, every name is in normal form (`ServiceHanded.plain`), and a test of its size rules most names out without
reading them. The check of the writer (`LAKE_READS_CHECK`) takes every name too, and fails if the two verdicts differ
or a name of a `plain` request is not in normal form.
-/
public def ModuleReads.ofServiceRecord (file : FilePath) (handed imports outputs : Array String) (sysroot : String)
    (cutoff : Bool) (keyedEnv : Std.HashSet String) (notRaw : Array String := #[]) (plain := false)
    (unbound : Array String := #[]) (bytes? : Option ByteArray := none) :
    IO ModuleReads := do
  let j? ← match bytes? with
    | some bytes => pure ((String.fromUTF8? bytes).bind fun text => (Json.parse text).toOption)
    | none => readRecordJson? file
  let some j := j? | return .unknown
  let .ok (cwd : String) := j.getObjValAs? String "cwd" | return .unknown
  if let some n := unbound[0]? then return {known := false, first? := some (n, "unbound")}
  let root := normalizePath (FilePath.mk cwd)
  -- Each name under the input root, normalized; a name in normal form (a request's names are) is appended to the root
  -- without being split
  let inRoot (names : Array String) : Array String :=
    names.filterMap fun (n : String) =>
      match root with
      | some r =>
        if !(plain || plainRelative n) then normalizePath (FilePath.mk cwd / FilePath.mk n)
        else some (if r.isEmpty then n else if r == "/" then "/" ++ n else r ++ "/" ++ n)
      | none => normalizePath (FilePath.mk cwd / FilePath.mk n)
  -- The check of the writer (`LAKE_READS_CHECK`) also checks each name's normal form against `normalizePath`'s
  let check := (← IO.getEnv "LAKE_READS_CHECK").isSome
  if check then
    for n in handed ++ imports ++ outputs do
      if plain && !plainRelative n then
        throw <| IO.userError s!"read record check: the request's name {n} is not in normal form"
      let full := normalizePath (FilePath.mk cwd / FilePath.mk n)
      unless (inRoot #[n])[0]? == full do
        throw <| IO.userError s!"read record check: the name {n} under {cwd} is {inRoot #[n]}, not {full}"
  -- The names an entry of the record spells below the input root, and their sizes (`none`: every name)
  let named? : Option (Std.HashSet String × Std.HashSet Nat) := if root.isNone then none else
    let entries := (j.getObjValAs? (Array (Array String)) "reads").toOption.getD #[]
    some <| entries.foldl (init := ({}, {})) fun (s, sizes) e =>
      match (e[0]?.bind fun sp => normalizePath (FilePath.mk sp)).bind (relativeToRoot root) with
      | some n => (s.insert n, sizes.insert n.utf8ByteSize)
      | none => (s, sizes)
  let sysroot := FilePath.mk sysroot
  let outs := inRoot outputs
  let inputs (named? : Option (Std.HashSet String × Std.HashSet Nat)) : ReadInputs :=
    let take (names : Array String) : Array String := match named? with
      | some (s, sizes) =>
        if plain then names.filter fun n => sizes.contains n.utf8ByteSize && s.contains n
        else names.filter fun n => !plainRelative n || s.contains n
      | none => names
    let notRaw : Std.HashSet String := (take notRaw).foldl (·.insert ·) {}
    { raw := (inRoot ((take handed).filter (!notRaw.contains ·))).foldl (·.insert ·) {}
      imports := (inRoot (take imports)).foldl (·.insert · none) {}
      outputs := outs.foldl (·.insert ·) {}
      outputDirs := outs.foldl (init := {}) fun s o => if some (parentOf o) == root then s else s.insert (parentOf o)
      ranFrom := #[sysroot, sysroot / "lib" / "lean"].filterMap normalizePath
      identity := false
      cutoff, keyedEnv }
  unless check do return (← ModuleReads.classify j (inputs named?)).reads
  let inp := inputs none
  let v ← ModuleReads.classify j inp
  -- The check also compares the verdict on the names the entries spell with the one on every name
  let r ← ModuleReads.classify j (inputs named?)
  unless r.reads == v.reads && r.changed? == v.changed? && r.rehash == v.rehash do
    throw <| IO.userError s!"read record check: {file}: the verdict on the names its entries spell differs from the \
      verdict on every handed name"
  checkRecordFilter "service" j inp v
  return v.reads

end Lake
