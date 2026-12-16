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

/-- The reading (`ModuleUsage.monoNow`) at which this process last started rewriting each file under a locked build
directory (`noteRewrites`): a write over a file that a check saw, such as a promotion's, which goes past
`Module.clearOutputArtifacts`. -/
public builtin_initialize buildRewrites : Std.Mutex (Std.HashMap FilePath UInt64) ← Std.Mutex.new {}

/-- Records that this process is about to rewrite or remove `files` (`buildRewrites`): an observation of one of them
taken before this does not stand for its bytes after (`lockedSince?`). -/
public def noteRewrites (files : Array FilePath) : BaseIO Unit := do
  if (← lockedBuildDirs.get).isNone then return
  let t ← ModuleUsage.monoNow
  buildRewrites.atomically (modify fun m => files.foldl (fun m f => m.insert f t) m)

/-- When every file of `paths` is under a build directory that this process holds the build lock over
(`lockedBuildDirs`): the reading after which a check's observation of their stamps stands for the rest of the build,
the lock's reading or the last rewrite of one of them (`buildRewrites`), whichever is later. `none` otherwise. -/
public def lockedSince? (paths : Array FilePath) : BaseIO (Option UInt64) := do
  let some (tLock, dirs) ← lockedBuildDirs.get | return none
  unless paths.all fun p => dirs.any fun d => p.toString.startsWith d do return none
  let rewrites ← buildRewrites.atomically get
  return paths.foldl (fun t p => max t ((rewrites.get? p).getD 0)) tLock

end Lake
