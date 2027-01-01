/-
Copyright (c) 2022 Microsoft Corporation. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Authors: Gabriel Ebner, Sebastian Ullrich, Mac Malone
-/
module

prelude
public import Lake.Util.Log
import Std.Sync.Mutex
import Std.Internal.UV.Timer
import Init.Data.String.TakeDrop
-- CONTROL RUN ONLY: the plants below use `String.contains`.
import Init.Data.String.Search

namespace Lake

/--
CONTROL RUN ONLY: whether this Lake runs the plant of the test `tests/lake/tests/<test>`, which a test's
`LAKE_REMOTE_EXEC_RECLIENT_DIR` (the stand-in's directory under its work directory) names.
`LAKE_CONTROL_PLANT=none` turns every plant off, for the unplanted job of the same run.
-/
public def controlPlant (test : String) : BaseIO Bool := do
  if (← IO.getEnv "LAKE_CONTROL_PLANT") == some "none" then return false
  return ((← IO.getEnv "LAKE_REMOTE_EXEC_RECLIENT_DIR").getD "").contains s!"/tests/lake/tests/{test}/"

/--
CONTROL RUN ONLY: the remoteExecMemory plants that this Lake runs, as words: `worker` (`awaitExit` holds
a thread for each wait, as before #92), `exitprio` (`exitPrio` is the default priority) and
`resumeprio` (`JobK.resumePrio` is the job's own, in `Lake.Build.Job.Cont`). `LAKE_CONTROL_PLANT`
names them, `none` for none. Unset or empty, the builds of the `fan` case (by `FAKE_LOG`) run
`exitprio` and `resumeprio`, and no other build runs any, so that `fan-cache` stays unplanted. A Lake
that runs no remoteExecMemory build runs none.
-/
builtin_initialize memoryPlants : String ← do
  unless ((← IO.getEnv "LAKE_REMOTE_EXEC_RECLIENT_DIR").getD "").contains "/tests/lake/tests/remoteExecMemory/" do
    return ""
  let sel := (← IO.getEnv "LAKE_CONTROL_PLANT").getD ""
  unless sel.isEmpty do return sel
  let log := (← IO.getEnv "FAKE_LOG").getD ""
  if log.contains "/remoteExecMemory/work/fan-" && !log.contains "/remoteExecMemory/work/fan-cache-" then
    return "exitprio resumeprio"
  return ""

/-- Serializes the spawns of `spawnProc`. -/
builtin_initialize spawnMutex : Std.Mutex Unit ← Std.Mutex.new ()

/--
The handle of the workspace build lock this process holds (`Workspace.withBuildLock`), if any: the
processes Lake spawns while it is held inherit it (see `spawnProc`).
-/
public builtin_initialize buildLockHandle : IO.Ref (Option IO.FS.Handle) ← IO.mkRef none

/--
Spawns a process. Every process Lake's own code starts is spawned here, one spawn at a time (code
that a package's configuration runs, such as a custom target, may start processes itself). The
processes a build spawns inherit the workspace build lock (`buildLockHandle`), so that the compilers
of a killed Lake keep the workspace locked until they exit. Use `inheritBuildLock := false`
for children that cannot publish build outputs. The lock is made non-inheritable only during
that spawn, which no other spawn can overlap.
-/
public def spawnProc (args : IO.Process.SpawnArgs) (inheritBuildLock := true) :
    IO (IO.Process.Child args.toStdioConfig) :=
  spawnMutex.atomically do
    let lock? ← if inheritBuildLock then pure none else buildLockHandle.get
    if let some h := lock? then h.setInheritable false
    try IO.Process.spawn args
    finally if let some h := lock? then h.setInheritable true

/--
Runs a process to completion, as `IO.Process.output` does, spawning it with `spawnProc`: its
standard input is null or `input?`, and its standard output and error are captured.
-/
public def outputProc (args : IO.Process.SpawnArgs) (input? : Option String := none)
    (inheritBuildLock := true) : IO IO.Process.Output := do
  let child ←
    if let some input := input? then
      let (stdin, child) ← (← spawnProc
        { args with stdout := .piped, stderr := .piped, stdin := .piped } inheritBuildLock).takeStdin
      stdin.putStr input
      stdin.flush
      pure child
    else
      spawnProc { args with stdout := .piped, stderr := .piped, stdin := .null } inheritBuildLock
  let stdout ← IO.asTask child.stdout.readToEnd Task.Priority.dedicated
  let stderr ← child.stderr.readToEnd
  let exitCode ← child.wait
  let stdout ← IO.ofExcept stdout.get
  return {exitCode, stdout, stderr}

/-- A process that `awaitExit` waits for: the poll that reaps it, and the promise of its exit code. -/
structure ExitWait where
  poll : IO (Option UInt32)
  promise : IO.Promise (Except IO.Error UInt32)

/--
The processes that `awaitExit` waits for, and whether a poller owns the queue. One poller handles
them all: a timer and a task per process per poll cost about 90 µs of CPU each under gVisor, against
0.5 µs for `tryWait` itself.
-/
builtin_initialize exitWaits : Std.Mutex (Array ExitWait × Bool) ← Std.Mutex.new (#[], false)

/-- How often `awaitExit` polls the processes it waits for, in milliseconds. -/
def exitTickMs : UInt64 := 20

/--
The priority of the code that continues on a process's exit, from `awaitExit`'s poll to the module
job's resume (`JobK.resumePrio`): above every module job's (`maxCompilePrio`). At a module job's
priority, a process that has exited would wait for the request builds of every module that became
ready before it (the pool runs the tasks of one priority first in, first out), and the modules that
had their answer would pile up unfinished.
-/
public def exitPrio : Task.Priority :=
  -- CONTROL PLANT remoteExecMemory `exitprio`: no priority above the module jobs' for the code after an exit.
  if memoryPlants.contains "exitprio" then .default else .max

/--
Polls every process that `awaitExit` waits for, and reports whether any still runs. The promises are
resolved outside the lock, as code that continues on them may wait for another process.
-/
def pollExits : BaseIO Bool := do
  let (done, more) ← exitWaits.atomically do
    let (waits, _) ← get
    let mut running := #[]
    let mut done := #[]
    for w in waits do
      match ← w.poll.toBaseIO with
      | .ok none => running := running.push w
      | .error (.interrupted ..) => running := running.push w
      | .ok (some code) => done := done.push (w.promise, Except.ok code)
      | .error e => done := done.push (w.promise, Except.error e)
    set (running, !running.isEmpty)
    return (done, !running.isEmpty)
  for (promise, r) in done do promise.resolve r
  return more

/-- Arms the next exit poll. A single dedicated task keeps polling if the timer fails. -/
partial def armExitTick : BaseIO Unit := do
  match ← (do (← Std.Internal.UV.Timer.mk exitTickMs false).next : IO (IO.Promise Unit)).toBaseIO with
  -- A stopped timer resolves its promise to `none`; either way, poll.
  | .ok tick => BaseIO.chainTask (prio := exitPrio) tick.result? fun _ => do
    if ← pollExits then armExitTick
  | .error _ =>
    -- CONTROL PLANT remoteExecReclientProcess: no poll takes over when the exit timer fails, as before #92.
    if ← controlPlant "remoteExecReclientProcess" then
      return
    discard <| BaseIO.asTask (prio := .dedicated) do
      repeat
        unless ← pollExits do break
        IO.sleep exitTickMs.toUInt32

/--
Waits for `poll` to give a process's exit code. Normally one short task of the pool polls all
children at `exitPrio` every `exitTickMs`. A dedicated task takes over if the timer fails. Code
that continues on the result should run at `exitPrio` too. `poll` usually calls the nonblocking
`IO.Process.Child.tryWait`.
-/
public def awaitExit (poll : IO (Option UInt32)) : BaseIO (Task (Except IO.Error UInt32)) := do
  -- CONTROL PLANT remoteExecMemory `worker`: hold a thread for each wait, as Lake did before #92.
  if memoryPlants.contains "worker" then
    return ← IO.asTask (prio := .dedicated) do
      repeat
        if let some code ← poll then return code
        IO.sleep 1
      throw (IO.userError "unreachable")
  let promise ← IO.Promise.new
  let arm ← exitWaits.atomically do
    let (waits, armed) ← get
    set (waits.push {poll, promise}, true)
    return !armed
  if arm then armExitTick
  return promise.result?.map (sync := true) fun
    | some r => r
    | none => .error (IO.userError "the wait for a process ended without its exit code")

def launchErrorFile (err : System.FilePath) : System.FilePath :=
  err.addExtension "launch-error"

/--
Spawns a process as `spawnProc` does, with its standard input null and its standard output and error
written to the files `out` and `err`. `IO.Process.Stdio` has no file option, so `sh` opens the files
and `exec`s the command. Its exit trap marks a launch failure. Successful `exec` replaces the shell
and discards the trap, including when the new program later exits with code 126 or 127.
File output avoids needing a pipe reader for each running child.
-/
public def spawnToFiles (args : IO.Process.SpawnArgs) (out err : System.FilePath) (inheritBuildLock := true) :
    IO (IO.Process.Child {stdin := .null, stdout := .null, stderr := .null}) :=
  spawnProc {args with
    cmd := "/bin/sh"
    -- Bash needs `execfail` to run its exit trap after a failed `exec`.
    args := #["-c",
      "o=$1 e=$2 failed=$3; shift 3; \
       if [ -n \"${BASH_VERSION-}\" ]; then shopt -s execfail; fi; \
       trap ': >\"$failed\"' EXIT; exec \"$@\" >\"$o\" 2>\"$e\"; exit",
      "sh", out.toString, err.toString, (launchErrorFile err).toString, args.cmd] ++ args.args
    stdin := .null, stdout := .null, stderr := .null} inheritBuildLock

/-- A process that `spawnToFiles` started: its standard streams are not pipes. -/
public abbrev FileChild := IO.Process.Child {stdin := .null, stdout := .null, stderr := .null}

/-- Reads the output of a reaped `spawnToFiles` child, reporting a failed launch as an I/O error. -/
public def readFileOutput (cmd : String) (out err : System.FilePath) (exitCode : UInt32) :
    IO IO.Process.Output := do
  let stderr ← IO.FS.readFile err
  if exitCode != 0 && (← (launchErrorFile err).pathExists) then
    throw (IO.userError s!"could not launch '{cmd}': {stderr.trimAscii.copy}")
  return {exitCode, stdout := ← IO.FS.readFile out, stderr}

/--
Runs a process as `outputProc` does, but holding no thread while it runs: its output goes to files in
`dir` (`spawnToFiles`), and its exit is awaited with `awaitExit`. The task gives the process's output.
-/
public def outputAsync (args : IO.Process.SpawnArgs) (dir : System.FilePath) (inheritBuildLock := true) :
    IO (Task (Except IO.Error IO.Process.Output)) := do
  let out := dir / "stdout"
  let err := dir / "stderr"
  let child ← spawnToFiles args out err inheritBuildLock
  let exit ← awaitExit child.tryWait
  IO.mapTask (t := exit) (prio := exitPrio) fun
    | .ok exitCode => readFileOutput args.cmd out err exitCode
    | .error e => throw e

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
