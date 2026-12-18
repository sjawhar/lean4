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
import Lean.Data.PersistentHashMap
import Lake.Util.Proc
import Lake.Util.BuildSlots

/-! # C Compiler Identity

The same C source and flags give different object bytes under another compiler, or under the same
compiler configured for another default target (e.g., a `gcc` whose default is
`-march=x86-64-v3`). So the trace of a C object includes an identity of the compiler that builds
it: its `--version` text, the bytes of its executables that Lake can find (the driver and, for a
`gcc`-style driver, its compiler proper and assembler), and the macros it predefines for the
arguments of the compile, which show the effective target (`__AVX2__`, `__OPTIMIZE__`, ...).
The identity does not depend on where the compiler is installed or on the name it is run by.
A Lake process computes it once per compiler and language, and the macros once per set of
arguments.
-/

open System

namespace Lake

/-- The first of `files` that exists and is not a directory. -/
def findFile? (files : Array FilePath) : BaseIO (Option FilePath) := do
  for file in files do
    if (← file.pathExists) && !(← file.isDir) then
      return some file
  return none

/--
The file that the process spawn runs for the program `prog`, where Lake can tell: a name with a
directory part names a file (on Windows, with `.exe` added when it has no extension), and on POSIX
a bare name is looked up on `PATH`, as `execvp` does. On Windows, a bare name is not resolved,
because the spawn searches other directories before `PATH`.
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
  -- An empty `PATH` entry is the working directory
  findFile? <| (SearchPath.parse path).toArray.map fun dir =>
    if dir.toString.isEmpty then prog else dir / prog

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
compiler command of a build, it runs in a build slot (`withBuildSlot`).
-/
def runCompiler
  (cc : FilePath) (args : Array String)
: BaseIO (Except IO.Error IO.Process.Output) :=
  let spawnArgs : IO.Process.SpawnArgs := {cmd := cc.toString, args}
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
The file that a `gcc`-style driver runs as `tool` (`-print-prog-name`). Such a driver prints the
bare name of a tool it looks up on `PATH` (with `bare`, Lake looks it up too), and Clang prints a
bare `cc1`, which it runs within itself. Fails if the driver cannot be run.
-/
def findDriverTool?
  (cc : FilePath) (tool : String) (bare : Bool)
: ExceptT String BaseIO (Option FilePath) := do
  let out ← match (← runCompiler cc #[s!"-print-prog-name={tool}"]) with
    | .ok out => pure out
    | .error e => throw s!"failed to execute '{cc} -print-prog-name={tool}': {e}"
  let path : FilePath := out.stdout.trimAscii.copy
  if out.exitCode != 0 || path.toString.isEmpty || (!bare && path.components.length ≤ 1) then
    return none
  findProgram? path

/-- The compiler proper that a `gcc`-style driver runs for a source of language `lang`. -/
def compilerProper (lang : String) : String :=
  match lang with
  | "c++" => "cc1plus"
  | "objective-c" => "cc1obj"
  | "objective-c++" => "cc1objplus"
  | _ => "cc1"

/--
The executables of the compiler `cc` for a source of language `lang` that Lake can find: the driver
and, if its compiler proper is a separate file, that file and the assembler (`as`).
-/
def findCompilerExecutables
  (cc : FilePath) (lang : String)
: ExceptT String BaseIO (Array FilePath) := do
  let driver := (← findProgram? cc).toArray
  let some proper ← findDriverTool? cc (compilerProper lang) (bare := false)
    | return driver
  return driver.push proper ++ (← findDriverTool? cc "as" (bare := true)).toArray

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

/-- The hash of the compiler `cc` for language `lang`: its `--version` text and executables. -/
def computeCompilerHash (cc : FilePath) (lang : String) : ExceptT String BaseIO Hash := do
  let version ← captureCompiler cc #["--version"]
  let mut hash := Hash.ofString (normalizeVersion cc version)
  for exe in (← findCompilerExecutables cc lang) do
    hash := hash.mix (← hashExecutable exe)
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

/-- A table of results that each Lake process computes once per key. Build jobs on several threads insert into it, so
it is a persistent map: an insert copies a path of it, not the whole table. -/
abbrev IdentityMemo (κ : Type) [BEq κ] [Hashable κ] :=
  IO.Ref (Lean.PersistentHashMap κ (Task (Except String Hash)))

/--
The task of the memoized result for `key`. The first caller of a missing key starts `compute` on a
dedicated thread, and no caller waits for it: a task-pool thread that waited would make Lean's task
manager start another worker, and every C object job of a build can ask before the first
computation ends.
-/
def IdentityMemo.task [BEq κ] [Hashable κ]
  (memo : IdentityMemo κ) (key : κ) (compute : ExceptT String BaseIO Hash)
: BaseIO (Task (Except String Hash)) := do
  if let some task := (← memo.get).find? key then
    return task
  let promise ← IO.Promise.new
  let new := promise.resultD (.error "compiler identity was not computed")
  let task? ← memo.modifyGet fun m =>
    match m.find? key with
    | some task => (some task, m)
    | none => (none, m.insert key new)
  if let some task := task? then
    return task
  discard <| BaseIO.asTask (prio := .dedicated) do promise.resolve (← compute.run)
  return new

builtin_initialize compilerMemo : IdentityMemo (String × String) ← IO.mkRef {}

builtin_initialize macrosMemo : IdentityMemo (String × String × Array String) ← IO.mkRef {}

/-- Forgets the compilers' identities, which a new process computes again. -/
public def resetCcIdentity : BaseIO Unit := do
  compilerMemo.set {}
  macrosMemo.set {}

/-- Successful compiler-identity inputs of a candidate keep. No running task survives in the snapshot. -/
public structure CcIdentitySnapshot where
  compilers : Array ((String × String) × Hash) := #[]
  macros : Array ((String × String × Array String) × Hash) := #[]

def IdentityMemo.snapshot [BEq κ] [Hashable κ] (memo : IdentityMemo κ) : BaseIO (Array (κ × Hash)) := do
  (← memo.get).foldlM (init := #[]) fun entries key task => do
    unless ← IO.hasFinished task do return entries
    let .ok hash := task.get | return entries
    return entries.push (key, hash)

/-- Keeps the identity inputs that a check can reuse without running the compiler. -/
public def snapshotCcIdentity : BaseIO CcIdentitySnapshot := do
  return {compilers := ← compilerMemo.snapshot, macros := ← macrosMemo.snapshot}

/-- Installs the candidate keep's identity inputs; a missing input still fails through the spawn guard. -/
public def restoreCcIdentity (snapshot : CcIdentitySnapshot) : BaseIO Unit := do
  compilerMemo.set <| snapshot.compilers.foldl (init := {}) fun memo (key, hash) =>
    memo.insert key (.pure (.ok hash))
  macrosMemo.set <| snapshot.macros.foldl (init := {}) fun memo (key, hash) =>
    memo.insert key (.pure (.ok hash))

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
  let compiler ← compilerMemo.task (cc.toString, lang) (computeCompilerHash cc lang)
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
The identity of the C compiler `cc` for C sources (`computeCompilerHash`, through the process's memo of it), which the
resident process reads at the start of a build whose kept results hold a native key; `none` where `cc` cannot report
it.
-/
public def ccIdentity (cc : FilePath) : BaseIO (Option Hash) := do
  return (← IO.wait (← compilerMemo.task (cc.toString, "c") (computeCompilerHash cc "c"))).toOption
