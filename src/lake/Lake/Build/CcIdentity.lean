/-
Copyright (c) 2026 Lean FRO. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Authors: Sami Jawhar
-/
module

prelude
public import Lake.Build.Job.Monad
import Init.While
import Init.Data.Array.QSort
import Init.Data.String.Search
import Init.Data.String.TakeDrop
import Init.Data.String.Legacy
import Std.Data.HashMap
import Lake.Util.IO
import Lake.Util.Proc
import Lake.Util.BuildSlots
import Lake.Build.Actions

/-! # C Compiler, Linker and Archiver Identity

The same C source and flags give different object bytes under another compiler, or under the same
compiler configured for another default target (e.g., a `gcc` whose default is
`-march=x86-64-v3`). So the trace of a C object includes an identity of the compiler that builds
it: its `--version` text, the bytes of its driver, the bytes of every program the driver runs for the
compile, and the macros it predefines for the arguments of the compile, which show the effective
target (`__AVX2__`, `__OPTIMIZE__`, ...). Likewise the trace of a link includes an identity of what
links it: the driver's `--version` text and bytes, and the bytes of every program the driver runs
for the link, with, for `gcc`'s `collect2`, every linker that `collect2` can run.

The driver itself says which programs it runs, and with which arguments: its `-###` output prints
each command it would run, with its specs files (`-specs=`), configuration files (Clang's `--config`,
and the ones it reads by default), `-B`, a target and any other option applied, and runs none of them
(`driverCommands`). Lake hashes the file of each command's program and of each plugin it loads, and
the command's arguments (`commandHash`), so that a specs file that keeps the programs and changes a
flag changes the identity. The arguments are the effective ones but for three kinds of path, which
are normalized (`normalizeProbeArgs`): the probe's temporary files and working directory (the probe
runs in a directory of its own, which is its temporary directory too, so every such path is under
it: `probeDir`), the file that stands for a link's inputs, and the toolchain's directory, which no
trace holds (the toolchain's files are in the trace by their bytes). A driver, program or plugin
whose file Lake cannot tell (a bare name on Windows, where the spawn searches other directories
before `PATH`, a name on no directory of `PATH`, or a file that does not exist) fails the identity,
and so the build: no trace holds a tool by its name alone. An identity does not depend on where the
compiler is installed or on the name it is run by. The trace of a static library includes the bytes
of the archiver that builds it (`addArchiverTrace`).

A Lake process computes a compiler's identity once per compiler, language, set of arguments and
toolchain directory, the macros once per set of arguments without the macro arguments, a linker's
once per driver, set of link options and toolchain directory, a driver's version and bytes once, and
the hash of each program file once. Probes for service mode's plain-key lookup have a time limit
(`runCompiler`) and their own memo entries.
-/

open System

namespace Lake

/-- The first of `files` that exists and is not a directory. -/
def findFile? (files : Array FilePath) : BaseIO (Option FilePath) := do
  for file in files do
    if (← file.pathExists) && !(← file.isDir) then
      return some file
  return none

/-- The file of the program `prog`, a bare name, on the search path `path` (`PATH`'s syntax), as `execvp` looks it
up. -/
def findOnPath? (prog : FilePath) (path : String) : BaseIO (Option FilePath) :=
  -- An empty `PATH` entry is the working directory
  findFile? <| (SearchPath.parse path).toArray.map fun dir =>
    if dir.toString.isEmpty then prog else dir / prog

/--
The file that the process spawn runs for the program `prog`, where Lake can tell: a name with a
directory part names a file (on Windows, with `.exe` added when it has no extension), and on POSIX
a bare name is looked up on Lake's own `PATH`, as `posix_spawnp` does for the spawn of a native
action. On Windows, a bare name is not resolved, because the spawn searches other directories before
`PATH`.
-/
def findProgram? (prog : FilePath) : BaseIO (Option FilePath) := do
  if prog.components.length > 1 then
    if Platform.isWindows && prog.extension.isNone then
      return ← findFile? #[prog.addExtension FilePath.exeExtension, prog]
    return ← findFile? #[prog]
  if Platform.isWindows then
    return none
  let some path ← IO.getEnv "PATH"
    | return none
  findOnPath? prog path

/--
The `PATH` on which a C compiler driver looks up the bare name of a program it runs: the one a native
action gets (`nativeSpawnArgs`), the `PATH` that `LAKE_CC_ENV` names, else `defaultNativePath`.
-/
def nativeSearchPath : BaseIO String := do
  return ((← ccEnv).find? (·.1 == "PATH")).elim defaultNativePath (·.2)

/--
The file of the program `prog` that a C compiler driver runs (a command of its `-###` output): a
name with a directory part names a file, and a bare name is looked up on the driver's `PATH`
(`nativeSearchPath`). Fails when Lake cannot tell the file: a bare name on Windows, or no such file.
-/
def resolveDriverProgram (prog : String) : ExceptT String BaseIO FilePath := do
  let path : FilePath := prog
  if path.components.length > 1 then
    let names := if Platform.isWindows && path.extension.isNone then
      #[path.addExtension FilePath.exeExtension, path] else #[path]
    match ← findFile? names with
    | some file => return file
    | none => throw s!"the program '{prog}' that the driver runs does not exist"
  if Platform.isWindows then
    throw s!"the driver runs '{prog}' by its bare name, whose file Lake cannot tell on Windows"
  match ← findOnPath? path (← nativeSearchPath) with
  | some file => return file
  | none => throw s!"the driver runs '{prog}', which is on no directory of its PATH"

/-- Hashes a file in chunks, so that a large compiler executable is never in memory whole. -/
def hashFileChunked (file : FilePath) : IO Hash := do
  let h ← IO.FS.Handle.mk file .read
  let mut hash := Hash.nil
  repeat
    let chunk ← h.read 1048576
    if chunk.isEmpty then
      break
    hash := hash.mix (.ofByteArray chunk)
  return hash

/-- Hashes the executable `file`. -/
def hashExecutable (file : FilePath) : ExceptT String BaseIO Hash := do
  match (← (hashFileChunked file).toBaseIO) with
  | .ok hash => return hash
  | .error e => throw s!"failed to read '{file}': {e}"

/--
How long each run of the C compiler with `timeLimited` (`runCompiler`) may take: 10 s, in
milliseconds. Service mode identifies the compiler only to look up a native output under the plain
route's key, so a compiler that does not answer by then makes the lookup a miss. A run that
identifies a compiler reads no source, and the lookup gives up on a shared cache that does not
answer after 7 s (`remoteReadLimits`).
-/
def ccLookupTimeLimitMs : Nat := 10 * 1000

/--
Waits until `child` has exited or the monotonic clock reaches `deadline` (in milliseconds), looking
every 20 ms, and returns its exit code if it has exited. No thread waits for the process: one that
waited for a process that never ends would keep Lake from exiting.
-/
partial def tryWaitUntil {cfg : IO.Process.StdioConfig} (child : IO.Process.Child cfg) (deadline : Nat) :
    IO (Option UInt32) := do
  if let some exitCode ← child.tryWait then
    return some exitCode
  if (← IO.monoMsNow) ≥ deadline then
    return none
  IO.sleep 20
  tryWaitUntil child deadline

/--
The text of `file` up to the size that the file has now, so that a process that still writes to it
cannot make the read go on.
-/
def readCurrentText (file : FilePath) : IO String := do
  let h ← IO.FS.Handle.mk file .read
  let bytes ← h.read (← file.metadata).byteSize.toUSize
  let some text := String.fromUTF8? bytes
    | throw <| IO.userError "its output is not UTF-8"
  return text

/-- `outputWithin` on Windows, with the output read from pipes. -/
def outputWithinPiped (args : IO.Process.SpawnArgs) (timeLimitMs : Nat) : IO IO.Process.Output := do
  let child ← spawnProc (inheritBuildLock := false)
    {args with stdin := .null, stdout := .piped, stderr := .piped}
  let deadline := (← IO.monoMsNow) + timeLimitMs
  let output ← IO.asTask (prio := .dedicated) do
    let stdout ← IO.asTask child.stdout.readToEnd .dedicated
    let stderr ← child.stderr.readToEnd
    let exitCode ← child.wait
    let stdout ← IO.ofExcept stdout.get
    return ({exitCode, stdout, stderr} : IO.Process.Output)
  if ← waitUntil output deadline then
    return ← IO.ofExcept output.get
  try child.kill catch _ => pure ()
  -- Gives the reader a moment to reap the process, but never waits on a process that still holds a pipe
  discard <| waitUntil output ((← IO.monoMsNow) + 1000)
  throw <| IO.userError s!"it did not end within {timeLimitMs / 1000} seconds, so Lake stopped it"

/--
Runs a process to completion as `outputProc` does, with no standard input, and gives up on it if it
has not exited `timeLimitMs` after it started: then Lake kills it and the run fails. It is spawned
without the workspace build lock (`spawnProc` with `inheritBuildLock := false`), which a process
that outlives Lake would keep.

On POSIX, the process runs in a session and process group of its own, and `/bin/sh` (whatever `PATH` holds) sends
its standard output and error to files in a new private temporary directory. Lake looks every 20 ms whether the
process has exited, and then reads the files up to the sizes they have at that time. At the time
limit, Lake sends `SIGKILL` to the process group (`IO.Process.Child.kill`). The run ends with the
process itself: a process that it leaves behind, in its process group or in another, may keep the
files open, but neither the run nor Lake's exit waits for it. However the run ends, Lake removes the
directory.

On Windows, there is no session, and the output is read from pipes (`outputWithinPiped`). At the
time limit, Lake kills the process alone. A process that the run started keeps the pipes open while
it runs: the thread that reads them stays blocked, and Lake's exit waits for it.
-/
def outputWithin (args : IO.Process.SpawnArgs) (timeLimitMs : Nat) : IO IO.Process.Output := do
  if Platform.isWindows then
    return ← outputWithinPiped args timeLimitMs
  let dir ← IO.FS.createTempDir
  try
    -- The directory, the program and its arguments are the script's positional parameters
    let script := "d=$1; shift; exec \"$@\" >\"$d/stdout\" 2>\"$d/stderr\""
    let child ← spawnProc (inheritBuildLock := false) {args with
      cmd := "/bin/sh", args := #["-c", script, "sh", dir.toString, args.cmd] ++ args.args
      stdin := .null, stdout := .null, stderr := .null, setsid := true}
    let deadline := (← IO.monoMsNow) + timeLimitMs
    if let some exitCode ← tryWaitUntil child deadline then
      let stdout ← readCurrentText (dir / "stdout")
      let stderr ← readCurrentText (dir / "stderr")
      return ({exitCode, stdout, stderr} : IO.Process.Output)
    -- Kills the process group (it may have ended in the meantime)
    try child.kill catch _ => pure ()
    -- Reaps the process, unless it does not end at once
    discard <| (tryWaitUntil child ((← IO.monoMsNow) + 1000)).toBaseIO
    throw <| IO.userError s!"it did not end within {timeLimitMs / 1000} seconds, so Lake stopped it"
  finally
    discard <| (removeDirAllIfExists dir).toBaseIO

/--
Runs the compiler `cc` with `args` (with no standard input) and returns its output. As every C
compiler command of a build, it runs in a build slot (`withBuildSlot`), and with a native action's
environment (`nativeSpawnArgs`), so that the identity is the compiler's as a compile runs it. With
`probeDir?`, it runs in that directory, which is its temporary directory too (`TMPDIR`, `TMP`,
`TEMP`), so that every temporary file and working-directory path a `-###` output names is under it
(`probeDir`, `normalizeProbeArgs`). With `timeLimited`, it runs with `outputWithin` and
`ccLookupTimeLimitMs`, whose time starts once it holds the slot. (Because of its own session,
a Ctrl-C that stops Lake does not reach it.)
-/
def runCompiler
  (cc : FilePath) (args : Array String) (probeDir? : Option FilePath := none) (timeLimited := false)
: BaseIO (Except IO.Error IO.Process.Output) := do
  let more := match probeDir? with
    | some d => #[("TMPDIR", some d.toString), ("TMP", some d.toString), ("TEMP", some d.toString)]
    | none => #[]
  let spawnArgs ← nativeSpawnArgs {cmd := cc.toString, args, cwd := probeDir?} more
  withBuildSlot ((do
    if timeLimited then
      let spawnArgs ← if Platform.isWindows || cc.components.length > 1 then pure spawnArgs else do
        -- The shell would otherwise look up the driver on the child's PATH instead of Lake's.
        let some driver ← findProgram? cc
          | throw <| IO.userError s!"cannot tell which file the driver '{cc}' runs"
        let driver ← if driver.isAbsolute then pure driver else pure ((← IO.Process.getCurrentDir) / driver)
        pure {spawnArgs with cmd := driver.toString}
      return ← outputWithin spawnArgs ccLookupTimeLimitMs
    if (← lendingWorkers.get) then outputLending spawnArgs else outputProc spawnArgs) : IO IO.Process.Output)
    |>.toBaseIO

/-- Runs the compiler `cc` with `args` (see `runCompiler`) and returns its standard output. -/
def captureCompiler
  (cc : FilePath) (args : Array String) (timeLimited : Bool)
: ExceptT String BaseIO String := do
  let cmd := " ".intercalate (cc.toString :: args.toList)
  match (← runCompiler cc args (timeLimited := timeLimited)) with
  | .error e =>
    throw s!"failed to execute '{cmd}': {e}"
  | .ok out =>
    if out.exitCode == 0 then
      return out.stdout
    let stderr := out.stderr.trimAscii
    let stderr := if stderr.isEmpty then "" else s!"\nstderr:\n{stderr}"
    throw s!"'{cmd}' exited with code {out.exitCode}{stderr}"

/-- The state of `parseDriverLine` after a prefix of a line. -/
structure DriverLineState where
  args : Array String := #[]
  cur : String := ""
  inArg : Bool := false
  quoted : Bool := false
  escaped : Bool := false

/-- `parseDriverLine`'s step for the next character `c`. -/
def DriverLineState.step (s : DriverLineState) (c : Char) : DriverLineState :=
  if s.escaped then
    {s with cur := s.cur.push c, escaped := false}
  else if s.quoted then
    if c == '\\' then {s with escaped := true}
    else if c == '"' then {s with quoted := false}
    else {s with cur := s.cur.push c}
  else if c == ' ' || c == '\t' || c == '\r' then
    if s.inArg then {s with args := s.args.push s.cur, cur := "", inArg := false} else s
  else if c == '"' then
    {s with quoted := true, inArg := true}
  else
    {s with cur := s.cur.push c, inArg := true}

/--
The arguments of one command line of a C compiler driver's `-###` output: each bare, or in double
quotes, inside which `\` escapes the next character (GCC quotes an argument with other characters
than letters, digits, `_`, `/`, `-` and `.`; Clang quotes every one).
-/
public def parseDriverLine (line : String) : Array String :=
  let s := line.foldl DriverLineState.step {}
  if s.inArg then s.args.push s.cur else s.args

/--
The commands of a C compiler driver's `-###` output `out`, each as its arguments: each line that
starts with a space (the driver's own lines do not), but Clang's ` (in-process)`, which marks the
next command as run inside the driver.
-/
public def parseDriverCommands (out : String) : Array (Array String) := Id.run do
  let mut cmds := #[]
  let lines := out.crlfToLf.split '\n' |>.toStringArray
  for line in lines do
    unless line.startsWith " " do continue
    if line.trimAscii.copy == "(in-process)" then continue
    let argv := parseDriverLine line
    unless argv.isEmpty do
      cmds := cmds.push argv
  return cmds

builtin_initialize probeDirRef : IO.Ref (Option FilePath) ← IO.mkRef none

/--
The directory of the driver's `-###` probes (`driverCommands`): `lake-cc-probe` in the system's temporary directory
(`TMPDIR`, else `TEMP`, else `TMP`, else `/tmp`), made once per Lake process. A probe writes no file into it; it only
names files there.
-/
def probeDir : ExceptT String BaseIO FilePath := do
  if let some d ← probeDirRef.get then return d
  let base := (← IO.getEnv "TMPDIR").getD <| (← IO.getEnv "TEMP").getD <| (← IO.getEnv "TMP").getD "/tmp"
  let dir := FilePath.mk base / "lake-cc-probe"
  match ← (IO.FS.createDirAll dir).toBaseIO with
  | .ok _ => probeDirRef.set (some dir); return dir
  | .error e => throw s!"failed to make the directory of the C compiler's probes '{dir}': {e}"

/-- Whether `c` can be part of a temporary file's name that a driver makes. -/
def isTempNameChar (c : Char) : Bool :=
  c.isAlphanum || c == '.' || c == '_' || c == '-' || c == '+'

/-- The state of `splitTempName` after a prefix of the text that follows the probe directory. -/
structure TempNameState where
  name : String := ""
  rest : String := ""
  inName : Bool := true
  first : Bool := true

/--
The text `part` that follows the probe directory in an argument, split after its separator into the temporary file's
name (the longest run of `isTempNameChar`) and the rest of the argument.
-/
def splitTempName (part : String) : String × String :=
  let s := part.foldl (init := ({} : TempNameState)) fun s c =>
    if s.first then {s with first := false}
    else if s.inName && isTempNameChar c then {s with name := s.name.push c}
    else {s with rest := s.rest.push c, inName := false}
  (s.name, s.rest)

/--
`s` with each path under the probe directory `dir` (`probeDir`) replaced by `<tmp>/N`, `N` the index of that path in
`seen` (a path met for the first time is added), and `dir` alone (the working directory) by `<tmp>`: the names of a
probe's temporary files differ from one run to the next, and its directory from one machine to the next, but which
arguments name the same temporary file is kept.
-/
def normalizeTempPaths (dir : String) (seen : Array String) (s : String) : String × Array String := Id.run do
  let parts := s.splitOn dir
  let some first := parts.head?
    | return (s, seen)
  let mut out := first
  let mut seen := seen
  for part in parts.drop 1 do
    if part.startsWith "/" || part.startsWith "\\" then
      let (name, rest) := splitTempName part
      let idx := match seen.idxOf? name with
        | some i => i
        | none => seen.size
      if idx == seen.size then
        seen := seen.push name
      out := out ++ s!"<tmp>/{idx}" ++ rest
    else
      out := out ++ "<tmp>" ++ part
  return (out, seen)

/--
The commands `cmds` of a probe's `-###` output, each with its arguments but the program normalized: every path under
the probe's directory `dir` made `<tmp>` (`normalizeTempPaths`), then every occurrence of each `(path, name)` of
`roots` made `name`, in their order (the file that stands for a link's inputs, then the toolchain's directory).
Nothing else is changed.
-/
def normalizeProbeArgs (dir : String) (roots : Array (String × String)) (cmds : Array (Array String)) :
    Array (Array String × Array String) := Id.run do
  let mut seen : Array String := #[]
  let mut out := #[]
  for argv in cmds do
    let mut args := #[]
    for arg in argv.extract 1 argv.size do
      let (arg, seen') := normalizeTempPaths dir seen arg
      seen := seen'
      args := args.push (roots.foldl (fun a (path, name) => if path.isEmpty then a else a.replace path name) arg)
    out := out.push (argv, args)
  return out

/--
The commands that the C compiler driver `cc` runs with the arguments `args`, from its `-###`
output, which applies its specs and configuration files and every option, and runs no command.
The driver runs in the probe's directory, which is its temporary directory too (`probeDir`). Each
command as its arguments and its arguments but the program normalized (`normalizeProbeArgs` with
`roots`). Fails if the driver fails or prints no command.
-/
def driverCommands (cc : FilePath) (args : Array String) (roots : Array (String × String))
    (timeLimited : Bool) : ExceptT String BaseIO (Array (Array String × Array String)) := do
  let dir ← probeDir
  let args := #["-###"] ++ args
  let cmd := " ".intercalate (cc.toString :: args.toList)
  match (← runCompiler cc args (some dir) timeLimited) with
  | .error e => throw s!"failed to execute '{cmd}': {e}"
  | .ok out =>
    unless out.exitCode == 0 do
      throw s!"'{cmd}' exited with code {out.exitCode}\nstderr:\n{out.stderr.trimAscii}"
    let cmds := parseDriverCommands (out.stdout ++ "\n" ++ out.stderr)
    if cmds.isEmpty then
      throw s!"'{cmd}' printed no command"
    return normalizeProbeArgs dir.toString roots cmds

/-- A table of results that each Lake process computes once per key. -/
abbrev IdentityMemo (κ : Type) [BEq κ] [Hashable κ] (α : Type := Hash) :=
  IO.Ref (Std.HashMap κ (Task (Except String α)))

/--
The task of the memoized result for `key`. The first caller of a missing key starts `compute` on a
dedicated thread, and no caller waits for it: a task-pool thread that waited would make Lean's task
manager start another worker, and every C object job of a build can ask before the first
computation ends.
-/
def IdentityMemo.task [BEq κ] [Hashable κ]
  (memo : IdentityMemo κ α) (key : κ) (compute : ExceptT String BaseIO α)
: BaseIO (Task (Except String α)) := do
  if let some task := (← memo.get)[key]? then
    return task
  let promise ← IO.Promise.new
  let new := promise.resultD (.error "the identity was not computed")
  let task? ← memo.modifyGet fun m =>
    match m[key]? with
    | some task => (some task, m)
    | none => (none, m.insert key new)
  if let some task := task? then
    return task
  discard <| BaseIO.asTask (prio := .dedicated) do promise.resolve (← compute.run)
  return new

builtin_initialize programMemo : IdentityMemo String ← IO.mkRef {}

/-- The hash of the bytes of the program file `file`, read once per Lake process and real path (a symbolic link and
its target, e.g., `/usr/bin/clang` and the `clang-21` it names, are read once). -/
def programHash (file : FilePath) : ExceptT String BaseIO Hash := do
  let real := (← (IO.FS.realPath file).toBaseIO).toOption.getD file
  ExceptT.mk <| IO.wait (← programMemo.task real.toString (hashExecutable real))

/--
The plugins that a command `argv` of a driver's `-###` output loads: the files that `-plugin` (the
linker's), `-load` (Clang's compiler's), `-fplugin=` and `-fpass-plugin=` name, and the absolute
paths that `-plugin-opt=` names (`gcc`'s `lto-wrapper`).
-/
def pluginArgs (argv : Array String) : Array String × Array String := Id.run do
  let mut plugins := #[]
  let mut opts := #[]
  let mut i := 1
  while h : i < argv.size do
    let arg := argv[i]
    if (arg == "-plugin" || arg == "-load") && i + 1 < argv.size then
      plugins := plugins.push argv[i + 1]!
      i := i + 2
    else
      if let some p := arg.dropPrefix? "-fplugin=" then
        plugins := plugins.push p.copy
      else if let some p := arg.dropPrefix? "-fpass-plugin=" then
        plugins := plugins.push p.copy
      else if let some p := arg.dropPrefix? "-plugin-opt=" then
        if (FilePath.mk p.copy).isAbsolute then
          opts := opts.push p.copy
      i := i + 1
  return (plugins, opts)

/--
The hash of the command `argv` of a driver's `-###` output, with its arguments but the program
normalized as `args` (`normalizeProbeArgs`): the bytes of its program (`resolveDriverProgram`), the
arguments, and the bytes of each plugin it loads (`pluginArgs`; a plugin's path must name a file,
and an absolute `-plugin-opt=` value is hashed when it names a file). With the files it hashed: the
tools of the command, which a native step's reuse checks against the toolchain's bundle.
-/
def commandHash (argv args : Array String) : ExceptT String BaseIO (Hash × Array FilePath) := do
  let some prog := argv[0]?
    | throw "an empty command"
  let progFile ← resolveDriverProgram prog
  let mut hash ← programHash progFile
  let mut tools := #[progFile]
  hash := hash.mix (.ofString ("\n".intercalate args.toList))
  let (plugins, opts) := pluginArgs argv
  for plugin in plugins do
    let path : FilePath := plugin
    unless path.components.length > 1 do
      throw s!"'{prog}' loads the plugin '{plugin}' by its bare name, whose file Lake cannot tell"
    let some file ← findFile? #[path]
      | throw s!"'{prog}' loads the plugin '{plugin}', which does not exist"
    hash := hash.mix (← programHash file)
    tools := tools.push file
  for opt in opts do
    if let some file ← findFile? #[FilePath.mk opt] then
      hash := hash.mix (← programHash file)
      tools := tools.push file
  return (hash, tools)

/--
The file that a `gcc`-style driver runs as `tool` (`-print-prog-name`), given its option arguments
`opts`. Such a driver prints the bare name of a tool it looks up on its `PATH` (with `bare`, Lake
looks it up there too: `nativeSearchPath`). Fails if the driver cannot be run.
-/
def findDriverTool?
  (cc : FilePath) (tool : String) (bare : Bool) (opts : Array String) (timeLimited : Bool)
: ExceptT String BaseIO (Option FilePath) := do
  let out ← match (← runCompiler cc (opts.push s!"-print-prog-name={tool}") (timeLimited := timeLimited)) with
    | .ok out => pure out
    | .error e => throw s!"failed to execute '{cc} -print-prog-name={tool}': {e}"
  let path : FilePath := out.stdout.trimAscii.copy
  if out.exitCode != 0 || path.toString.isEmpty || (!bare && path.components.length ≤ 1) then
    return none
  if path.components.length > 1 then
    return ← findFile? #[path]
  if Platform.isWindows then
    return none
  findOnPath? path (← nativeSearchPath)

/-- Whether the command `argv` of a driver's `-###` output runs `gcc`'s `collect2`. -/
def isCollect2 (argv : Array String) : Bool :=
  match argv[0]? >>= fun prog => (FilePath.mk prog).fileName with
  | some name => name == "collect2" || name == "collect2.exe"
  | none => false

/--
Every program that `gcc`'s `collect2`, run as the command `argv`, can run as the linker, as it looks
for one (`gcc/collect2.cc`), each with its role: the program that its last `--ld-path=` names; else
`real-ld` and `collect-ld` in the driver's program directories, the linker that its last `-fuse-ld=`
chooses (`ld.bfd`, `ld.gold`, `ld.lld`, `ld.mold`, else `ld`) there or on the `PATH`, each as the
driver `cc` with the link's options `opts` finds it (`-print-prog-name`), and, for a driver built
with a default linker (`-print-prog-name=ld` names a file), that file with the flavor's suffix. The
identity holds every one that exists, so that it holds the one `collect2` runs. Fails if none exists.
-/
def collect2Linkers
  (cc : FilePath) (opts argv : Array String) (timeLimited : Bool)
: ExceptT String BaseIO (Array (String × FilePath)) := do
  let mut ldPath? : Option String := none
  let mut flavor? : Option String := none
  for arg in argv do
    if let some p := arg.dropPrefix? "--ld-path=" then
      ldPath? := some p.copy
    else if let some f := arg.dropPrefix? "-fuse-ld=" then
      flavor? := some f.copy
  if let some p := ldPath? then
    return #[("ld-path", ← resolveDriverProgram p)]
  let ld := (flavor?.filter (!·.isEmpty)).elim "ld" fun flavor => s!"ld.{flavor}"
  let mut found := #[]
  for (role, bare) in #[("real-ld", false), ("collect-ld", false), (ld, true)] do
    if let some file ← findDriverTool? cc role bare opts timeLimited then
      found := found.push (role, file)
  if let some flavor := flavor?.filter (!·.isEmpty) then
    if let some default ← findDriverTool? cc "ld" (bare := false) opts timeLimited then
      if let some file ← findFile? #[FilePath.mk s!"{default}.{flavor}"] then
        found := found.push (s!"default.{flavor}", file)
  if found.isEmpty then
    throw s!"'{cc}' runs collect2, which finds no linker '{ld}'"
  return found

/-- Lines of Clang's `--version` text that name where it is installed. -/
def isInstallPathLine (line : String) : Bool :=
  line.startsWith "InstalledDir:" || line.startsWith "Configuration file:"

/--
The `--version` text of the compiler `cc` without what depends on where it is installed (see
`isInstallPathLine`) or on the name it is run by, with which GCC starts the text
(`cc (GCC) 15.2.0`, `gcc (GCC) 15.2.0`, ...; Clang's `clang version ...` names no invocation).
-/
def normalizeVersion (cc : FilePath) (version : String) : String :=
  let lines := version.crlfToLf.split '\n' |>.toStringArray |>.filter (!isInstallPathLine ·)
  let name := (cc.fileName.getD cc.toString) ++ " "
  let lines := lines.modify 0 fun line =>
    match line.dropPrefix? name with
    | some rest => if rest.copy.startsWith "version " then line else "<cc> " ++ rest.copy
    | none => line
  "\n".intercalate lines.toList

/--
The hash of the `--version` text of the driver `cc` and of its file (`findProgram?`), with that file.
Fails when Lake cannot tell the file (a bare name on Windows, a name on no directory of Lake's `PATH`,
no such file), as it fails for a program the driver runs: no identity holds a driver by its version
text alone.
-/
def computeDriverHash (cc : FilePath) (timeLimited : Bool) : ExceptT String BaseIO (Hash × Array FilePath) := do
  let version ← captureCompiler cc #["--version"] timeLimited
  let hash := Hash.ofString (normalizeVersion cc version)
  match ← findProgram? cc with
  | some file => return (hash.mix (← programHash file), #[file])
  | none => throw s!"cannot tell which file the driver '{cc}' runs"

builtin_initialize driverMemo : IdentityMemo (String × Bool) (Hash × Array FilePath) ← IO.mkRef {}

/-- `computeDriverHash`, once per Lake process, driver and time limit mode. -/
def driverHash (cc : FilePath) (timeLimited : Bool) : ExceptT String BaseIO (Hash × Array FilePath) := do
  ExceptT.mk <| IO.wait (← driverMemo.task (cc.toString, timeLimited) (computeDriverHash cc timeLimited))

/--
The hash of the compiler `cc` for a source of language `lang` compiled with `args` (all of them but
the input and output files): the driver's (`driverHash`), and that of each command the driver runs
for the compile (`commandHash`), as its `-###` output gives them for the source on standard input,
with the toolchain's directory `sysroot` normalized (`normalizeProbeArgs`); with the tools it hashed.
-/
def computeCompilerHash (cc : FilePath) (lang : String) (args : Array String) (sysroot : FilePath)
    (timeLimited : Bool) : ExceptT String BaseIO (Hash × Array FilePath) := do
  let (driver, driverFiles) ← driverHash cc timeLimited
  let mut hash := driver
  let mut tools := driverFiles
  let roots := #[(sysroot.toString, "<sysroot>")]
  for (argv, cmdArgs) in ← driverCommands cc (args ++ #["-x", lang, "-c", "-"]) roots timeLimited do
    let (h, files) ← commandHash argv cmdArgs
    hash := hash.mix h
    tools := tools ++ files
  return (hash, tools)

/--
The hash of what the C compiler driver `cc` runs to link with the options `opts` (all of the link's
arguments but its inputs and output file), for the input `input`, a file that stands for the link's
inputs in the driver's `-###` output (which names no output file): the driver's (`driverHash`), that
of each command the driver runs (`commandHash`, with `input` and the toolchain's directory `sysroot`
normalized), and, for `gcc`'s `collect2`, the bytes of every linker it can run (`collect2Linkers`);
with the tools it hashed.
-/
def computeLinkerHash (cc : FilePath) (opts : Array String) (input sysroot : FilePath)
    (timeLimited : Bool) : ExceptT String BaseIO (Hash × Array FilePath) := do
  let (driver, driverFiles) ← driverHash cc timeLimited
  let mut hash := driver
  let mut tools := driverFiles
  let roots := #[(input.toString, "<input>"), (sysroot.toString, "<sysroot>")]
  for (argv, cmdArgs) in ← driverCommands cc (opts.push input.toString) roots timeLimited do
    let (h, files) ← commandHash argv cmdArgs
    hash := hash.mix h
    tools := tools ++ files
    if isCollect2 argv then
      for (role, file) in ← collect2Linkers cc opts argv timeLimited do
        hash := hash.mix (.ofString role) |>.mix (← programHash file)
        tools := tools.push file
  return (hash, tools)

/--
Removes the macro definitions and removals (`-D`, `-U`) from compiler arguments.
They change no predefined macro but the one they name.
-/
def withoutMacroArgs (args : Array String) : Array String := Id.run do
  let mut kept := #[]
  let mut skipNext := false
  for arg in args do
    if skipNext then
      skipNext := false
    else if arg == "-D" || arg == "-U" then
      skipNext := true
    else if !(arg.startsWith "-D" || arg.startsWith "-U") then
      kept := kept.push arg
  return kept

/-- The hash of the macros the compiler `cc` predefines for `args` and source language `lang`. -/
def computeMacrosHash
  (cc : FilePath) (lang : String) (args : Array String) (timeLimited : Bool)
: ExceptT String BaseIO Hash := do
  -- `-` reads the (empty) standard input of `IO.Process.output`
  let out ← captureCompiler cc (args ++ #["-dM", "-E", "-x", lang, "-"]) timeLimited
  let lines := out.crlfToLf.split '\n' |>.filter (!·.isEmpty) |>.toStringArray
  return .ofString ("\n".intercalate (lines.qsort (· < ·)).toList)

builtin_initialize compilerMemo :
    IdentityMemo (String × String × Array String × String × Bool) (Hash × Array FilePath) ← IO.mkRef {}

builtin_initialize macrosMemo : IdentityMemo (String × String × Array String × Bool) ← IO.mkRef {}

builtin_initialize linkerMemo :
    IdentityMemo (String × Array String × String × String × Bool) (Hash × Array FilePath) ← IO.mkRef {}

/--
The language (`-x`) in which the C compiler driver `cc` compiles `srcFile`, among C, C++,
Objective-C and Objective-C++: the one its extension names (C for others), and the C++ variant
for a C++ driver (whose name contains `++`, e.g., `g++` or `clang++`).
-/
public def ccLanguage (cc srcFile : FilePath) : String :=
  let lang := match srcFile.extension with
    | some "cc" | some "cp" | some "cxx" | some "cpp" | some "CPP" | some "c++" | some "C" => "c++"
    | some "m" => "objective-c"
    | some "mm" => "objective-c++"
    | _ => "c"
  let name := cc.fileName.getD ""
  if name.replace "++" "" == name then lang
  else if lang == "c" then "c++"
  else if lang == "objective-c" then "objective-c++"
  else lang

/--
The task of the identity of the C compiler `cc` run with `args` on a source of language `lang`
(see the module docstring), with the toolchain's directory `sysroot` normalized in the commands'
arguments, and the tools it hashed, computed once per Lake process and `timeLimited` (`runCompiler`).
-/
def ccIdentityTask
  (cc : FilePath) (args : Array String) (lang : String) (sysroot : FilePath) (timeLimited : Bool)
: BaseIO (Task (Except String (Hash × Array FilePath))) := do
  let compiler ← compilerMemo.task (cc.toString, lang, args, sysroot.toString, timeLimited)
    (computeCompilerHash cc lang args sysroot timeLimited)
  let args := withoutMacroArgs args
  let macros ← macrosMemo.task (cc.toString, lang, args, timeLimited) (computeMacrosHash cc lang args timeLimited)
  return compiler.bind (sync := true) fun c =>
    macros.map (sync := true) fun m => do
      let (h, tools) ← c
      return (h.mix (← m), tools)

/--
**For internal use only.**
`job`, which produces the source file of a compile by the C compiler `cc` with the arguments
`args`, made to finish only once the identity of `cc` for that source is known, so that
`addCcTrace` (or `ccTrace` with the same `timeLimited`) in a job that continues it does not wait.
Its result, state and trace are `job`'s.
-/
public def withCcIdentity
  (cc : FilePath) (args : Array String) (sysroot : FilePath) (job : Job FilePath) (timeLimited := false)
: BaseIO (Job FilePath) := do
  let task ← BaseIO.bindTask (sync := true) job.task fun r => do
    let .ok srcFile _ := r | return .pure r
    return (← ccIdentityTask cc args (ccLanguage cc srcFile) sysroot timeLimited).map (sync := true) fun _ => r
  return {job with task}

/--
The trace that `addCcTrace` mixes in, with the tools it identifies, or why it could not identify the
C compiler. With `timeLimited`, a run that reaches `ccLookupTimeLimitMs` (`runCompiler`) fails.
-/
public def ccTrace (cc : FilePath) (args : Array String) (lang : String) (sysroot : FilePath)
    (timeLimited := false) : BaseIO (Except String (BuildTrace × Array FilePath)) := do
  return (← IO.wait (← ccIdentityTask cc args lang sysroot timeLimited)).map fun (hash, tools) =>
    (.ofHash hash s!"C compiler: {cc}", tools)

/--
Mixes the identity of the C compiler `cc` into the current job's trace, for a compile of a source
of language `lang` (see `ccLanguage`) with the arguments `args` (all of them but the input and
output files), with the toolchain's directory `sysroot`, and returns the tools it holds (the driver,
the programs it runs, their plugins), whose reuse the toolchain's native-tool bundle decides
(`Internal.nativeReuse`). The identity covers the programs the driver runs for those arguments and
their effective arguments (the driver's `-###` output, with only the probe's temporary and
working-directory paths and the toolchain's directory normalized: `normalizeProbeArgs`), and the
effect of `args` on the compiler's predefined macros (other than those `-D` and `-U` name), so an
argument kept out of the trace (e.g., a weak one) changes the trace when it changes those, as
`-march`, `-O0` or `-specs=` can. The build fails if the compiler cannot report its version, its
commands and its predefined macros, or if Lake cannot tell the file of the driver or of a program it
runs. The job should continue one made by `withCcIdentity`: then the identity is known and this does
not wait. Otherwise it waits for the identity on its thread.
-/
public def addCcTrace (cc : FilePath) (args : Array String) (lang : String) (sysroot : FilePath) :
    JobM (Array FilePath) := do
  match ← ccTrace cc args lang sysroot with
  | .ok (trace, tools) =>
    addTrace trace
    return tools
  | .error e => error s!"failed to identify the C compiler: {e}"

/--
The trace that `addLinkerTrace` mixes in, with the tools it identifies, or why it could not identify
the linker (`computeLinkerHash`). With `timeLimited`, a run that reaches `ccLookupTimeLimitMs`
(`runCompiler`) fails.
-/
public def linkerTrace (cc : FilePath) (opts : Array String) (input sysroot : FilePath)
    (timeLimited := false) : BaseIO (Except String (BuildTrace × Array FilePath)) := do
  let task ← linkerMemo.task (cc.toString, opts, input.toString, sysroot.toString, timeLimited)
    (computeLinkerHash cc opts input sysroot timeLimited)
  return (← IO.wait task).map fun (hash, tools) => (.ofHash hash s!"linker: {cc}", tools)

/--
Mixes the identity of what the C compiler driver `cc` runs to link with the options `opts` into the
current job's trace (see `computeLinkerHash`), and returns the tools it holds (the driver, the
programs it runs and their plugins, `collect2`'s linkers). `opts` is every argument of the link but
its inputs (objects and libraries) and its output file, `-shared` included for a shared library.
`input` is any file that exists, which stands for the link's inputs in the driver's probe: the link's
own inputs need not exist when the job replays its output. The identity holds the effective arguments
of each command the driver runs, with `input`, the toolchain's directory `sysroot` and the probe's
temporary paths normalized (`normalizeProbeArgs`): a specs file that changes a linker flag alone
changes it. The build fails if the driver cannot report its version and commands, or if Lake cannot
tell the file of the driver or of a program it runs, or `collect2` finds no linker.
-/
public def addLinkerTrace (cc : FilePath) (opts : Array String) (input sysroot : FilePath) :
    JobM (Array FilePath) := do
  match ← linkerTrace cc opts input sysroot with
  | .ok (trace, tools) =>
    addTrace trace
    return tools
  | .error e => error s!"failed to identify the linker: {e}"

/--
Mixes the bytes of the archiver `ar` into the current job's trace, and returns its file: the file
that the spawn of a static library's archive runs for it (`findProgram?`). The build fails if Lake
cannot tell that file (a bare name on Windows, or no such file), so that no trace holds an archiver
by its name alone.
-/
public def addArchiverTrace (ar : FilePath) : JobM (Array FilePath) := do
  let some file ← findProgram? ar
    | error s!"failed to identify the archiver: cannot tell which file '{ar}' runs"
  match ← (programHash file).run with
  | .ok hash =>
    addTrace (.ofHash hash s!"archiver: {ar}")
    return #[file]
  | .error e => error s!"failed to identify the archiver: {e}"
