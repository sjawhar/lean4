/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module
prelude
public import Lean.Data.Json.FromToJson
public import Std.Data.HashMap.Basic
public import Std.Data.HashSet.Basic
import Init.System.IO
import Init.Data.String.Search
import Init.Data.String.TakeDrop
import Init.Data.String.Legacy
import Lean.Util.Path
import Lean.Util.ToolchainDigest
import Lean.Util.RuntimeDigest

public section

/-!
The read record of a compile (`lean --reads=file`), format version 9 (`version`): every observation that the compile
made of the file system or of the machine's state through the runtime's primitives, its removals, renames, hard links,
rights and working directory changes included, as a dependency file records a compile's inputs (a C compiler's `-MD`),
less those that the toolchain's identity determines (`filterEntries`). Lake decides from it whether the compile gets
a key (`Lake.ModuleReads`): an observation the key determines is keyed, one of an object the compile itself allocated
is scratch, and any other leaves the module with no key.

Each entry is one distinct (spelling, operation, device, inode), with the phases that made it merged: the path as the
primitive got it, made absolute against the working directory; the operation: `open` (`IO.FS.Handle.mk` for reading),
`exists` (`System.FilePath.existsKind`, which returns only whether the object exists and its kind, as `pathExists` and
`isDir` ask, and the program's own file for `IO.appPath` and `Std.Internal.UV.System.exePath`, which for `lean` is a
file of the toolchain), `metadata`, `lstat` (`symlinkMetadata`), `realpath`, `samefile` (`isSameFile`, one entry per
path), `readdir`, `exec` (the program `IO.Process.spawn` runs; each `PATH` candidate it rejected is a failed `exists`),
`mmap` (`CompactedRegion.read`, which reads `.olean` files), `digest`
(`Lean.ModuleUsage.fileDigest`, `fileDigestStamped`, `readFileStamped`), `stamp` (`fileStamp`, `fileMode`, and
`fileDigestStamped` and `readFileStamped`, which return the file's stamp beside its digest or bytes), `statfs`
(`stampsFine`), `dlopen` (`Lean.loadDynlib`, `loadPlugin`; a name with no directory part, which the loader looks up on
its own search path, not in the working directory, as given, with no object; and each object the loader mapped after
the process started, the library and every one it pulled in or the C library loaded later, at the path it was mapped
from, with all its bytes, `Lean.ModuleUsage.loadedObjects`, whose `mapping` entry, state `unmatched`, is such an object
that matched no file at its path), `dlsearch` (each place the loader's search for such an object looked at, up to the
file it took, and that file at the path the loader opened it by, `Lean.ModuleUsage.loadedObjects`: state `absent`, a
`glibc-hwcaps` directory's entries as `list:` and its names, an object's kind, or a file with all its bytes; or, with
state `unbound` and the library's name, a search it could not bind), `create` (an allocation at a fixed name:
a write-mode open, `IO.FS.createDir`, `Lean.saveModuleData` of the name it writes, through a temporary file it renames
there, which the record leaves out; a write, an append or a save over a name that holds an object allocates nothing),
`mktemp` (an allocation at a random name: `IO.FS.createTempFile`, `createTempDir`), `remove` (`IO.FS.removeFile`),
`rmdir` (`IO.FS.removeDir`), `rename` (`IO.FS.rename`: its source, and its target where it failed), `link`
(`IO.FS.hardLink`: the original and the link's name), `chmod` (`IO.setAccessRights`) or `chdir`
(`IO.Process.setCurrentDir`, `Std.Internal.UV.System.chdir`, spelled against the working directory before the change),
each with the object it found
at the name before, or `system`, a query of the machine's state (`Std.Internal.UV.System.cpuInfo`, `uptime`, the memory
queries, `osHomedir`, `osGetPasswd`, `osGetGroup`, `osGetHostname`, `osUname`, `osGetPriority`, `osSetPriority`,
`Std.Net.interfaceAddresses`, `Std.Internal.UV.DNS.getAddrInfo` and `getNameInfo`), or `tcp` and `udp`, an operation on
a socket (`Std.Internal.UV.TCP.Socket` and `UDP.Socket`: a connect, bind, accept, send or receive, state `call`), whose
spelling is the function's name, or a read of the process's environment or working directory: `getenv` (`IO.getEnv`,
`Std.Internal.UV.System.osGetenv`: the variable's name, with the state `set` or `unset`, never its value), `environ`
(`Std.Internal.UV.System.osEnviron`: the name `(environment)`, state `set`) or `cwd` (`IO.currentDir`,
`IO.Process.getCurrentDir`, `Std.Internal.UV.System.cwd`: the working directory's path, state `dir`), each of which has
no object; the phases: the header's import (`h`: the import loader's own search and loads, once
per process, in `Lean.importModules`, before any imported code runs), compile-time code (`c`), or both; the object's
state as the operation found it (`absent`, or its kind, size, and modification and status-change times; for
`readdir`, `list:` and the names it returned, sorted, joined by `/`; `varied` if two observations of the entry that
allocated nothing found different states, such as two listings of one directory that returned different names); the
device and inode of the object it reached,
from the descriptor where it opened one, empty if it failed; whether the operation allocated the object (`1`, for
`create` and `mktemp` only: the name was absent and the allocation succeeded); and, for an `open` or a `digest`, the
bytes that reads through its handle handed back, from the start of the file, as `<count>:<FNV-1a 64, 16 hex digits>`
(`digest`), `varied` if two handles of the same object read different bytes or one wrote, rewound, truncated or tried a
lock that can fail (`tryLock`, which observes other processes' locks), and empty otherwise.

Not recorded: a raw system call (e.g., in a precompiled extern), which is code written to evade the record, what a
program the compile runs does, past the program's own file, during the header's import only, Lean's search for a
module on the search path (`Lean.SearchPath.withoutReadRecord`), and what the question records' writers read once the
compile's outputs are written (`mark`).
-/

namespace Lean.ReadRecord

/-- The format version of a read record file; Lake reads a record of any other version, or none, as unknown. Version 9
holds the loader's searches for the objects it mapped after the process started (`dlsearch`), which version 8 did not,
so a record of version 8 may keep a compile whose plugin's dependency a library put earlier on the loader's search path
would replace. Version 8 held observations that version 7 did not record: a TCP or UDP operation (`tcp`, `udp`), and
an object the dynamic loader mapped after the process started (a `dlopen` of each library a load pulled in, with its
bytes, or a `mapping` that could not be matched to its file); and its writer keeps every observation of a toolchain
path but the import loader's own loads of the files the toolchain's manifest lists (`filterEntries`). -/
def version : Nat := 9

/-- Starts the read record of this process; before it, the runtime records nothing. -/
@[extern "lean_io_start_read_record"]
opaque start : IO Unit

/--
Each observation so far, sorted, as `#[spelling, op, phases, state, dev, ino, created, read]` (see the module doc);
recording goes on.
-/
@[extern "lean_io_take_read_record"]
opaque take : IO (Array (Array String))

/-- FNV-1a 64 over the first `n` bytes of `bytes`: the hash in an entry's `read` (`<count>:<hash, 16 hex digits>`). -/
@[extern "lean_read_record_digest"]
opaque digest (bytes : @& ByteArray) (n : USize) : UInt64

/--
The operations by which the import loader's own loads (phase `h` alone) of a file of the toolchain's manifest are keyed
by the toolchain's identity (`toolchainLoad`): an existence check, an open, an `mmap`, a `dlopen` and an `exec`.
Every other observation of a toolchain path stays in the record: one by compile-time code, which Lake checks against
the file's bytes as it checks any other file's (`Lake.ReadCheck`), since the compiler's identity is of normalized bytes
and covers no file of Lake; one of a file the manifest does not list; and a `metadata`, `lstat`, `realpath`, `samefile`,
`stamp`, `statfs` or `readdir`, which leaves the compile with no key: a toolchain install's modification times, real
paths and listings differ between machines with the same toolchain.
-/
def toolchainKeyedOps : Array String := #["exists", "open", "mmap", "dlopen", "exec"]

/--
`path` (absolute) lexically normalized as Lake normalizes a recorded spelling (`Lake.normalizePath`): `.` and empty
components dropped, and each `..` cancelled against the component before it; `none` for a `..` with no component
before it to cancel.
-/
def normalizePath (path : String) : Option String := Id.run do
  let mut out : Array String := #[]
  for c in path.splitOn "/" do
    if c == "" || c == "." then continue
    if c == ".." then
      if out.isEmpty then return none
      out := out.pop
    else
      out := out.push c
  let body := "/".intercalate out.toList
  return some (if path.startsWith "/" then "/" ++ body else body)

/-- Whether the normalized `path` is the normalized `dir` or under it. -/
def isUnder (dir path : String) : Bool :=
  path == dir || path.startsWith (if dir.endsWith "/" then dir else dir ++ "/")

/--
The files of the toolchain at `sysroot` that its manifest (`Lean.Toolchain.manifestFile`) lists, by their real paths
(normalized); empty if the manifest cannot be read.
-/
def listedFiles (sysroot : System.FilePath) : IO (Std.HashSet String) := do
  let some root := (← (IO.FS.realPath sysroot).toBaseIO).toOption.bind (normalizePath ·.toString) | return {}
  let .ok m ← Lean.Toolchain.readManifest sysroot | return {}
  return m.paths.foldl (init := {}) fun s p => s.insert (if root == "/" then "/" ++ p else root ++ "/" ++ p)

/-- The normalized real path of `path`: its directory's (`IO.FS.realPath`, once per directory in `dirs`) and its own
name, unless it is itself a link, whose target is resolved; `none` if it has none (e.g., it does not exist). -/
def realPathVia (dirs : IO.Ref (Std.HashMap String (Option String))) (path : String) : IO (Option String) := do
  let fp := System.FilePath.mk path
  let some parent := fp.parent | return none
  let some name := fp.fileName | return none
  let dir? ← match (← dirs.get)[parent.toString]? with
    | some d => pure d
    | none => do
      let d := (← (IO.FS.realPath parent).toBaseIO).toOption.bind fun r => normalizePath r.toString
      dirs.modify (·.insert parent.toString d)
      pure d
  let some dir := dir? | return none
  let .ok m ← fp.symlinkMetadata.toBaseIO | return none
  match m.type with
  | .symlink => return (← (IO.FS.realPath fp).toBaseIO).toOption.bind fun r => normalizePath r.toString
  | _ => return some (if dir == "/" then "/" ++ name else dir ++ "/" ++ name)

/--
The toolchain's directories, the record's `sysroot` and `libDir`: each lexically normalized as spelled, with its own
real path, normalized; a directory whose real path is unknown is left out.
-/
def toolchainRoots (sysroot libDir : String) : IO (Array (String × String)) :=
  #[sysroot, libDir].filterMapM fun (d : String) => do
    let some spelled := normalizePath d | return none
    let real? := (← (IO.FS.realPath (System.FilePath.mk d)).toBaseIO).toOption.bind (normalizePath ·.toString)
    let some real := real? | return none
    return some (spelled, real)

/--
Whether a path whose normalized spelling is `spelled` and whose normalized real path is `real` lies in the toolchain:
its spelling under one of `roots`' directories (`toolchainRoots`) and its real path under the real path of that same
directory. A spelling under the `sysroot` whose real path is under the `libDir`'s real path only (a `libDir` that is a
link out of the `sysroot`) does not.
-/
def underToolchain (roots : Array (String × String)) (spelled real : String) : Bool :=
  roots.any fun (s, r) => isUnder s spelled && isUnder r real

/--
Whether `entry` (`#[spelling, op, phases, state, dev, ino, created, read]`) is a load that the record leaves out when its
spelling's real path is one the toolchain's manifest lists (`toolchainReal?`, `filterEntries`): an observation that
Lake keys by the toolchain's identity, given that the record names the toolchain Lake runs (`Lake.ModuleReads.classify`
refuses a record that names another): a load by the import loader alone (phase `h`), by an operation of
`toolchainKeyedOps` that allocated nothing, of an object the compile reached (a device: one it did not reach has no real
path, and the filter does not look it up, so that its own lookups, which the record's test hook `LEAN_TEST_HOLD_AFTER`
also sees, observe only objects that exist).
-/
def toolchainLoad (entry : Array String) : Bool :=
  entry[2]? == some "h" && entry[6]? != some "1" && toolchainKeyedOps.contains (entry[1]?.getD "") &&
    !(entry[4]?.getD "").isEmpty

/--
For the spelling of a `toolchainLoad`, the real path (normalized) that the toolchain's manifest must list for the record
to leave the load out, or `none` when the record keeps it whatever the manifest lists: its path must be in the toolchain
(`underToolchain`: its spelling, lexically normalized, under one of `roots`, the record's own `sysroot` and `libDir`, and
its real path, that of the spelling as the compile gave it, under that directory's real path). A spelling that leaves the
toolchain by `..` or through a link in it stays in the record, as does one whose real path is unknown.
-/
def toolchainReal? (roots : Array (String × String)) (dirs : IO.Ref (Std.HashMap String (Option String)))
    (spelling : String) : IO (Option String) := do
  let some p := normalizePath spelling | return none
  unless roots.any (isUnder ·.1 p) do return none
  let some real ← realPathVia dirs spelling | return none
  return if underToolchain roots p real then some real else none

/--
Of `reals` (normalized real paths), those that the manifest of the toolchain at `sysroot` lists, as `listedFiles` gives
them (each the toolchain's normalized real path, then `/` and a listed path), asked of the manifest in one read with no
set of every listed file (`Lean.Toolchain.manifestExact?`); none if the manifest cannot be read.
-/
def listedOf (sysroot : String) (reals : Array String) : IO (Std.HashSet String) := do
  if reals.isEmpty then return {}
  let sysroot : System.FilePath := sysroot
  let some root := (← (IO.FS.realPath sysroot).toBaseIO).toOption.bind (normalizePath ·.toString) | return {}
  let mut asked : Array String := #[]
  let mut rels : Array String := #[]
  for real in reals do
    unless isUnder root real && real != root do continue
    asked := asked.push real
    rels := rels.push (if root == "/" then (real.drop 1).toString else (real.drop (root.length + 1)).toString)
  if rels.isEmpty then return {}
  let some exact ← Lean.Toolchain.manifestExact? (sysroot / Lean.Toolchain.manifestFile) rels | return {}
  return (asked.zip exact).foldl (init := {}) fun s (real, x?) => if x?.isSome then s.insert real else s

/--
Whether the record leaves out `entry` by the handed rule (`lean --reads-handed`, a compile on the build service): a load
in the header phase only (`h`) of one of `handed`, the import artifacts the request handed the action (the setup's
`importArts`, normalized against the working directory), that allocated nothing and read no varied bytes: an existence
check, or an open, `mmap`, `digest`, `dlopen` or `exec` that reached an object. Lake keys such a load on the service by
its name alone (`Lake.ModuleReads.classify`: the input root holds a handed name's bytes by their digest, which the
action's key holds); locally the load stays in the record, which Lake checks against the object it hashed.
-/
def keyedAsHanded (handed : Std.HashSet String) (entry : Array String) : Bool :=
  entry[2]? == some "h" && entry[6]? != some "1" && entry[7]? != some "varied" &&
    (match entry[1]?.getD "" with
     | "exists" => true
     | "open" | "mmap" | "digest" | "dlopen" | "exec" => !(entry[4]?.getD "").isEmpty
     | _ => false) &&
    (normalizePath (entry[0]?.getD "")).any handed.contains

/--
A planted defect of the record's filter, for its tests' controls (`LEAN_READ_RECORD_PLANT`), never set in a real
build: `toolchain` leaves out every observation under the toolchain; `prefix` leaves out each observation of an
operation of `toolchainKeyedOps` whose spelling begins with the record's `sysroot` or `libDir`, as written, without
normalizing it or reading its real path; `root` also leaves out the first observation under the working directory that
the filter keeps; `handedLocal` applies the handed rule (`keyedAsHanded`) to a compile that `lean --reads-handed` did
not ask it for (a local one), and does not say so in `filtered`.
-/
inductive Plant where
  | none | toolchain | «prefix» | root | handedLocal
  deriving BEq

/-- The planted defect `LEAN_READ_RECORD_PLANT` names (`Plant`). -/
def Plant.ofEnv (v : Option String) : Plant :=
  match v with
  | some "toolchain" => .toolchain
  | some "prefix" => .prefix
  | some "root" => .root
  | some "handed-local" => .handedLocal
  | _ => .none

/--
The observations `reads` of a record whose working directory is `cwd` and whose toolchain is `sysroot` and `libDir`,
less those it leaves out, in their order: each `toolchainLoad` whose real path (`toolchainReal?`, once per spelling) the
toolchain's manifest lists (`listed?`, by default asked of the manifest for those paths alone, `listedOf`), and with
`handed?`, the import artifacts the request handed a compile on the build service (`keyedAsHanded`); with a planted
defect (`Plant`), less others too. With them, the fields under which it left observations out (`filtered`), in the order
`libDir`, `sysroot`, `handed`: an observation under the `libDir` (its spelling, normalized) counts under the `libDir`,
any other of the toolchain under the `sysroot`; `handed` is listed whenever `handed?` is given.
-/
def filterEntries (cwd sysroot libDir : String) (reads : Array (Array String)) (plant := Plant.none)
    (handed? : Option (Std.HashSet String) := none) (listed? : Option (Std.HashSet String) := none) :
    IO (Array (Array String) × Array String) := do
  let roots ← toolchainRoots sysroot libDir
  let lib? := normalizePath libDir
  let dirs ← IO.mkRef ({} : Std.HashMap String (Option String))
  let mut memo : Std.HashMap String (Option String) := {}
  let mut reals : Array (Option String) := Array.emptyWithCapacity reads.size
  for e in reads do
    let spelling := e[0]?.getD ""
    if plant == .toolchain || plant == .prefix || !toolchainLoad e || handed?.any (keyedAsHanded · e) then
      reals := reals.push none
      continue
    match memo[spelling]? with
    | some r => reals := reals.push r
    | none =>
      let r ← toolchainReal? roots dirs spelling
      memo := memo.insert spelling r
      reals := reals.push r
  let listed ← match listed? with
    | some l => pure l
    | none => listedOf sysroot (memo.fold (init := #[]) fun acc _ r => r.elim acc acc.push)
  let mut kept := #[]
  let mut underLib := false
  let mut underSys := false
  for (e, real?) in reads.zip reals do
    let spelling := e[0]?.getD ""
    if let some handed := handed? then
      if keyedAsHanded handed e then continue
    let drop := match plant with
      | .toolchain => (normalizePath spelling).any fun p => roots.any (isUnder ·.1 p)
      | .prefix => toolchainKeyedOps.contains (e[1]?.getD "") &&
          #[sysroot, libDir].any fun (d : String) => spelling.startsWith d
      | _ => real?.any listed.contains
    if drop then
      if (lib?.bind fun l => (normalizePath spelling).map (isUnder l)).getD false then underLib := true
      else underSys := true
    else kept := kept.push e
  let filtered := (if underLib then #["libDir"] else #[]) ++ (if underSys then #["sysroot"] else #[]) ++
    (if handed?.isSome && plant != .handedLocal then #["handed"] else #[])
  if plant != .root then return (kept, filtered)
  let some root := normalizePath cwd | return (kept, filtered)
  match kept.findIdx? fun e => (normalizePath (e[0]?.getD "")).any (isUnder root ·) with
  | some i => return (kept.eraseIdx! i, filtered)
  | none => return (kept, filtered)

/-- The observations of the last `mark`, which `write` records in place of all of them. -/
builtin_initialize markedReads : IO.Ref (Option (Array (Array String))) ← IO.mkRef none

/--
Ends the compile's observations: `write` records those made before the last call, and none made after it.
`Lean.Elab.runFrontend` calls it after the last output, before the question records' writers, whose own reads are not
the compile's (the `.qtrace` writer reads the toolchain's manifest). A call by compile-time code changes nothing: the
frontend's call comes after it.
-/
def mark : IO Unit := do
  markedReads.set (some (← take))

/--
Writes the read record so far to `file`: `{"version": version, "cwd": …, "sysroot": …, "libDir": …, "filtered":
[field, …], "reads": [[spelling, op, phases, state, dev, ino, created, read], …]}`, with the working directory (on the
build service, the action's input root) and the toolchain directory and library directory this `lean` runs from
(`getBuildDir`, `getLibDir`), less the observations that the toolchain's identity determines (`filterEntries`), and,
with `handed` (`lean --reads-handed`, a compile on the build service), the header loads of the import artifacts the
request handed, `imports` (the setup's `importArts`, `keyedAsHanded`), with the fields of what it left out
(`filtered`: `libDir`, `sysroot`, `handed`); with `LEAN_READ_RECORD_FULL=1`, every observation and an empty
`filtered`, for the check that compares Lake's verdict on both (`LAKE_READS_CHECK`). The observations are those up to
the last `mark`, else taken first, so that the writer's own lookups (`getBuildDir` takes the real path of `lean`'s
directory) are not among them.
-/
def write (file : System.FilePath) (imports : Array System.FilePath := #[]) (handed := false) : IO Unit := do
  -- With the objects the loader mapped after startup, which the record holds whether or not it had started when they
  -- loaded (a plugin loads before it)
  let marked ← markedReads.get
  let reads := (← marked.elim take pure) ++ (← ModuleUsage.loadedObjects)
  let sysroot ← getBuildDir
  let libDir ← getLibDir sysroot
  let cwd ← IO.currentDir
  let full := (← IO.getEnv "LEAN_READ_RECORD_FULL") == some "1"
  let plant := Plant.ofEnv (← IO.getEnv "LEAN_READ_RECORD_PLANT")
  -- The planted defect applies the handed rule to a compile that did not ask for it (`Plant.handedLocal`)
  let handedSet? := if handed || plant == .handedLocal then
      some <| imports.foldl (init := ({} : Std.HashSet String)) fun s p =>
        match normalizePath (if p.isAbsolute then p else cwd / p).toString with
        | some n => s.insert n
        | none => s
    else none
  let (reads, filtered) ← if full then pure (reads, (#[] : Array String)) else
    filterEntries cwd.toString sysroot.toString libDir.toString reads plant handedSet?
  IO.FS.writeFile file <| Json.compress <| Json.mkObj
    [("version", toJson version), ("cwd", toJson cwd.toString), ("sysroot", toJson sysroot.toString),
     ("libDir", toJson libDir.toString), ("filtered", toJson filtered), ("reads", toJson reads)]

end Lean.ReadRecord
