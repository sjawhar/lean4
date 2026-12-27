/-
Copyright (c) 2026 Lean FRO. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Authors: Sami Jawhar
-/
module

prelude
public import Lake.Build.Job.Monad
import Lake.Config.InstallPath
import Lake.Config.Monad
import Lake.Util.IO

/-! # Input Lock

No caller may wait for an input lock while holding another: input promotion can acquire locks
of dependencies. A service build must finish that promotion before taking its publication lock,
and release it before retrying or falling back.

A blocking `flock` cannot observe cooperative cancellation. Contended acquisition uses one
dedicated task with nonblocking attempts, lending the caller's worker until that task ends.
The close-on-exec handle stays with the acquisition until it returns, so no abandoned helper
can acquire the lock later. The kernel releases the lock when its process dies.

Lock failures must not fail builds under `--wfail` or `--iofail`: their warning goes to the
process's standard error, not the job log. Lock files must not be deleted while builds can use
them, because a replacement inode would permit two owners.
-/

open System

namespace Lake

/-- The lock file for building the outputs of the given input of the scope. -/
@[inline] public def Cache.inputLockFile
  (cache : Cache) (scope : String) (inputHash : Hash)
: FilePath :=
  cache.dir / "locks" / scope / inputHash.toString

/-- Whether `LAKE_NO_BUILD_LOCK` turns Lake's build locks off. -/
public def isBuildLockDisabled : BaseIO Bool := do
  return (← IO.getEnv "LAKE_NO_BUILD_LOCK").bind envToBool? |>.getD false

/-- A held input lock (see `acquireInputLock?`). -/
public structure InputLock where
  handle : IO.FS.Handle

/-- Releases the input lock. Never deletes its file. -/
public def InputLock.release (lock : InputLock) : BaseIO Unit :=
  discard <| lock.handle.unlock.toBaseIO

builtin_initialize inputLockWarned : IO.Ref Bool ← IO.mkRef false

/-- The process's standard error. Within a job, `IO.getStderr` is the job's log (`withLoggedIO`). -/
builtin_initialize processStderr : IO.FS.Stream ← IO.getStderr

/-- `none` means cancellation, not a lock failure: it must not enter the unlocked fallback. -/
def lockInputFile (file : FilePath) (cancelTk? : Option IO.CancelToken) :
    IO (Option (IO.FS.Handle × Option Nat)) := do
  let canceled : BaseIO Bool := match cancelTk? with
    | some tk => tk.isSet
    | none => pure false
  if (← canceled) then return none
  createParentDirs file
  let h ← IO.FS.Handle.mk file .append
  if (← h.tryLock) then
    return some (h, none)
  let start ← IO.monoMsNow
  let acquired ← IO.ofExcept <| ← IO.wait <| ← IO.asTask (prio := .dedicated) do
    repeat
      if (← canceled) then return false
      if (← h.tryLock) then return true
      IO.sleep 20
    return false
  unless acquired do return none
  return some (h, some ((← IO.monoMsNow) - start))

/--
Takes the input lock of the input `inputHash` of `scope`, waiting while another process holds it.
Returns `none` if the lock is off or could not be taken; the job should then build without it.
Cancellation is checked before opening the file, while waiting, and after acquisition.
-/
public def acquireInputLock? (scope : String) (inputHash : Hash) : JobM (Option InputLock) := do
  if (← isBuildLockDisabled) || (← getNoBuild) then
    return none
  let cancelTk? := (← getBuildContext).cancelTk?
  let canceled : BaseIO Bool := match cancelTk? with
    | some tk => tk.isSet
    | none => pure false
  let file := (← getLakeCache).inputLockFile scope inputHash
  match (← (lockInputFile file cancelTk?).toBaseIO) with
  | .error e =>
    if (← canceled) then Job.cancelJob
    let err := (toString e).replace "\n  " "; " |>.replace "\n" " "
    let msg := s!"could not lock '{file}': {err}; building without the input lock"
    logVerbose msg
    unless (← inputLockWarned.swap true) do
      discard <| (processStderr.putStrLn s!"warning: {msg}" *> processStderr.flush).toBaseIO
    return none
  | .ok none => Job.cancelJob
  | .ok (some (handle, waited?)) =>
    let lock : InputLock := {handle}
    if (← canceled) then
      lock.release
      Job.cancelJob
    if let some ms := waited? then
      logVerbose s!"waited {ms / 1000}.{ms % 1000 / 100} s for another Lake process \
        to build this input ({file})"
    return some lock
