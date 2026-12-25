/-
Copyright (c) 2017 Microsoft Corporation. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Authors: Gabriel Ebner, Sebastian Ullrich, Mac Malone, Siddharth Bhat
-/
module

prelude
public import Lake.Util.Log
public import Std.Data.HashSet
import Lake.Util.Proc
import Lake.Util.FilePath
import Lake.Util.IO
import Lake.Util.BuildSlots
public import Lake.Util.Url
import Lake.Util.CacheToken
import Lake.Config.UsagePlan
import Init.Data.String.Search
import Init.Data.String.TakeDrop
import Init.Data.String.Legacy
import Init.Data.Array.QSort
import Init.Data.List.Basic
import Init.System.Platform
import Lean.CoreM
import Lean.Compiler.Options

/-! # Common Build Actions
Low level actions to build common Lean artifacts via the Lean toolchain.
-/

open System
open Lean hiding SearchPath

namespace Lake

/-- Runs `leanir` on a module's IR setup, with no environment but `LEAN_PATH`, as `compileLeanModule` runs `lean`. -/
public def compileLeanIR
  (setupFile irFile cFile : FilePath)
  (leanPath : SearchPath := [])
  (leanir : FilePath := "leanir")
: LogIO Unit := do
  createParentDirs irFile
  createParentDirs cFile
  withBuildSlot do
  proc (lend := true) {
    cmd := leanir.toString
    args := #[setupFile.toString, irFile.toString, cFile.toString]
    env := #[("LEAN_PATH", leanPath.toString)]
    inheritEnv := Platform.isWindows
  }

/--
Replays the stdout and stderr of a Lean module compile into the build log and fails on a bad
exit, exactly as a local compile does. Shared by `compileLeanModule` and the build service's
`fetchRemote`, so a module compiled on the service reports as a local compile would.
-/
public def logLeanOutput (out : IO.Process.Output) (relLeanFile : FilePath) : LogIO Unit := do
  let outLogPos ← getLogPos
  unless out.stdout.isEmpty do
    let txt ← out.stdout.split '\n' |>.foldM (init := "") fun (txt : String) ln => do
      let ln := ln.copy
      if let .ok (msg : SerialMessage) := Json.parse ln >>= fromJson? then
        unless txt.isEmpty do
          logInfo s!"stdout:\n{txt}"
        let msg := {msg with fileName := mkRelPathString relLeanFile}
        logSerialMessage msg
        return ""
      else if txt.isEmpty && ln.isEmpty then
        return txt
      else
        return txt ++ ln ++ "\n"
    unless txt.isEmpty do
      logInfo s!"stdout:\n{txt}"
  unless out.stderr.isEmpty do
    logInfo s!"stderr:\n{out.stderr.trimAscii}"
  -- Elide the generic "Lean exited with code 1" when Lean already
  -- reported errors (the usual compiler-failure case). Keep it for other
  -- nonzero codes, for code 1 without diagnostics, and for the anomalous
  -- case where Lean logs errors but exits successfully.
  -- See https://github.com/leanprover/lean4/issues/10825
  let hasErrors := (← getLog).takeFrom outLogPos |>.any (·.level matches .error)
  if out.exitCode = 1 && hasErrors then
    failure
  else if out.exitCode ≠ 0 || hasErrors then
    error s!"Lean exited with code {out.exitCode}"

/--
The `PATH` of a module's compile (`compileLeanModule`) unless `LAKE_LEAN_ENV` names `PATH`: the directory of `lean`
(the toolchain's `bin`, so that compile-time code that runs `lean`, e.g., `Lean.findSysroot`, runs the compiling
toolchain's), then `/usr/local/bin:/usr/bin:/bin`. It names no directory of Lake's own `PATH`, which changes from one
shell to the next.
-/
public def leanCompilePath (lean : FilePath) : String :=
  match lean.parent with
  | some dir => s!"{dir}:/usr/local/bin:/usr/bin:/bin"
  | none => "/usr/local/bin:/usr/bin:/bin"

/--
Compiles a Lean module with `lean`, in a build slot (`withBuildSlot`), unless `takeSlot` is false:
then the caller holds one for it (`withJobBuildSlot`).

`lean` runs in `cwd?` (by default Lake's own working directory), and its environment is fixed: `LEAN_PATH`
(`leanPath`), `PATH` (`leanCompilePath`: the toolchain's `bin` and the system's directories, unless `leanEnv` names
`PATH`) and the variables `leanEnv` name, and nothing of Lake's own. A compile's key must cover every input the
compile is given, so an input that is not in the key must not reach it: Lake's environment changes from one shell to
the next, and code that runs at compile time reads it (`IO.getEnv`). The build service runs `lean` with `LEAN_PATH`
and the variables of `leanEnv` (`Module.remoteRunRequest`). On Windows, where a process needs variables of the
system's own, `lean` inherits Lake's environment, as a native action does (`nativeSpawnArgs`).
-/
public def compileLeanModule
  (leanFile relLeanFile : FilePath)
  (setup : ModuleSetup) (setupFile : FilePath)
  (arts : ModuleArtifacts)
  (leanArgs : Array String := #[])
  (leanPath : SearchPath := [])
  (lean : FilePath := "lean")
  (takeSlot := true)
  (cwd? : Option FilePath := none)
  (leanEnv : Array (String × String) := #[])
: LogIO Unit := do
  let mut args := leanArgs.push leanFile.toString
  if let some oleanFile := arts.olean? then
    createParentDirs oleanFile
    args := args ++ #["-o", oleanFile.toString]
  if let some ileanFile := arts.ilean? then
    createParentDirs ileanFile
    args := args ++ #["-i", ileanFile.toString]
  let opts := setup.options.toOptions
  let postponeCompile := setup.isModule && Compiler.compiler.postponeCompile.get opts
  if !postponeCompile then
    if let some cFile := arts.c? then
      createParentDirs cFile
      args := args ++ #["-c", cFile.toString]
  if let some bcFile := arts.bc? then
    createParentDirs bcFile
    args := args ++ #["-b", bcFile.toString]
  createParentDirs setupFile
  UsagePlan.writeSetupFile setup setupFile
  args := args ++ #["--setup", setupFile.toString]
  args := args.push "--json"
  withLogErrorPos do
  let env : Array (String × Option String) :=
    #[("LEAN_PATH", some leanPath.toString)] ++
    (if leanEnv.any (·.1 == "PATH") then #[] else #[("PATH", some (leanCompilePath lean))]) ++
    leanEnv.map fun (n, v) => (n, some v)
  let run := rawProc (lend := true) {
    args
    cmd := lean.toString
    cwd := cwd?
    env := if Platform.isWindows then #[("LEAN_PATH", some leanPath.toString)] else env
    inheritEnv := Platform.isWindows
  }
  let out ← if takeSlot then withBuildSlot run else run
  logLeanOutput out relLeanFile

/-- The `PATH` of a native compile or link (`nativeSpawnArgs`) unless `LAKE_CC_ENV` names `PATH`. -/
public def defaultNativePath : String := "/usr/local/bin:/usr/bin:/bin"

/--
The variables of Lake's environment that `LAKE_CC_ENV` names (separated by commas) and that are set, each with its
value, in the order of their names: what a native compile or link (a C compiler, `ar`, a linker) is given besides the
default `PATH`. Every native artifact's trace holds them (`Lake.addCcEnvTrace`).
-/
public def ccEnv : BaseIO (Array (String × String)) := do
  let some names ← IO.getEnv "LAKE_CC_ENV" | return #[]
  let names := (names.splitOn ",").toArray.map (·.trimAscii.copy) |>.filter (!·.isEmpty)
  let names := names.qsort (fun a b => compare a b == .lt) |>.toList.eraseDups.toArray
  names.filterMapM fun name => return (← IO.getEnv name).map (name, ·)

/-- The usage recorders' test-only switches (`usageTestEnv`). -/
public def usageTestVars : Array String :=
  #["LEAN_USAGE_HEAP_RESERVE_TEST", "LEAN_USAGE_HEAP_SHARED_FALLBACK_TEST", "LEAN_USAGE_HEAP_COMPILE_HEAP_TEST",
    "LEAN_USAGE_SEALED_DROP_TEST"]

/-- The switches of `usageTestVars` that a module's key holds (`usageKeyedTestEnv`). -/
public def usageKeyedTestVars : Array String :=
  #["LEAN_USAGE_HEAP_SHARED_FALLBACK_TEST", "LEAN_USAGE_HEAP_COMPILE_HEAP_TEST", "LEAN_USAGE_SEALED_DROP_TEST"]

/--
The variables of Lean's runtime and frontend that change what a compile does or writes, which a compile inherited
before Lake fixed its environment: a panic aborts the compile (`LEAN_ABORT_ON_PANIC`, `src/runtime/object.cpp`; the
stdlib build and `tests/pkg` set it as a guard), so does a nonlinear use (`LEAN_ABORT_ON_NONLINEAR`); the kernel's
numeral limit (`LEAN_NAT_MAX_SIZE`, `src/kernel/type_checker.cpp`) and the main thread's stack
(`LEAN_STACK_SIZE_KB`, `LEAN_MAIN_USE_THREAD`, `src/runtime/thread.cpp`) decide whether a compile succeeds; the
heartbeat report writes a `.hbreport` (`LEAN_HEARTBEAT_REPORT`, `src/runtime/interrupt.cpp`); and docstrings' manual
links follow `LEAN_MANUAL_ROOT` (`Lean.DocString.Links`).
-/
public def leanRuntimeVars : Array String :=
  #["LEAN_ABORT_ON_PANIC", "LEAN_ABORT_ON_NONLINEAR", "LEAN_NAT_MAX_SIZE", "LEAN_STACK_SIZE_KB",
    "LEAN_MAIN_USE_THREAD", "LEAN_HEARTBEAT_REPORT", "LEAN_MANUAL_ROOT"]

/--
The variables of `leanRuntimeVars` that are set in Lake's environment, each with its value: a module's compile gets
them as they are, and each one set is in the module's key (`Module.recFetchPreSetup`).
-/
public def leanRuntimeEnv : BaseIO (Array (String × String)) :=
  leanRuntimeVars.filterMapM fun name => return (← IO.getEnv name).map (name, ·)

/--
The usage recorders' test-only switches that are set in Lake's environment, each with its value: a module's compile
gets them as they are, as a test hook (see `src/runtime/mimalloc.cpp`, `src/library/usage_digest.cpp`,
`Lean.ModuleUsage.sealedDropTest`). All but one are in the module's key (`usageKeyedTestEnv`), since each turns on a
behaviour that no production compile has: the recorder heap's `LEAN_USAGE_HEAP_SHARED_FALLBACK_TEST` (recording kept on
in the compile's arenas after a failed reservation, as before LINUX-2693's heap fix, which can change a command's
heartbeats) and `LEAN_USAGE_HEAP_COMPILE_HEAP_TEST` (the recorders as before the heartbeat fix), and the seal's
`LEAN_USAGE_SEALED_DROP_TEST` (readers left out of the record). The heap's `LEAN_USAGE_HEAP_RESERVE_TEST` is not: a
compile whose reservation fails can have other heartbeats, and so possibly other outputs, than one whose reservation
succeeds, but the switch only forces a condition that production has without it, a real reservation failure. Lake
never keys the reservation's outcome (the address space is a named boundary), and a module whose real reservation
failed is replayed by its trace in the next build like any other, so leaving the switch out of the key adds no output
that production does not already accept.
-/
public def usageTestEnv : BaseIO (Array (String × String)) :=
  usageTestVars.filterMapM fun name => return (← IO.getEnv name).map (name, ·)

/-- The switches of `usageTestEnv` that the module's key holds (`usageKeyedTestVars`), each with its value. -/
public def usageKeyedTestEnv : BaseIO (Array (String × String)) :=
  usageKeyedTestVars.filterMapM fun name => return (← IO.getEnv name).map (name, ·)

/--
The variables a module's compile gets besides `LEAN_PATH` and `PATH` (`Lake.compileEnv`), from the Lake environment's
`leanEnv` (`LAKE_LEAN_ENV`) and the toolchain at `sysroot`: those, the usage recorders' test switches and the runtime's
variables (`usageTestEnv`, `leanRuntimeEnv`), and on Linux the toolchain's library directory first on
`LD_LIBRARY_PATH`.
-/
public def compileEnvOf (leanEnv : Array (String × String)) (sysroot : FilePath) :
    BaseIO (Array (String × String)) := do
  let env := leanEnv ++ (← usageTestEnv) ++ (← leanRuntimeEnv)
  unless Platform.isLinux do return env
  let lib := (sysroot / "lib" / "lean").toString
  if env.any (·.1 == "LD_LIBRARY_PATH") then
    return env.map fun (n, v) => if n == "LD_LIBRARY_PATH" then (n, s!"{lib}:{v}") else (n, v)
  return env.push ("LD_LIBRARY_PATH", lib)

/-- `lean --runtime-digest` run with the environment `env` of a compile (`compileEnvOf`) and its `PATH`
(`leanCompilePath`), nothing of Lake's own: the runtime digest a compile measures here, as 64 hex digits, `none` when it
matches no mapping or cannot run. -/
public def leanRuntimeDigestHex (lean : FilePath) (env : Array (String × String)) : BaseIO (Option String) := do
  let env := env.push ("PATH", leanCompilePath lean)
  let out? ← (IO.Process.output {
    cmd := lean.toString, args := #["--runtime-digest"], env := env.map (fun (n, v) => (n, some v))
    inheritEnv := false}).toBaseIO
  return match out? with
    | .ok out => if out.exitCode == 0 then some out.stdout.trimAscii.copy else none
    | .error _ => none

/--
The variables of a compile's environment whose value its key holds, or stands for: `PATH` (Lake's own, a constant of
the machine), those `leanEnv` names (`LAKE_LEAN_ENV`), and Lean's runtime variables and the usage recorders' test
switches the key holds (`leanRuntimeVars`, `usageKeyedTestVars`), each in the key when set. A compile's read of any
other variable is keyed only where the fixed environment left it unset (`Lake.ModuleReads.classify`): `LEAN_PATH` names
the tree's own paths.
-/
public def keyedEnvNames (leanEnv : Array (String × String)) : Std.HashSet String :=
  (#["PATH"] ++ leanEnv.map (·.1) ++ leanRuntimeVars ++ usageKeyedTestVars).foldl (·.insert ·) {}

/--
`args` with the environment of a native compile or link, and of the C compiler's identity probe (`Lake.CcIdentity`),
plus `more`: `PATH` (`defaultNativePath`, unless `LAKE_CC_ENV` names it) and the variables of `ccEnv`, and nothing else
of Lake's environment, which changes from one shell to the next and which the action's trace does not hold. On
Windows, where a compiler needs variables of the system's own, a native action inherits Lake's environment.
-/
public def nativeSpawnArgs (args : IO.Process.SpawnArgs) (more : Array (String × Option String) := #[]) :
    BaseIO IO.Process.SpawnArgs := do
  if Platform.isWindows then return {args with env := args.env ++ more}
  let env ← ccEnv
  let path := if env.any (·.1 == "PATH") then #[] else #[("PATH", some defaultNativePath)]
  return {args with env := path ++ env.map (fun (n, v) => (n, some v)) ++ more, inheritEnv := false}

public def compileO
  (oFile srcFile : FilePath)
  (moreArgs : Array String := #[]) (compiler : FilePath := "cc")
: LogIO Unit := do
  createParentDirs oFile
  let spawn ← nativeSpawnArgs {
    cmd := compiler.toString
    args := #["-c", "-o", oFile.toString, srcFile.toString] ++ moreArgs
  }
  withBuildSlot <| proc (lend := true) spawn

/-- The contents of a response file (`@file`) that holds `args`: each argument quoted on a line of its own. -/
public def rspContents (args : Array String) : String :=
  args.foldl (init := "") fun text arg =>
    -- Escape special characters
    let arg := arg.foldl (init := "") fun s c =>
      if c == '\\' || c == '"' then
        s.push '\\' |>.push c
      else
        s.push c
    text ++ s!"\"{arg}\"\n"

public def mkArgs (basePath : FilePath) (args : Array String) : LogIO (Array String) := do
  -- Use response file to avoid potentially exceeding CLI length limits.
  -- On Windows this is always needed; on macOS/Linux this is needed for large
  -- projects like Mathlib where the number of object files exceeds ARG_MAX.
  let rspFile := basePath.addExtension "rsp"
  let h ← IO.FS.Handle.mk rspFile .write
  h.putStr (rspContents args)
  return #[s!"@{rspFile}"]

public def compileStaticLib
  (libFile : FilePath) (oFiles : Array FilePath)
  (ar : FilePath := "ar") (thin := false)
: LogIO Unit := do
  createParentDirs libFile
  -- `ar rcs` does not remove old files from the archive, so it must be deleted first
  removeFileIfExists libFile
  let args := #["rcs"]
  let args := if thin then args.push "--thin" else args
  let args := args.push libFile.toString ++ (← mkArgs libFile <| oFiles.map toString)
  withBuildSlot <| proc (lend := true) (← nativeSpawnArgs {cmd := ar.toString, args})

public def compileSharedLib
  (libFile : FilePath) (linkArgs : Array String)
  (linker : FilePath := "cc") (macosxDeploymentTarget? : Option String := none)
: LogIO Unit := do
  createParentDirs libFile
  let spawn ← nativeSpawnArgs {
    cmd := linker.toString
    args := #["-shared", "-o", libFile.toString] ++ (← mkArgs libFile linkArgs)
  } -- See `BuildConfig.macosxDeploymentTarget?` for details
    (macosxDeploymentTarget?.elim #[] fun ver => #[("MACOSX_DEPLOYMENT_TARGET", some ver)])
  withBuildSlot <| proc (lend := true) spawn

public def compileExe
  (binFile : FilePath) (linkArgs : Array String)
  (linker : FilePath := "cc") (macosxDeploymentTarget? : Option String := none)
: LogIO Unit := do
  createParentDirs binFile
  let spawn ← nativeSpawnArgs {
    cmd := linker.toString
    args := #["-o", binFile.toString] ++ (← mkArgs binFile linkArgs)
  } -- See `BuildConfig.macosxDeploymentTarget?` for details
    (macosxDeploymentTarget?.elim #[] fun ver => #[("MACOSX_DEPLOYMENT_TARGET", some ver)])
  withBuildSlot <| proc (lend := true) spawn

/--
Download a file using `curl`, replacing any existing file.

`curl` writes to a temporary file next to `file`, unique to this download, which `check`
vets before it is renamed into place. Thus, `file` never holds a partial download, and a
failed download (whose temporary file is removed) leaves it as it was. The download gives up and
tries again as `limits` says (see `TransferLimits.args`; by default, it gives up on a stall and is
not tried again); with `maxFileSize?`, a larger file fails, and each try is bounded by the time
such a file may take.

With `cacheToken`, the request carries the cache token, ignores the user's `.curlrc` and does not
follow redirects (see `withCacheTokenRequest`); a redirect is an error that names it.
-/
public def download
  (url : String) (file : FilePath) (headers : Array String := #[])
  (cacheToken := false) (maxFileSize? : Option Nat := none)
  (check : FilePath → LogIO PUnit := fun _ => pure ())
  (limits : TransferLimits := {retries := 0})
: LogIO PUnit := do
  createParentDirs file
  let tmp ← uniqueTmpPath file
  try
    let (code, out, token) ← withCacheTokenRequest url cacheToken fun _ args => do
      let args := args ++ #["-s", "-S", "-f", "-o", tmp.toString, "-w", "%{http_code}"]
      let args := args ++ limits.args maxFileSize?
      let args := headers.foldl (init := args) (· ++ #["-H", ·])
      let out ← rawProc {cmd := ← Internal.getCurl, args := args.push url}
      return (out.stdout.trimAscii.toNat?.getD 0, out)
    -- The standard output is the status code that `-w` reports
    let out := {out with stdout := ""}
    if out.exitCode = 0 then
      logOutput out logVerbose
    else
      logOutput out logInfo
      -- With `-f`, `curl` fails on an HTTP error status, which its exit code does not name
      let status := if code == 0 then "" else s!" (HTTP {code})"
      error s!"external command '{← Internal.getCurl}' exited with code {out.exitCode}{status}"
    -- Without `-L`, `curl` succeeds on a redirect, having written the redirect's body
    if 300 ≤ code && code < 400 then
      if token then
        error s!"{url}: the server redirected the download (status {code}), and a request \
          that carries the token of `{CacheToken.cmdVar}` does not follow redirects"
      else
        error s!"{url}: the server answered the download with a redirect (status {code}) \
          that `curl` could not follow"
    check tmp
    IO.FS.rename tmp file
  finally
    -- After a successful download, the temporary file is already gone
    discard <| (removeFileIfExists tmp).toBaseIO

/-- Unpack an archive `file` using `tar` into the directory `dir`. -/
public def untar (file : FilePath) (dir : FilePath) (gzip := true) : LogIO PUnit := do
  IO.FS.createDirAll dir
  let mut opts := "-xvv"
  if gzip then
    opts := opts.push 'z'
  withBuildSlot do
  proc (quiet := true) (lend := true) {
    cmd := "tar",
    args := #[opts, "-f", file.toString, "-C", dir.toString]
  }

/-- Pack a directory `dir` using `tar` into the archive `file`. -/
public def tar
  (dir : FilePath) (file : FilePath)
  (gzip := true) (excludePaths : Array FilePath := #[])
: LogIO PUnit := do
  createParentDirs file
  let mut args := #["-cvv"]
  if gzip then
    args := args.push "-z"
  for path in excludePaths do
    args := args.push s!"--exclude={path}"
  proc (quiet := true) {
    cmd := "tar"
    args := args ++ #["-f", file.toString, "-C", dir.toString, "."]
    -- don't pack `._` files on MacOS
    env := if Platform.isOSX then #[("COPYFILE_DISABLE", "true")] else #[]
  }
