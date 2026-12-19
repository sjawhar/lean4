/-
Copyright (c) 2022 Microsoft Corporation. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Authors: Gabriel Ebner, Sebastian Ullrich, Mac Malone
-/
module

prelude
public import Lake.Util.Log
import Init.Data.String.TakeDrop
import Init.System.Platform
import Init.Data.String.Search

namespace Lake

/--
The handle of the workspace build lock this process holds (`Workspace.withBuildLock`), if any. Like every handle, it
is close-on-exec: only the processes it is passed to (`buildLockPass`) get it.
-/
public builtin_initialize buildLockHandle : IO.Ref (Option IO.FS.Handle) ← IO.mkRef none

/--
The environment variable by which a Lake process that holds a workspace's build lock tells a process it passes the lock
to (`buildLockPass`) the number of the lock's descriptor. A compile passes the descriptor on only to the `lake
collect-axioms` it runs (`Lean.CollectAxioms`), which locks the workspace through it if it refers to the workspace's
lock file (`Workspace.withBuildLock (inherited := true)`).
-/
public def buildLockFdVar : String := "LAKE_BUILD_LOCK_FD"

/--
Makes the descriptor that `buildLockFdVar` names close-on-exec, if it is open: a Lake process that got a build's lock
(`lake collect-axioms`, run by a compile) does this first thing in `main`, before it loads a configuration whose
initializers may start processes, so that no process it starts holds the lock. Whether the descriptor is the
workspace's lock is checked where the lock is taken (`Workspace.withBuildLock (inherited := true)`). Does nothing on
Windows, where no descriptor is passed.
-/
public def sealInheritedBuildLock : IO Unit := do
  let some fd := (← IO.getEnv buildLockFdVar).bind (·.toNat?) | return
  if fd < UInt32.size && !System.Platform.isWindows then
    try IO.FS.Handle.setFdInheritable fd.toUInt32 false catch _ => pure ()

/--
The environment (`IO.Process.SpawnArgs.env`) and descriptors (`IO.Process.SpawnArgs.inheritFds`) that pass a child the
workspace build lock this process holds (`buildLockHandle`), if any: the child gets its descriptor and learns its number
(`buildLockFdVar`), so that it keeps the workspace locked until it exits, also if Lake is killed. Only the processes
that write the artifacts of a module get it: its compile (whose `lake collect-axioms` then reads the import artifacts
under the lock) and the bridge that writes the outputs of the build service into the workspace. On Windows, where no
descriptor can be passed, the child only learns the number, so that a `lake collect-axioms` it runs fails rather than
wait for this build.
-/
public def buildLockPass : IO (Array (String × Option String) × Array UInt32) := do
  let some h ← buildLockHandle.get | return (#[], #[])
  let fd ← h.fd
  return (#[(buildLockFdVar, some (toString fd))], if System.Platform.isWindows then #[] else #[fd])

/--
Spawns a process. Every process Lake's own code starts is spawned here (code that a package's configuration runs, such
as a custom target, may start processes itself). The process gets no `buildLockFdVar` but the one `args` sets
(`buildLockPass`).
-/
public def spawnProc (args : IO.Process.SpawnArgs) : IO (IO.Process.Child args.toStdioConfig) :=
  IO.Process.spawn { args with env := #[(buildLockFdVar, none)] ++ args.env }

/--
Runs a process to completion, as `IO.Process.output` does, spawning it with `spawnProc`: its
standard input is null or `input?`, and its standard output and error are captured.
-/
public def outputProc (args : IO.Process.SpawnArgs) (input? : Option String := none) :
    IO IO.Process.Output := do
  let child ←
    if let some input := input? then
      let (stdin, child) ← (← spawnProc { args with stdout := .piped, stderr := .piped, stdin := .piped }).takeStdin
      stdin.putStr input
      stdin.flush
      pure child
    else
      spawnProc { args with stdout := .piped, stderr := .piped, stdin := .null }
  let stdout ← IO.asTask child.stdout.readToEnd Task.Priority.dedicated
  let stderr ← child.stderr.readToEnd
  let exitCode ← child.wait
  let stdout ← IO.ofExcept stdout.get
  return {exitCode, stdout, stderr}

/--
Runs a process to completion with `outputProc`, as `IO.Process.run` does: returns its standard
output if it exits with code 0, and throws otherwise.
-/
public def runProc (args : IO.Process.SpawnArgs) (input? : Option String := none) : IO String := do
  let out ← outputProc args input?
  if out.exitCode != 0 then
    throw <| IO.userError s!"process '{args.cmd}' exited with code {out.exitCode}\
      \nstderr:\
      \n{out.stderr}"
  return out.stdout

public def mkCmdLog (args : IO.Process.SpawnArgs) : String :=
  let envStr := String.join <| args.env.toList.map fun (k, v) =>
    if k == "PATH" then "PATH " else s!"{k}={v.getD ""} " -- PATH too big
  let cmdStr := " ".intercalate (args.cmd :: args.args.toList)
  let cwd := args.cwd.getD "."
  s!"{cwd}> {envStr}{cmdStr}"

@[inline] public def logOutput
  [Monad m] (out : IO.Process.Output) (log : String → m PUnit)
: m Unit := do
  unless out.stdout.isEmpty do
    log s!"stdout:\n{out.stdout.trimAscii}"
  unless out.stderr.isEmpty do
    log s!"stderr:\n{out.stderr.trimAscii}"

/--
Whether this process lends task-pool workers while commands that hold a build slot run and while jobs
wait for a slot (`rawProc`'s `lend`, `Lake.takeBuildSlot`). It is set when the build first reads the
shared remote cache (`Lake.ReadBroker.send`). Its reads lend their workers by the thousand, so after
a burst of them far more jobs run than the pool has workers, and a slot backlog would keep the pool
from starting ready jobs. A build that reads no remote cache lends no worker for slots: its commands
run on the calling thread and its slot waits keep their worker (its commands still take slots).
-/
public builtin_initialize lendingWorkers : IO.Ref Bool ← IO.mkRef false

/--
Runs a process to completion with `outputProc` on a dedicated thread, while this thread waits for it
with `IO.wait`, which lends this thread's worker to Lean's task pool for as long as the process
runs. A command that holds a build slot (`Lake.withBuildSlot`) runs this way once the build reads a
remote cache (`lendingWorkers`), so that while every slot is busy the pool can still start other jobs
(e.g., the reads of a module that has just become ready): the commands stay bounded by the slots, and
Lake's own work by the pool's workers.
-/
public def outputLending (args : IO.Process.SpawnArgs) (input? : Option String := none) :
    IO IO.Process.Output := do
  IO.ofExcept (← IO.wait (← IO.asTask (prio := .dedicated) (outputProc args input?)))

/--
Runs a command and returns its output. With `lend`, and once the build reads a remote cache
(`lendingWorkers`), the command runs with `outputLending`: only a command that holds a build slot
may lend its worker, or a build could run any number of commands at once.
-/
@[inline] public def rawProc
  (args : IO.Process.SpawnArgs) (quiet := false) (input? : Option String := none) (lend := false)
: LogIO IO.Process.Output := do
  withLogErrorPos do
  unless quiet do logVerbose (mkCmdLog args)
  let lend ← if lend then lendingWorkers.get else pure false
  let run := if lend then outputLending args input? else outputProc args input?
  let out ← run.toBaseIO
  match out with
  | .ok out => return out
  | .error err => error s!"failed to execute '{args.cmd}': {err}"

/-- Runs a command (see `rawProc`, also for `lend`) and logs its output; fails if it fails. -/
public def proc
  (args : IO.Process.SpawnArgs) (quiet := false) (input? : Option String := none) (lend := false)
: LogIO Unit := do
  withLogErrorPos do
  let out ← rawProc args (input? := input?) (lend := lend)
  if out.exitCode = 0 then
    logOutput out (if quiet then logVerbose else logInfo)
  else
    logOutput out logInfo
    error s!"external command '{args.cmd}' exited with code {out.exitCode}"

public def captureProc' (args : IO.Process.SpawnArgs) : LogIO (IO.Process.Output) := do
  let out ← rawProc args (quiet := true)
  if out.exitCode = 0 then
    return out
  else errorWithLog do
    logVerbose (mkCmdLog args)
    logOutput out logInfo
    logError s!"external command '{args.cmd}' exited with code {out.exitCode}"

@[inline] public def captureProc (args : IO.Process.SpawnArgs) : LogIO String := do
  return (← captureProc' args).stdout.trimAscii.copy -- remove, e.g., newline at end

public def captureProc? (args : IO.Process.SpawnArgs) : BaseIO (Option String) := do
  EIO.catchExceptions (h := fun _ => pure none) do
    let out ← outputProc args
    if out.exitCode = 0 then
      return some out.stdout.trimAscii.copy -- remove, e.g., newline at end
    else
      return none

public def testProc (args : IO.Process.SpawnArgs) : BaseIO Bool :=
  EIO.catchExceptions (h := fun _ => pure false) do
    let child ← spawnProc {
      args with
      stdin := IO.Process.Stdio.null
      stdout := IO.Process.Stdio.null
      stderr := IO.Process.Stdio.null
    }
    return (← child.wait) == 0
