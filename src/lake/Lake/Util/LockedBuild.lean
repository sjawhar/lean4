/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lean.Util.ModuleUsage.Basic
public import Init.System.FilePath
public import Std.Sync.Mutex
public import Std.Data.HashMap
public import Init.Data.Array.QSort
import Init.Data.String

/-! # Files only this build writes

What a Lake process that holds the workspace build lock knows about the files under the build directories that lock
protects: when it took the lock, and when it last started to rewrite each file there. The usage cutoff's checks take an
observation of such a file for the rest of the build (`lockedSince?`).
-/

open System Lean

namespace Lake

/--
The build directories that this process's hold of the workspace build lock protects, with the reading
(`ModuleUsage.monoNow`) taken after it took the lock (`lockBuildDirs`), if it holds one: no other Lake process writes
under them until this process ends. A file there that a check of this build saw with its stamp after that reading, and
after this process last rewrote it (`buildRewrites`), still has that stamp: only this process writes it. The
usage-cutoff checks take such an observation for the rest of the build (`lockedSince?`) instead of seeing the file again
in each decision, which another workspace's build makes necessary only for files outside these directories.
-/
public builtin_initialize lockedBuildDirs : IO.Ref (Option (UInt64 × Array String)) ← IO.mkRef none

/-- Records that this process holds the workspace build lock over `dirs` from now on (`lockedBuildDirs`). -/
public def lockBuildDirs (dirs : Array FilePath) : BaseIO Unit := do
  let t ← ModuleUsage.monoNow
  lockedBuildDirs.set (some (t, dirs.map fun d => d.toString ++ s!"{FilePath.pathSeparator}"))

/-- Records that this process no longer holds the build locks (`lockedBuildDirs`). An observation or a check taken
under a hold ends with it: a later hold starts from a later reading. -/
public def clearBuildDirs : BaseIO Unit :=
  lockedBuildDirs.set none

/-- For each file under a locked build directory that this process wrote or writes (`beginRewrites`, `endRewrites`): the
reading at which it last began or ended a write of it, and how many of its writes are under way. A check of the file
stands for the build only after the latest such reading, and none stands while a write is under way (`lockedSince?`). -/
public builtin_initialize buildRewrites : Std.Mutex (Std.HashMap FilePath (UInt64 × Nat)) ← Std.Mutex.new {}

/-- Records that this process begins to rewrite or remove `files`: until the matching `endRewrites`, no check of them
stands for the build (`lockedSince?`). A write that fails before its end leaves them so, which costs only checks. -/
public def beginRewrites (files : Array FilePath) : BaseIO Unit := do
  if (← lockedBuildDirs.get).isNone then return
  let t ← ModuleUsage.monoNow
  buildRewrites.atomically <| modify fun m => files.foldl (init := m) fun m f =>
    m.insert f (t, ((m.get? f).map (·.2)).getD 0 + 1)

/-- Records that this process has written `files` (after `beginRewrites`, or alone after a write that no check can
overlap): a check of them stands only after now. -/
public def endRewrites (files : Array FilePath) : BaseIO Unit := do
  if (← lockedBuildDirs.get).isNone then return
  let t ← ModuleUsage.monoNow
  buildRewrites.atomically <| modify fun m => files.foldl (init := m) fun m f =>
    m.insert f (t, ((m.get? f).map (·.2)).getD 0 - 1)

/-- Runs `act`, which rewrites or removes `files`, between `beginRewrites` and `endRewrites`. -/
public def withRewrites [Monad m] [MonadLiftT BaseIO m] [MonadFinally m] (files : Array FilePath) (act : m α) :
    m α := do
  liftM (beginRewrites files)
  try act finally liftM (endRewrites files)

/-- When every file of `paths` is under a build directory that this process holds the build lock over
(`lockedBuildDirs`) and none is being written (`buildRewrites`): the reading after which a check's observation of their
stamps stands for the rest of the build, the lock's reading or the latest begin or end of a write of one of them,
whichever is later. `none` otherwise. -/
public def lockedSince? (paths : Array FilePath) : BaseIO (Option UInt64) := do
  let some (tLock, _dirs) ← lockedBuildDirs.get | return none
  -- SCRATCH removal control: reuse also for files outside the locked build directories
  let rewrites ← buildRewrites.atomically get
  let mut since := tLock
  for p in paths do
    if let some (t, n) := rewrites.get? p then
      if n > 0 then return none
      since := max since t
  return some since

end Lake
