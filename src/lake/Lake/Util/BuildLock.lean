/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Init.System.IO
public import Lean.Util.ModuleUsage.Basic
import Lake.Config.InstallPath
import Lake.Util.Proc
import Init.Data.String
import Init.Data.ToString.Macro
import Init.While
import Init.Data.Array
import Init.Data.Array.QSort
import Init.Data.Repr

/-! # Taking build locks without waiting for an ancestor

A Lake process that holds a build lock (`.lake/build.lock`) runs other processes, and one of them can be a Lake process
of its own (a custom target, `lean` elaborating an `#eval`, a `lake exe` program, a script) that needs a lock it holds.
Its wait would never end: the holder waits for it. `acquireBuildLocks` finds the holder of each lock of its set that it
cannot take, before it waits for any of them, and when a holder is this process or an ancestor of it, fails at once with
an error that names the holder.

Each holder of a build lock also holds an exclusive `flock` on the lock's holder file (`holderFile`), in which it writes
its PID and PID namespace and a newline, from just after it takes the build lock until just before it releases it. That
second lock is never inherited. A process that cannot take the build lock takes the holder file's lock shared, without
waiting: when it gets it, no Lake process names itself there now, and the file's contents are stale (written by a holder
that ended, or by something that is not Lake); only when it cannot does the file name the build lock's current holder,
and only a line that ends with its newline is read. PIDs are compared only within one PID namespace (on Linux, the
device and inode of `/proc/self/ns/pid`), or where neither side can know one (without `/proc`). When no holder is named,
the process waits, as it does for a holder that is not an ancestor.

A lock that this same process already holds is known without its holder file (`heldBuildLockIds`), which Windows
cannot read under the lock.

Locks are taken in the order of their lock files' device and inode, which every process sees the same whatever path it
reaches them by, so two processes never wait for each other.
-/

open System

namespace Lake

/-- The file in which the holder of the build lock `lockFile` names itself: its PID and PID namespace. -/
public def holderFile (lockFile : FilePath) : FilePath :=
  lockFile.withFileName (lockFile.fileName.getD "build.lock" ++ ".holder")

/-- The device and inode of `path`, or `none` where they cannot be read (on Windows). -/
def fileId? (path : FilePath) : BaseIO (Option (UInt64 × UInt64)) := do
  match ← (Lean.ModuleUsage.fileStamp path).toBaseIO with
  | .ok (some s) => return some (s.dev, s.ino)
  | _ => return none

/-- This process's PID namespace, as the device and inode of `/proc/self/ns/pid`, or `""` where it cannot be read. -/
def pidNamespace : BaseIO String := do
  return match ← fileId? "/proc/self/ns/pid" with
    | some (dev, ino) => s!"{dev}:{ino}"
    | none => ""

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
    -- Through `spawnProc`, as every process Lake's own code starts (tests/lake/tests/spawnSites)
    match ← (outputProc {cmd := "ps", args := #["-o", "ppid=", "-p", toString pid]}).toBaseIO with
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
its PID namespace (`""` if it could not know one). -/
def namedHolder? (lockFile : FilePath) : BaseIO (Option (UInt32 × String)) := do
  let .ok h ← (IO.FS.Handle.mk (holderFile lockFile) .read).toBaseIO | return none
  match ← (h.tryLock (exclusive := false)).toBaseIO with
  | .ok true =>
    discard <| h.unlock.toBaseIO
    return none
  | .ok false =>
    let .ok text ← h.readToEnd.toBaseIO | return none
    -- A line still being written is not read
    unless text.endsWith "\n" do return none
    match text.trimAscii.copy.splitOn " " with
    | [pid] => pure (pid.toNat?.map (·.toUInt32, ""))
    | [pid, ns] => pure (pid.toNat?.map (·.toUInt32, ns))
    | _ => pure none
  | .error _ => return none

/-- The holder of `lockFile` that is this process or an ancestor of it, if its holder file names one. -/
public def ancestorHolder? (lockFile : FilePath) : BaseIO (Option UInt32) := do
  let some (pid, ns) ← namedHolder? lockFile | return none
  unless ns == (← pidNamespace) do return none
  return if (← ancestry).contains pid then some pid else none

/-- A build lock that this process holds (`acquireBuildLocks`): the lock file's handle, which spawned processes may
inherit, the holder file's, which they never do, and the lock file's device and inode. -/
public structure BuildLockHold where
  lock : IO.FS.Handle
  holder? : Option IO.FS.Handle
  id : UInt64 × UInt64

/-- The build locks this process holds (`acquireBuildLocks`). -/
builtin_initialize heldBuildLocks : IO.Ref (Array BuildLockHold) ← IO.mkRef #[]

/-- Releases the hold: the holder file's lock first, so that no process sees it named after it ended. -/
public def BuildLockHold.release (hold : BuildLockHold) : IO Unit := do
  if let some h := hold.holder? then h.unlock
  heldBuildLockIds.modify (·.erase hold.id)
  heldBuildLocks.modify (·.filter (·.id != hold.id))
  hold.lock.unlock

/-- Releases every build lock this process holds, before it hands its work to another Lake and exits (a restart after
a toolchain update), which would otherwise find them held by its ancestor. -/
public def releaseAllBuildLocks : IO Unit := do
  for hold in ← heldBuildLocks.get do hold.release

/-- The order in which every Lake process takes build locks: by the lock file's device, then its inode. -/
def lockIdLt (a b : UInt64 × UInt64) : Bool :=
  a.1 < b.1 || (a.1 == b.1 && a.2 < b.2)

/-- The build locks that this process and the processes it runs under hold (`heldBuildLocksVar`). -/
def outerLockIds : BaseIO (Array (UInt64 × UInt64)) := do
  let inherited := ((← IO.getEnv heldBuildLocksVar).getD "").splitOn " " |>.filterMap fun entry =>
    match entry.splitOn ":" with
    | [dev, ino] => do pure ((← dev.toNat?).toUInt64, (← ino.toNat?).toUInt64)
    | _ => none
  return inherited.toArray ++ (← heldBuildLockIds.get)

/-- The error for a lock that this process or an ancestor of it holds: `pid` if known. -/
def ancestorHolds (lockFile : FilePath) (pid? : Option UInt32) : IO IO.Error := do
  let me ← IO.Process.getPID
  let holder := match pid? with
    | some pid => if pid == me then "this Lake process" else s!"Lake process {pid}, which this one runs under"
    | none => "a Lake process this one runs under"
  return IO.userError s!"build lock '{lockFile}' is held by {holder}: a Lake build run from inside the build that \
    holds the lock cannot wait for it to end. Run it after that build, or as a target of that build."

/-- Names this process in the holder file of the lock it now holds. A prober holds the holder file's lock shared only
for a moment, so this waits for it a little, and leaves the file as it is if a prober stays. -/
def nameHolder (lockFile : FilePath) : IO (Option IO.FS.Handle) := do
  try
    -- Created if missing, then opened without truncating it: a prober may be reading it
    discard <| IO.FS.Handle.mk (holderFile lockFile) .append
    let hh ← IO.FS.Handle.mk (holderFile lockFile) .readWrite
    let mut locked := false
    for _ in [0:100] do
      if ← hh.tryLock then
        locked := true
        break
      IO.sleep 10
    unless locked do return none
    hh.truncate
    hh.rewind
    hh.putStr s!"{← IO.Process.getPID} {← pidNamespace}\n"
    hh.flush
    return some hh
  catch _ => return none

/-- The error for a lock that another process holds and that comes before a lock the processes this one runs under
hold, in the order `lockIdLt`. -/
def orderBlocks (lockFile : FilePath) : IO IO.Error := do
  let holder := match ← namedHolder? lockFile with
    | some (pid, _) => s!"Lake process {pid}"
    | none => "another process"
  return IO.userError s!"build lock '{lockFile}' is held by {holder}, and this Lake runs inside a build that holds a \
    build lock that comes after it in the order Lake takes them: that process could be waiting for the build, so this \
    one cannot wait for it. Run it after that build, or as a target of that build."

/--
Opens and takes each build lock of `locks` (lock files, each with the line `waiting` prints while it waits for it),
exclusively, in the order of their devices and inodes (`lockIdLt`), and names this process in each one's holder file.
Before it waits for any of them, it fails at once with an error naming the holder if one that it cannot take is held by
this process or an ancestor of it, since that wait would never end. It also never waits for a lock that the processes
it runs under hold (`outerLockIds`), or one that comes before one of theirs: the holder could be a build that waits for
that later lock, which the build this one runs under holds while it waits for this one. On an error, releases what it
took.
-/
public def acquireBuildLocks (locks : Array (FilePath × String)) : IO (Array BuildLockHold) := do
  let mut opened : Array ((UInt64 × UInt64) × FilePath × String × IO.FS.Handle) := #[]
  for (lockFile, waiting) in locks do
    let h ← IO.FS.Handle.mk lockFile .append
    let id ← match ← fileId? lockFile with
      | some id => pure id
      | none => pure (0, hash (← IO.FS.realPath lockFile).toString)
    unless opened.any (·.1 == id) do
      opened := opened.push (id, lockFile, waiting, h)
  let sorted := opened.qsort fun (a, _) (b, _) => a.1 < b.1 || (a.1 == b.1 && a.2 < b.2)
  -- No wait can end while this process or an ancestor holds a lock of the set
  for (id, lockFile, _, h) in sorted do
    if (← heldBuildLockIds.get).contains id then throw (← ancestorHolds lockFile (some (← IO.Process.getPID)))
    if ← h.tryLock then
      h.unlock
    else if let some pid ← ancestorHolder? lockFile then
      throw (← ancestorHolds lockFile (some pid))
  let outer ← outerLockIds
  let mut held : Array BuildLockHold := #[]
  try
    for (id, lockFile, waiting, h) in sorted do
      unless ← h.tryLock do
        -- A busy lock that the processes this one runs under hold is theirs (their holder file may be unreadable: on
        -- Windows, or from another PID namespace)
        if outer.contains id then throw (← ancestorHolds lockFile none)
        if outer.any (lockIdLt id ·) then throw (← orderBlocks lockFile)
        IO.eprintln waiting
        h.lock
      heldBuildLockIds.modify (·.push id)
      let hold := {lock := h, holder? := ← nameHolder lockFile, id}
      heldBuildLocks.modify (·.push hold)
      held := held.push hold
  catch e =>
    for hold in held do hold.release
    throw e
  return held

/-- Whether `LAKE_NO_BUILD_LOCK` turns Lake's build locks off. -/
public def isBuildLockDisabled : BaseIO Bool := do
  return (← IO.getEnv "LAKE_NO_BUILD_LOCK").bind envToBool? |>.getD false

/-- The lock files of `lakeDirs` that can be opened, creating each directory. -/
public def openableLockFiles (lakeDirs : Array FilePath) : IO (Array FilePath) :=
  lakeDirs.filterMapM fun lakeDir => do
    let lockFile := lakeDir / "build.lock"
    try
      IO.FS.createDirAll lakeDir
      discard <| IO.FS.Handle.mk lockFile .append
      return some lockFile
    catch _ => return none

/--
Runs `act` holding the build locks of the packages whose `.lake` directories are `lakeDirs`, the workspace root's first
(`acquireBuildLocks`), for a change to a workspace's packages outside a build (`lake update`, a first resolve,
`lake unpack`), so that it never runs while a build uses them. With `LAKE_NO_BUILD_LOCK=1` it takes none; a lock file
that cannot be opened is skipped.
-/
public def withPackageLocks [Monad m] [MonadLiftT IO m] [MonadFinally m] (lakeDirs : Array FilePath) (act : m α) :
    m α := do
  let holds ← liftM (m := IO) do
    if ← isBuildLockDisabled then return #[]
    let files ← openableLockFiles lakeDirs
    acquireBuildLocks <| files.map fun (f : FilePath) =>
      let what := if lakeDirs[0]?.any (· / "build.lock" == f) then "this workspace"
        else s!"the package in {(f.parent.bind (·.parent)).getD f}"
      (f, s!"waiting for another Lake process building {what} to finish (lock: {f})")
  try act finally
    liftM (m := IO) <| holds.forM (·.release)

end Lake
