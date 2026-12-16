/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Init.System.IO
import Init.Data.String
import Init.Data.ToString.Macro
import Init.While
import Init.Data.Array
import Init.Data.Repr

/-! # Taking a build lock without waiting for an ancestor

A Lake process that holds a build lock (`.lake/build.lock`) runs other processes, and one of them can be a Lake process
of its own (a custom target, a `lake exe` program, a script) that needs the same lock. Its wait would never end: the
holder waits for it. `acquireBuildLock` finds the holder of a lock it cannot take and, when that holder is this process
or an ancestor of it, fails at once with an error that names the holder instead of waiting.

Each holder of a build lock also holds an exclusive `flock` on the lock's holder file (`holderFile`), in which it writes
its PID and PID namespace, from just after it takes the build lock until just before it releases it. That second lock is
never inherited. A process that cannot take the build lock takes the holder file's lock shared, without waiting: when
it gets it, no Lake process names itself there now, and the file's contents are stale (written by a holder that ended,
or by something that is not Lake); only when it cannot does the file name the build lock's current holder. A holder in
another PID namespace (on Linux, `/proc/<pid>/ns/pid`) is never an ancestor. When no holder is named, `acquireBuildLock`
waits, as it does for a holder that is not an ancestor.
-/

open System

namespace Lake

/-- The file in which the holder of the build lock `lockFile` names itself: its PID and PID namespace. -/
public def holderFile (lockFile : FilePath) : FilePath :=
  lockFile.withFileName (lockFile.fileName.getD "build.lock" ++ ".holder")

/-- The link `/proc/<pid>/ns/pid` names, or `""` where it cannot be read. -/
def linkTarget (path : FilePath) : BaseIO String := do
  match ← (IO.Process.output {cmd := "readlink", args := #[path.toString]}).toBaseIO with
  | .ok out => pure (if out.exitCode == 0 then out.stdout.trimAscii.copy else "")
  | .error _ => pure ""

/-- The parent of process `pid`, from `/proc/<pid>/stat` or else `ps`, or `none` where it cannot be read. -/
def parentPid? (pid : UInt32) : BaseIO (Option UInt32) := do
  match ← (IO.FS.readFile s!"/proc/{pid}/stat").toBaseIO with
  | .ok stat =>
    -- `pid (comm) state ppid ...`: the name can hold spaces and parentheses
    let rest := (stat.splitOn ")").getLast!
    match rest.trimAscii.copy.splitOn " " with
    | _ :: ppid :: _ => pure (ppid.toNat?.map (·.toUInt32))
    | _ => pure none
  | .error _ =>
    match ← (IO.Process.output {cmd := "ps", args := #["-o", "ppid=", "-p", toString pid]}).toBaseIO with
    | .ok out => pure (if out.exitCode == 0 then out.stdout.trimAscii.copy.toNat?.map (·.toUInt32) else none)
    | .error _ => pure none

/-- This process and its ancestors, nearest first, up to 256 of them. -/
def ancestry : BaseIO (Array UInt32) := do
  let mut pids := #[← IO.Process.getPID]
  for _ in [0:256] do
    let some p ← parentPid? pids.back! | break
    if p == 0 || pids.contains p then break
    pids := pids.push p
  return pids

/-- The holder of `lockFile` that its holder file names while that holder holds the holder file's lock (see above), with
its PID namespace (`""` if unknown). -/
def namedHolder? (lockFile : FilePath) : BaseIO (Option (UInt32 × String)) := do
  let .ok h ← (IO.FS.Handle.mk (holderFile lockFile) .read).toBaseIO | return none
  match ← (h.tryLock (exclusive := false)).toBaseIO with
  | .ok true =>
    discard <| h.unlock.toBaseIO
    return none
  | .ok false =>
    let .ok text ← h.readToEnd.toBaseIO | return none
    match (text.trimAscii.copy.splitOn " ") with
    | [pid] => pure (pid.toNat?.map (·.toUInt32, ""))
    | [pid, ns] => pure (pid.toNat?.map (·.toUInt32, ns))
    | _ => pure none
  | .error _ => return none

/-- The holder of `lockFile` that is this process or an ancestor of it, if its holder file names one. -/
public def ancestorHolder? (lockFile : FilePath) : BaseIO (Option UInt32) := do
  let some (pid, ns) ← namedHolder? lockFile | return none
  let own ← linkTarget "/proc/self/ns/pid"
  if !ns.isEmpty && !own.isEmpty && ns != own then return none
  return if (← ancestry).contains pid then some pid else none

/-- A build lock that this process holds (`acquireBuildLock`): the lock file's handle, which spawned processes may
inherit, and the holder file's, which they never do. -/
public structure BuildLockHold where
  lock : IO.FS.Handle
  holder? : Option IO.FS.Handle

/-- Releases the hold: the holder file's lock first, so that no process sees it named after it ended. -/
public def BuildLockHold.release (hold : BuildLockHold) : IO Unit := do
  if let some h := hold.holder? then h.unlock
  hold.lock.unlock

/--
Opens and takes the build lock `lockFile`, exclusively, and names this process in its holder file (`holderFile`).
While another process holds it, prints `waiting` once and waits, unless that process is this one or an ancestor of it
(`ancestorHolder?`): then it fails at once with an error that names the holder, since that wait would never end.
-/
public def acquireBuildLock (lockFile : FilePath) (waiting : String) : IO BuildLockHold := do
  let h ← IO.FS.Handle.mk lockFile .append
  unless (← h.tryLock) do
    if let some pid ← ancestorHolder? lockFile then
      let self := pid == (← IO.Process.getPID)
      throw <| IO.userError s!"build lock '{lockFile}' is held by \
        {if self then "this Lake process" else s!"Lake process {pid}, which this one runs under"}: a Lake build run \
        from inside the build that holds the lock cannot wait for it to end. Run it after that build, or as a target \
        of that build."
    IO.eprintln waiting
    h.lock
  let holder? ← try
      let hh ← IO.FS.Handle.mk (holderFile lockFile) .write
      hh.lock
      hh.putStr s!"{← IO.Process.getPID} {← linkTarget "/proc/self/ns/pid"}\n"
      hh.flush
      pure (some hh)
    catch _ => pure none
  return {lock := h, holder?}

/--
Takes the build lock of the workspace whose `.lake` directory is `lakeDir` (`acquireBuildLock`), for a change to the
workspace's packages outside a build (`lake update` and a first resolve), so that it never runs while a build of the
workspace uses them. With `LAKE_NO_BUILD_LOCK=1`, or a lock file that cannot be opened, takes none.
-/
public def openWorkspaceLock? (lakeDir : FilePath) : IO (Option BuildLockHold) := do
  let disabled := ((← IO.getEnv "LAKE_NO_BUILD_LOCK").map (·.trimAscii.copy.toLower)).any
    (["1", "y", "yes", "t", "true", "on"].contains ·)
  if disabled then return none
  let lockFile := lakeDir / "build.lock"
  let opened ← try
    IO.FS.createDirAll lakeDir
    discard <| IO.FS.Handle.mk lockFile .append
    pure true
  catch _ => pure false
  unless opened do return none
  some <$> acquireBuildLock lockFile s!"waiting for another Lake process building this workspace to finish (lock: {lockFile})"

@[inherit_doc openWorkspaceLock?]
public def withWorkspaceLock [Monad m] [MonadLiftT IO m] [MonadFinally m] (lakeDir : FilePath) (act : m α) : m α := do
  let h? ← liftM (openWorkspaceLock? lakeDir)
  try act finally
    if let some h := h? then liftM (m := IO) h.release

end Lake
