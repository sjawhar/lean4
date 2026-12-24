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
import Std.Data.HashMap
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

The driver itself says which programs it runs: its `-###` output prints each command it would run,
with its specs files (`-specs=`), configuration files (Clang's `--config`, and the ones it reads by
default), `-B`, a target and any other option applied, and runs none of them (`driverCommands`).
Lake hashes the file of each command's program and of each plugin it loads (`commandHash`). A
program or plugin whose file Lake cannot tell (a bare name on Windows, where the spawn searches
other directories before `PATH`, or a file that does not exist) fails the identity, and so the
build: no trace holds a tool by its name alone. An identity does not depend on where the compiler is
installed or on the name it is run by. The trace of a static library includes the bytes of the
archiver that builds it (`addArchiverTrace`).

A Lake process computes a compiler's identity once per compiler, language and set of arguments, the
macros once per set of arguments without the macro arguments, a linker's once per driver and set of
link options, and the hash of each program file once.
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
Runs the compiler `cc` with `args` (with no standard input) and returns its output. As every C
compiler command of a build, it runs in a build slot (`withBuildSlot`), and with a native action's
environment (`nativeSpawnArgs`), so that the identity is the compiler's as a compile runs it.
-/
def runCompiler
  (cc : FilePath) (args : Array String)
: BaseIO (Except IO.Error IO.Process.Output) := do
  let spawnArgs ← nativeSpawnArgs {cmd := cc.toString, args}
  withBuildSlot (do
    if (← lendingWorkers.get) then outputLending spawnArgs else outputProc spawnArgs) |>.toBaseIO

/-- Runs the compiler `cc` with `args` and returns its standard output. -/
def captureCompiler (cc : FilePath) (args : Array String) : ExceptT String BaseIO String := do
  let cmd := " ".intercalate (cc.toString :: args.toList)
  match (← runCompiler cc args) with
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

/--
The commands that the C compiler driver `cc` runs with the arguments `args`, from its `-###`
output, which applies its specs and configuration files and every option, and runs no command.
Fails if the driver fails or prints no command.
-/
def driverCommands (cc : FilePath) (args : Array String) : ExceptT String BaseIO (Array (Array String)) := do
  let args := #["-###"] ++ args
  let cmd := " ".intercalate (cc.toString :: args.toList)
  match (← runCompiler cc args) with
  | .error e => throw s!"failed to execute '{cmd}': {e}"
  | .ok out =>
    unless out.exitCode == 0 do
      throw s!"'{cmd}' exited with code {out.exitCode}\nstderr:\n{out.stderr.trimAscii}"
    let cmds := parseDriverCommands (out.stdout ++ "\n" ++ out.stderr)
    if cmds.isEmpty then
      throw s!"'{cmd}' printed no command"
    return cmds

/-- A table of results that each Lake process computes once per key. -/
abbrev IdentityMemo (κ : Type) [BEq κ] [Hashable κ] :=
  IO.Ref (Std.HashMap κ (Task (Except String Hash)))

/--
The task of the memoized result for `key`. The first caller of a missing key starts `compute` on a
dedicated thread, and no caller waits for it: a task-pool thread that waited would make Lean's task
manager start another worker, and every C object job of a build can ask before the first
computation ends.
-/
def IdentityMemo.task [BEq κ] [Hashable κ]
  (memo : IdentityMemo κ) (key : κ) (compute : ExceptT String BaseIO Hash)
: BaseIO (Task (Except String Hash)) := do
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
The hash of the command `argv` of a driver's `-###` output: the bytes of its program
(`resolveDriverProgram`) and of each plugin it loads (`pluginArgs`; a plugin's path must name a
file, and an absolute `-plugin-opt=` value is hashed when it names a file).
-/
def commandHash (argv : Array String) : ExceptT String BaseIO Hash := do
  let some prog := argv[0]?
    | throw "an empty command"
  let mut hash ← programHash (← resolveDriverProgram prog)
  let (plugins, opts) := pluginArgs argv
  for plugin in plugins do
    let path : FilePath := plugin
    unless path.components.length > 1 do
      throw s!"'{prog}' loads the plugin '{plugin}' by its bare name, whose file Lake cannot tell"
    let some file ← findFile? #[path]
      | throw s!"'{prog}' loads the plugin '{plugin}', which does not exist"
    hash := hash.mix (← programHash file)
  for opt in opts do
    if let some file ← findFile? #[FilePath.mk opt] then
      hash := hash.mix (← programHash file)
  return hash

/--
The file that a `gcc`-style driver runs as `tool` (`-print-prog-name`), given its option arguments
`opts`. Such a driver prints the bare name of a tool it looks up on its `PATH` (with `bare`, Lake
looks it up there too: `nativeSearchPath`). Fails if the driver cannot be run.
-/
def findDriverTool?
  (cc : FilePath) (tool : String) (bare : Bool) (opts : Array String)
: ExceptT String BaseIO (Option FilePath) := do
  let out ← match (← runCompiler cc (opts.push s!"-print-prog-name={tool}")) with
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
  (cc : FilePath) (opts argv : Array String)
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
    if let some file ← findDriverTool? cc role bare opts then
      found := found.push (role, file)
  if let some flavor := flavor?.filter (!·.isEmpty) then
    if let some default ← findDriverTool? cc "ld" (bare := false) opts then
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

/-- The hash of the `--version` text of the driver `cc` and of its file, where Lake can tell it (`findProgram?`). -/
def computeDriverHash (cc : FilePath) : ExceptT String BaseIO Hash := do
  let version ← captureCompiler cc #["--version"]
  let hash := Hash.ofString (normalizeVersion cc version)
  match ← findProgram? cc with
  | some file => return hash.mix (← programHash file)
  | none => return hash

builtin_initialize driverMemo : IdentityMemo String ← IO.mkRef {}

/-- `computeDriverHash`, once per Lake process and driver. -/
def driverHash (cc : FilePath) : ExceptT String BaseIO Hash := do
  ExceptT.mk <| IO.wait (← driverMemo.task cc.toString (computeDriverHash cc))

/--
The hash of the compiler `cc` for a source of language `lang` compiled with `args` (all of them but
the input and output files): the driver's (`driverHash`), and that of each command the driver runs
for the compile (`commandHash`), as its `-###` output gives them for the source on standard input.
-/
def computeCompilerHash (cc : FilePath) (lang : String) (args : Array String) : ExceptT String BaseIO Hash := do
  let mut hash ← driverHash cc
  for cmd in ← driverCommands cc (args ++ #["-x", lang, "-c", "-"]) do
    hash := hash.mix (← commandHash cmd)
  return hash

/--
The hash of what the C compiler driver `cc` runs to link with the options `opts` (all of the link's
arguments but its inputs and output file), for the input `input`, a file that stands for the link's
inputs in the driver's `-###` output (which names no output file): the driver's (`driverHash`), that
of each command the driver runs (`commandHash`), and, for `gcc`'s `collect2`, the bytes of every
linker it can run (`collect2Linkers`).
-/
def computeLinkerHash (cc : FilePath) (opts : Array String) (input : FilePath) : ExceptT String BaseIO Hash := do
  let mut hash ← driverHash cc
  for cmd in ← driverCommands cc (opts.push input.toString) do
    hash := hash.mix (← commandHash cmd)
    if isCollect2 cmd then
      for (role, file) in ← collect2Linkers cc opts cmd do
        hash := hash.mix (.ofString role) |>.mix (← programHash file)
  return hash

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
  (cc : FilePath) (lang : String) (args : Array String)
: ExceptT String BaseIO Hash := do
  -- `-` reads the (empty) standard input of `IO.Process.output`
  let out ← captureCompiler cc (args ++ #["-dM", "-E", "-x", lang, "-"])
  let lines := out.crlfToLf.split '\n' |>.filter (!·.isEmpty) |>.toStringArray
  return .ofString ("\n".intercalate (lines.qsort (· < ·)).toList)

builtin_initialize compilerMemo : IdentityMemo (String × String × Array String) ← IO.mkRef {}

builtin_initialize macrosMemo : IdentityMemo (String × String × Array String) ← IO.mkRef {}

builtin_initialize linkerMemo : IdentityMemo (String × Array String × String) ← IO.mkRef {}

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
(see the module docstring), computed once per Lake process.
-/
def ccIdentityTask
  (cc : FilePath) (args : Array String) (lang : String)
: BaseIO (Task (Except String Hash)) := do
  let compiler ← compilerMemo.task (cc.toString, lang, args) (computeCompilerHash cc lang args)
  let args := withoutMacroArgs args
  let macros ← macrosMemo.task (cc.toString, lang, args) (computeMacrosHash cc lang args)
  return compiler.bind (sync := true) fun c =>
    macros.map (sync := true) fun m => return (← c).mix (← m)

/--
**For internal use only.**
`job`, which produces the source file of a compile by the C compiler `cc` with the arguments
`args`, made to finish only once the identity of `cc` for that source is known, so that
`addCcTrace` in a job that continues it does not wait. Its result, state and trace are `job`'s.
-/
public def withCcIdentity
  (cc : FilePath) (args : Array String) (job : Job FilePath)
: BaseIO (Job FilePath) := do
  let task ← BaseIO.bindTask (sync := true) job.task fun r => do
    let .ok srcFile _ := r | return .pure r
    return (← ccIdentityTask cc args (ccLanguage cc srcFile)).map (sync := true) fun _ => r
  return {job with task}

/--
Mixes the identity of the C compiler `cc` into the current job's trace, for a compile of a source
of language `lang` (see `ccLanguage`) with the arguments `args` (all of them but the input and
output files). The identity covers the programs the driver runs for those arguments, and the effect
of `args` on the compiler's predefined macros (other than those `-D` and `-U` name), not their text,
so an argument kept out of the trace (e.g., a weak one) changes the trace only if it changes those
programs or macros, as `-march`, `-O0` or `-specs=` can. The build fails if the compiler cannot
report its version, its commands and its predefined macros, or runs a program whose file Lake cannot
tell. The job should continue one made by `withCcIdentity`: then the identity is known and this does
not wait. Otherwise it waits for the identity on its thread.
-/
public def addCcTrace (cc : FilePath) (args : Array String) (lang : String) : JobM PUnit := do
  match (← IO.wait (← ccIdentityTask cc args lang)) with
  | .ok hash => addTrace <| .ofHash hash s!"C compiler: {cc}"
  | .error e => error s!"failed to identify the C compiler: {e}"

/--
Mixes the identity of what the C compiler driver `cc` runs to link with the options `opts` into the
current job's trace (see `computeLinkerHash`): every argument of the link but its inputs (objects and
libraries) and its output file, `-shared` included for a shared library. `input` is any file that
exists, which stands for the link's inputs in the driver's probe: the link's own inputs need not
exist when the job replays its output. The build fails if the driver cannot report its version and
commands, or runs a program whose file Lake cannot tell, or `collect2` finds no linker.
-/
public def addLinkerTrace (cc : FilePath) (opts : Array String) (input : FilePath) : JobM PUnit := do
  let task ← linkerMemo.task (cc.toString, opts, input.toString) (computeLinkerHash cc opts input)
  match (← IO.wait task) with
  | .ok hash => addTrace <| .ofHash hash s!"linker: {cc}"
  | .error e => error s!"failed to identify the linker: {e}"

/--
Mixes the bytes of the archiver `ar` into the current job's trace: the file that the spawn of a
static library's archive runs for it (`findProgram?`). The build fails if Lake cannot tell that file
(a bare name on Windows, or no such file), so that no trace holds an archiver by its name alone.
-/
public def addArchiverTrace (ar : FilePath) : JobM PUnit := do
  let some file ← findProgram? ar
    | error s!"failed to identify the archiver: cannot tell which file '{ar}' runs"
  match ← (programHash file).run with
  | .ok hash => addTrace <| .ofHash hash s!"archiver: {ar}"
  | .error e => error s!"failed to identify the archiver: {e}"
