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

/-! # C Compiler and Linker Identity

The same C source and flags give different object bytes under another compiler, or under the same
compiler configured for another default target (e.g., a `gcc` whose default is
`-march=x86-64-v3`). So the trace of a C object includes an identity of the compiler that builds
it: its `--version` text, the bytes of its executables that Lake can find (the driver and, for a
`gcc`-style driver, its compiler proper and assembler), and the macros it predefines for the
arguments of the compile, which show the effective target (`__AVX2__`, `__OPTIMIZE__`, ...).
Likewise the trace of a link includes an identity of what links it: the driver's `--version` text
and executable, `gcc`'s `collect2`, and the linker that the link's arguments choose and the driver
finds. An identity does not depend on where the compiler is installed or on the name it is run by.
A Lake process computes the compiler's once per compiler and language, the macros once per set of
arguments, and the linker's once per driver, linker and program search arguments.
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

/--
The file that a `gcc`-style driver runs as `tool` (`-print-prog-name`), given the arguments
`search` that choose where it looks (`programSearchArgs`). Such a driver prints the bare name of a
tool it looks up on its `PATH` (with `bare`, Lake looks it up there too: `nativeSearchPath`), and
Clang prints a bare `cc1`, which it runs within itself. Fails if the driver cannot be run.
-/
def findDriverTool?
  (cc : FilePath) (tool : String) (bare : Bool) (search : Array String := #[])
: ExceptT String BaseIO (Option FilePath) := do
  let out ← match (← runCompiler cc (search.push s!"-print-prog-name={tool}")) with
    | .ok out => pure out
    | .error e => throw s!"failed to execute '{cc} -print-prog-name={tool}': {e}"
  let path : FilePath := out.stdout.trimAscii.copy
  if out.exitCode != 0 || path.toString.isEmpty || (!bare && path.components.length ≤ 1) then
    return none
  if path.components.length > 1 then
    return ← findProgram? path
  if Platform.isWindows then
    return none
  findOnPath? path (← nativeSearchPath)

/-- The compiler proper that a `gcc`-style driver runs for a source of language `lang`. -/
def compilerProper (lang : String) : String :=
  match lang with
  | "c++" => "cc1plus"
  | "objective-c" => "cc1obj"
  | "objective-c++" => "cc1objplus"
  | _ => "cc1"

/--
The executables of the compiler `cc` for a source of language `lang` that Lake can find, given the
program search arguments `search` (`programSearchArgs`): the driver and, if its compiler proper is a
separate file, that file and the assembler (`as`).
-/
def findCompilerExecutables
  (cc : FilePath) (lang : String) (search : Array String)
: ExceptT String BaseIO (Array FilePath) := do
  let driver := (← findProgram? cc).toArray
  let some proper ← findDriverTool? cc (compilerProper lang) (bare := false) search
    | return driver
  return driver.push proper ++ (← findDriverTool? cc "as" (bare := true) search).toArray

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
The arguments among `args` that choose where a C compiler driver finds the programs it runs: `-B`
(its directory joined or next), `--prefix`, a target (`--target=`, `-target`), a GCC installation
(`--gcc-toolchain=`, `--gcc-install-dir=`) and `-no-canonical-prefixes`, in their order.
-/
public def programSearchArgs (args : Array String) : Array String := Id.run do
  let mut out := #[]
  let mut i := 0
  while h : i < args.size do
    let arg := args[i]
    if (arg == "-B" || arg == "--prefix" || arg == "-target") && i + 1 < args.size then
      out := out.push arg |>.push args[i + 1]!
      i := i + 2
    else
      if arg.startsWith "-B" || arg.startsWith "--prefix=" || arg.startsWith "--target=" ||
          arg.startsWith "--gcc-toolchain=" || arg.startsWith "--gcc-install-dir=" ||
          arg == "-no-canonical-prefixes" then
        out := out.push arg
      i := i + 1
  return out

/-- The hash of the compiler `cc` for language `lang`, with the program search arguments `search`
(`programSearchArgs`): its `--version` text and executables. -/
def computeCompilerHash (cc : FilePath) (lang : String) (search : Array String) : ExceptT String BaseIO Hash := do
  let version ← captureCompiler cc #["--version"]
  let mut hash := Hash.ofString (normalizeVersion cc version)
  for exe in (← findCompilerExecutables cc lang search) do
    hash := hash.mix (← hashExecutable exe)
  return hash

/--
The program that a C compiler driver runs to link with the arguments `args`, as `gcc` and Clang
choose it: the path that the last `--ld-path=` names; else the linker that the last `-fuse-ld=`
names, a path or a flavor (`lld` runs `ld.lld`, or `ld64.lld` on macOS; `bfd`, `gold` and `mold`
run `ld.bfd`, `ld.gold` and `ld.mold`); else `ld`.
-/
public def linkerProgram (args : Array String) : String := Id.run do
  let mut path? : Option String := none
  let mut fuse? : Option String := none
  for arg in args do
    if let some p := arg.dropPrefix? "--ld-path=" then
      path? := some p.copy
    else if let some f := arg.dropPrefix? "-fuse-ld=" then
      fuse? := some f.copy
  if let some p := path? then
    return p
  match fuse? with
  | some f =>
    if f.isEmpty then "ld"
    else if f.contains '/' then f
    else if Platform.isOSX && f == "lld" then "ld64.lld"
    else s!"ld.{f}"
  | none => "ld"

/--
The hash of what the C compiler driver `cc` runs to link with the program search arguments `search`
(`programSearchArgs`) and the linker `linker` (`linkerProgram`): the driver's `--version` text and
executable, `gcc`'s `collect2`, which runs the linker, and the linker's executable. A linker that
the driver does not find fails, as the link would (on Windows, where Lake does not look a bare name
up, its name alone is hashed).
-/
def computeLinkerHash (cc : FilePath) (search : Array String) (linker : String) : ExceptT String BaseIO Hash := do
  let version ← captureCompiler cc #["--version"]
  let mut hash := Hash.ofString (normalizeVersion cc version)
  for exe in (← findProgram? cc).toArray do
    hash := hash.mix (← hashExecutable exe)
  if let some collect2 ← findDriverTool? cc "collect2" (bare := false) search then
    hash := hash.mix (← hashExecutable collect2)
  let mut found : Option FilePath := none
  if linker.contains '/' then
    found ← findProgram? ⟨linker⟩
  else
    found ← findDriverTool? cc linker (bare := true) search
  match found with
  | some ld => return hash.mix (.ofString linker) |>.mix (← hashExecutable ld)
  | none =>
    if Platform.isWindows then return hash.mix (.ofString linker)
    throw s!"'{cc}' finds no linker '{linker}'"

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
  let search := programSearchArgs args
  let compiler ← compilerMemo.task (cc.toString, lang, search) (computeCompilerHash cc lang search)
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
output files). The identity covers the effect of `args` on the compiler's predefined macros (other
than those `-D` and `-U` name), not their text, so an argument kept out of the trace (e.g., a weak
one) changes the trace only if it changes those macros, as `-march` or `-O0` do. The build fails if
the compiler cannot report its version and predefined macros. The job should continue one made by
`withCcIdentity`: then the identity is known and this does not wait. Otherwise it waits for the
identity on its thread.
-/
public def addCcTrace (cc : FilePath) (args : Array String) (lang : String) : JobM PUnit := do
  match (← IO.wait (← ccIdentityTask cc args lang)) with
  | .ok hash => addTrace <| .ofHash hash s!"C compiler: {cc}"
  | .error e => error s!"failed to identify the C compiler: {e}"

/--
Mixes the identity of what the C compiler driver `cc` runs to link with the arguments `args` (all of
them but the output file) into the current job's trace (see `computeLinkerHash`): `args` choose the
linker (`linkerProgram`) and where the driver finds it (`programSearchArgs`). The build fails if the
driver cannot report its version, or finds no linker.
-/
public def addLinkerTrace (cc : FilePath) (args : Array String) : JobM PUnit := do
  let linker := linkerProgram args
  let search := programSearchArgs args
  let task ← linkerMemo.task (cc.toString, search, linker) (computeLinkerHash cc search linker)
  match (← IO.wait task) with
  | .ok hash => addTrace <| .ofHash hash s!"linker: {cc} running {linker}"
  | .error e => error s!"failed to identify the linker: {e}"
