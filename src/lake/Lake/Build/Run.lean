/-
Copyright (c) 2021 Mac Malone. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Authors: Mac Malone, Gabriel Ebner, Sebastian Ullrich
-/
module

prelude
public import Lake.Config.Workspace
import Std.Sync.Mutex
import Std.Internal.UV.Timer
import Lake.Config.Monad
import Lake.Build.Job.Monad
import Lake.Build.Index
import Lake.Build.StampStore
import Init.Omega
import Lake.Util.JsonObject
import Lake.Util.IO
import Lake.Config.PushQueue
import Lake.Build.Claim
import Lake.Build.InputLock
import Lake.Build.RemoteExec
import Lake.Util.Sha256
import Lake.Version
public import Lean.Data.Json
public import Std.Data.HashMap
public import Std.Data.HashSet
import Init.Data.String.Search
import Init.Data.String.TakeDrop
import Init.Data.String.Legacy
import Init.Data.String.Pattern.String
import Init.Data.Array.QSort
import Init.Data.ToString.Macro
import Init.While

/-! # Build Runner

This module defines the top-level functions used to execute a
Lake build, monitor its progress, and await the result.
-/

open System Lean

namespace Lake

/-- Unicode icons that make up the spinner in animation order. -/
def Monitor.spinnerFrames :=
  #['⣾','⣷','⣯','⣟','⡿','⢿','⣻','⣽']

/--
Ends the monitor's sleep between two polls once every job it saw unfinished has finished, so that a build does not
wait for the next poll after its last job (see `Monitor.sleep`).
-/
structure MonitorWake where
  /--
  How many of the jobs the monitor saw unfinished have not finished yet. The thread that finishes a job decrements it
  (`watch`); `IO.Ref.modifyGet` is atomic on a ref that threads share.
  -/
  pending : IO.Ref Nat
  /-- Whether the sleep should end: `pending` reached zero, or the poll interval passed. -/
  woken : Std.Mutex Bool
  condvar : Std.Condvar

def MonitorWake.new : BaseIO MonitorWake :=
  return {pending := ← IO.mkRef 0, woken := ← Std.Mutex.new false, condvar := ← Std.Condvar.new}

def MonitorWake.signal (self : MonitorWake) : BaseIO Unit := do
  self.woken.atomically (set true)
  self.condvar.notifyAll

/--
Counts `job` in `pending` until it finishes. The monitor calls it once per job: at its start for the initial jobs, and
for the other jobs when it first sees them unfinished.
-/
def MonitorWake.watch (self : MonitorWake) (job : OpaqueJob) : BaseIO Unit := do
  self.pending.modify (· + 1)
  BaseIO.chainTask (sync := true) job.task fun _ => do
    if (← self.pending.modifyGet fun n => (n - 1, n - 1)) == 0 then
      self.signal

/-- Sleeps for `ms` milliseconds, or until every watched job has finished, whichever comes first. -/
def MonitorWake.sleep (self : MonitorWake) (ms : Nat) : BaseIO Unit := do
  let timer? ← (do
    let timer ← Std.Internal.UV.Timer.mk ms.toUInt64 false
    let tick ← timer.next
    -- A stopped timer drops its promise, which then resolves to `none`. `sync`: the libuv loop thread signals, as no
    -- pool worker may be free; `signal` only takes the wake mutex.
    BaseIO.chainTask (sync := true) tick.result? fun r? => if r?.isSome then self.signal else pure ()
    return timer : IO _).toBaseIO
  match timer? with
  | .ok timer =>
    self.woken.atomicallyOnce self.condvar get (set false)
    discard <| timer.stop.toBaseIO
  | .error _ =>
    IO.sleep ms.toUInt32

/-- Context of the Lake build monitor. -/
structure MonitorContext where
  jobs : JobQueue
  out : IO.FS.Stream
  outLv : LogLevel
  failLv : LogLevel
  minAction : JobAction
  showOptional : Bool
  useAnsi : Bool
  showProgress : Bool
  showTime : Bool
  /-- The longest time between two polls of the jobs (in milliseconds). -/
  updateFrequency : Nat
  /-- Whether to set `cancelTk?` on the first required target failure (`--fail-fast`). -/
  failFast : Bool := false
  /-- The build's cancellation token, if any. -/
  cancelTk? : Option IO.CancelToken := none
  wake : MonitorWake

@[inline, instance_reducible] def MonitorContext.logger (ctx : MonitorContext) : MonadLog BaseIO :=
  .stream ctx.out ctx.outLv ctx.useAnsi

/-- State of the Lake build monitor. -/
structure MonitorState where
  jobNo : Nat := 0
  totalJobs : Nat := 0
  wantsRebuild : Bool := false
  failures : Array String
  resetCtrl : String
  lastUpdate : Nat
  spinnerIdx : Fin Monitor.spinnerFrames.size := ⟨0, by decide⟩

/-- Monad of the Lake build monitor. -/
abbrev MonitorM := ReaderT MonitorContext <| StateT MonitorState BaseIO

@[inline] def MonitorM.run
  (ctx : MonitorContext) (s : MonitorState) (self : MonitorM α)
: BaseIO (α × MonitorState) :=
  StateT.run (ReaderT.run self ctx) s

/--
The ANSI escape sequence for clearing the current line
and resetting the cursor back to the start.
-/
def Ansi.resetLine : String :=
  "\x1B[2K\r"

/-- Like `IO.FS.Stream.flush`, but ignores errors. -/
@[inline] def flush (out : IO.FS.Stream) : BaseIO PUnit :=
  out.flush |>.catchExceptions fun _ => pure ()

/-- Like `IO.FS.Stream.putStr`, but panics on errors. -/
@[inline] def print! (out : IO.FS.Stream) (s : String) : BaseIO PUnit :=
  out.putStr s |>.catchExceptions fun e =>
    panic! s!"[{decl_name%} failed: {e}] {repr s}"

namespace Monitor

@[inline] def print (s : String) : MonitorM PUnit := do
  print! (← read).out s

@[inline] nonrec def flush : MonitorM PUnit := do
  flush (← read).out

def renderProgress
  (running unfinished : Array OpaqueJob) (h : 0 < unfinished.size)
: MonitorM PUnit := do
  let {jobNo, totalJobs, ..} ← get
  let {useAnsi, showProgress, ..} ← read
  if showProgress ∧ useAnsi then
    let spinnerIcon ← modifyGet fun s =>
        (spinnerFrames[s.spinnerIdx], {s with spinnerIdx := s.spinnerIdx + ⟨1, by decide⟩})
    let resetCtrl ← modifyGet fun s => (s.resetCtrl, {s with resetCtrl := Ansi.resetLine})
    let caption :=
      -- Prefer the newest running job.
      -- This avoids the monitor focusing too long on any one job.
      -- (e.g., "Running job computation")
      if _ : 0 < running.size then
        s!"Running {running[running.size - 1].caption} (+ {running.size - 1} more)"
      else
        s!"Running {unfinished[unfinished.size - 1].caption}"
    print s!"{resetCtrl}{spinnerIcon} [{jobNo}/{totalJobs}] {caption}"
    flush

def reportJob (job : OpaqueJob) : MonitorM PUnit := do
  let {jobNo, totalJobs, ..} ← get
  let {failLv, outLv, showOptional, out, useAnsi, showProgress, minAction, showTime, ..} ← read
  let {task, caption, optional, ..} := job
  let {log, action, wantsRebuild, buildTime, ..} := task.get.state
  let maxLv := log.maxLv
  let failed := strictAnd log.hasEntries (maxLv ≥ failLv)
  let canceled := task.get.isCanceled && !failed
  -- A job whose result is an error failed, even if its log holds no failure (e.g., it awaited a
  -- registered job, whose result reaches it without its log)
  let errored := !canceled && task.get matches .error ..
  if wantsRebuild then
    modify fun s => if s.wantsRebuild then s else {s with wantsRebuild := true}
  if failed && !optional then
    modify fun s => {s with failures := s.failures.push caption}
  let hasOutput := failed || (log.hasEntries && maxLv ≥ outLv)
  let showJob :=
    (!optional || showOptional) &&
    (hasOutput || canceled || (showProgress && !useAnsi && action ≥ minAction))
  if showJob then
    let verb := if canceled then "Canceled" else action.verb (failed || errored)
    let icon :=
      if hasOutput then maxLv.icon else if canceled then '⊘' else if errored then '✖' else '✔'
    let opt := if optional then " (Optional)" else ""
    let time := if showTime && buildTime > 0 then s!" ({formatTime buildTime})" else ""
    let caption := s!"{icon} [{jobNo}/{totalJobs}]{opt} {verb} {caption}{time}"
    let caption :=
      if useAnsi then
        let color :=
          if hasOutput then maxLv.ansiColor else if canceled then "33" else if errored then "31" else "32"
        Ansi.chalk color caption
      else
        caption
    let resetCtrl ← modifyGet fun s => (s.resetCtrl, {s with resetCtrl := ""})
    print s!"{resetCtrl}{caption}\n"
    if hasOutput then
      let outLv := if failed then .trace else outLv
      log.replay (logger := .stream out outLv useAnsi)
    flush
where
  formatTime ms :=
    if ms > 10000 then s!"{ms / 1000}s"
    else if ms > 1000 then s!"{(ms) / 1000}.{(ms+50) / 100 % 10}s"
    else s!"{ms}ms"

def drainQueue : MonitorM (Array OpaqueJob) := do
  -- The queue holds the most recently registered job first (see `JobQueue`).
  let newJobs := (← (← read).jobs.modifyGet ((·, []))).toArray.reverse
  modify fun s => {s with totalJobs := s.totalJobs + newJobs.size}
  return newJobs

def scanJobs (new unfinished : Array OpaqueJob) : MonitorM (Array OpaqueJob × Array OpaqueJob) := do
  let pollJobs := fun (isNew : Bool) (running, unfinished) job => do
    match (← IO.getTaskState job.task) with
    | .finished =>
      reportJob job
      modify fun s => {s with jobNo := s.jobNo + 1}
      return (running, unfinished)
    | .running =>
      if isNew then (← read).wake.watch job
      return (running.push job, unfinished.push job)
    | .waiting =>
      if isNew then (← read).wake.watch job
      return (running, unfinished.push job)
  let r ← unfinished.foldlM (pollJobs false) (#[], #[])
  new.foldlM (pollJobs true) r

def sleep : MonitorM PUnit := do
  let now ← IO.monoMsNow
  let lastUpdate := (← get).lastUpdate
  let sleepTime : Nat := (← read).updateFrequency - (now - lastUpdate)
  if sleepTime > 0 then
    (← read).wake.sleep sleepTime
  let now ← IO.monoMsNow
  modify fun s => {s with lastUpdate := now}

partial def loop
  (new unfinished : Array OpaqueJob)
: MonitorM PUnit := do
  let (running, unfinished) ← scanJobs new unfinished
  let ctx ← read
  if ctx.failFast then
    if let some tk := ctx.cancelTk? then
      unless (← get).failures.isEmpty do
        tk.set
  if h : 0 < unfinished.size then
    renderProgress running unfinished h
    sleep
    let new ← drainQueue
    loop new unfinished
  else
    -- Must recheck queue for new tasks before terminating the loop.
    -- Finished tasks may have registered new tasks.
    let new ← drainQueue
    if 0 < new.size then
      loop new unfinished

def main (init : Array OpaqueJob) : MonitorM PUnit := do
  init.forM ((← read).wake.watch ·)
  let new ← drainQueue
  loop new init
  let resetCtrl ← modifyGet fun s => (s.resetCtrl, {s with resetCtrl := ""})
  unless resetCtrl.isEmpty do
    print resetCtrl
    flush

end Monitor

/-- **For internal use only.** -/
public structure MonitorResult where
  wantsRebuild : Bool
  failures : Array String
  numJobs : Nat

@[inline] def MonitorResult.isOk (self : MonitorResult) : Bool :=
  self.failures.isEmpty

def mkMonitorContext
  (cfg : BuildConfig) (jobs : JobQueue)
  (cancelTk? : Option IO.CancelToken := none)
: BaseIO MonitorContext := do
  let out ← cfg.out.get
  let useAnsi ← cfg.ansiMode.isEnabled out
  let outLv := cfg.outLv
  let failLv := cfg.failLv
  let isVerbose := cfg.verbosity = .verbose
  let showProgress := cfg.showProgress
  let minAction := if isVerbose then .unknown else .unpack
  let showOptional := isVerbose
  let showTime := isVerbose || !useAnsi
  let updateFrequency := 100
  return {
    jobs, out, failLv, outLv, minAction, showOptional
    useAnsi, showProgress, showTime, updateFrequency, cancelTk?
    failFast := cfg.failFast
    wake := ← MonitorWake.new
  }

def monitorJobs'
  (ctx : MonitorContext)
  (initJobs : Array OpaqueJob)
  (initFailures : Array String := #[])
  (resetCtrl : String := "")
: BaseIO MonitorResult := do
  let s := {
    resetCtrl
    lastUpdate := ← IO.monoMsNow
    failures := initFailures
  }
  let (_,s) ← Monitor.main initJobs |>.run ctx s
  return {
    failures := s.failures
    numJobs := s.totalJobs
    wantsRebuild := s.wantsRebuild
  }

/-- The job monitor function. An auxiliary definition for `runFetchM`. -/
@[inline, deprecated "Deprecated without replacement." (since := "2025-01-08")]
public def monitorJobs
  (initJobs : Array OpaqueJob)
  (jobs : IO.Ref (List OpaqueJob))
  (out : IO.FS.Stream)
  (failLv outLv : LogLevel)
  (minAction : JobAction)
  (showOptional useAnsi showProgress showTime : Bool)
  (resetCtrl : String := "")
  (initFailures : Array String := #[])
  (updateFrequency := 100)
: BaseIO MonitorResult := do
  let ctx := {
    jobs, out, failLv, outLv, minAction, showOptional
    useAnsi, showProgress, showTime, updateFrequency
    wake := ← MonitorWake.new
  }
  monitorJobs' ctx initJobs initFailures resetCtrl

/-- Exit code to return if `--no-build` is set and a build is required. -/
public def noBuildCode : ExitCode := 3

def BuildContext.saveOutputs
  [logger : MonadLog BaseIO] (bctx : BuildContext) (out : IO.FS.Stream) (outputsFile : FilePath)
: BaseIO Unit := do
  let some ref := bctx.outputsRef?
    | print! out "Build missing input-to-output mappings. (This is likely a bug in Lake.)\n"
      return
  let ws := bctx.workspace
  -- TODO: Carry proof index is in bounds in `BuildContext` when its workspace is non-opaque.
  let some pkg := ws.packages[bctx.outputsIdx]?
    | print! out "Tracked package not found. (This is likely a bug in Lake.)\n"
      return
  have : MonadWorkspace Id := ⟨ws⟩
  unless Id.run pkg.isArtifactCacheWritable do
    logWarning s!"{pkg.prettyName}: \
      the artifact cache is not enabled for this package, so the artifacts described \
      by the mappings produced by `-o` will not necessarily be available in the cache."
  let isVerbose := bctx.verbosity matches .verbose
  match (← (← ref.get).writeFile outputsFile pkg.isPlatformIndependent ∅) with
  | .ok _ log =>
    if !log.isEmpty && isVerbose then
      print! out "There were issues saving input-to-output mappings from the build:\n"
      log.replay
  | .error _ log =>
    print! out "Failed to save input-to-output mappings from the build.\n"
    if isVerbose then
      log.replay

structure BuildResult (α : Type u) extends MonitorResult where
  out : Except String α

instance : CoeOut (BuildResult α) MonitorResult := ⟨BuildResult.toMonitorResult⟩

@[inline] def BuildResult.isOk (self : BuildResult α) : Bool :=
  self.out.isOk

/--
Reports how the build ended: the jobs that logged failures, or that it succeeded. A build can fail
with no job that logged a failure (an `uncaught top-level build failure`, which the caller reports):
then neither is printed.
-/
def reportResult (cfg : BuildConfig) (out : IO.FS.Stream) (result : BuildResult α) : BaseIO Unit := do
  if result.failures.isEmpty then
    if result.isOk && cfg.showProgress && cfg.showSuccess then
      let numJobs := result.numJobs
      if numJobs == 0 then
        print! out "Nothing to build.\n"
      else
        let jobs := if numJobs == 1 then "1 job" else s!"{numJobs} jobs"
        if cfg.noBuild then
          print! out s!"All targets up-to-date ({jobs}).\n"
        else
          print! out s!"Build completed successfully ({jobs}).\n"
  else
    print! out "Some required targets logged failures:\n"
    result.failures.forM (print! out s!"- {·}\n")
    flush out

def monitorJob (ctx : MonitorContext) (job : Job α) : BaseIO (BuildResult α) := do
  let result ← monitorJobs' ctx #[job]
  if result.isOk then
    if let some a ← job.wait? then
      return {toMonitorResult := result, out := .ok a}
    else
      -- Computation job failed but was unreported in the monitor. This should be impossible.
      return {toMonitorResult := result, out := .error <|
        "uncaught top-level build failure (this is likely a bug in Lake)"}
  else
    return {toMonitorResult := result, out := .error "build failed"}

/--
The kept-module check settings from the environment: the checker command `LAKE_KEPT_CHECKER`, with
`LAKE_KEPT_CHECKER_TIMEOUT` (seconds without a reply, while requests are outstanding, before the
checker is killed; positive, default 900), and `LAKE_KEPT_EXCLUDE`, a file of module names, one per
line. The checker runs with the workspace toolchain's sysroot as `LEAN_SYSROOT`. It needs the usage
cutoff, which is off unless `LAKE_USAGE_CUTOFF` turns it on; its records say which modules may be
re-checked instead of compiled (`Module.usageVerdict`).
-/
def mkKeptCheck (ws : Workspace) : IO (Option KeptChecker × Lean.NameSet) := do
  let checker? ← do
    if ws.lakeEnv.usageCutoff && !ws.lakeEnv.usageCutoffKeep then pure none else
    let some cmd := (← IO.getEnv "LAKE_KEPT_CHECKER") | pure none
    if cmd.isEmpty then pure none else
    unless ws.lakeEnv.usageCutoff do
      throw <| IO.userError "LAKE_KEPT_CHECKER needs the usage cutoff (LAKE_USAGE_CUTOFF=1), whose \
        records say which modules may be re-checked instead of compiled"
    let timeout ← do
      let some s := (← IO.getEnv "LAKE_KEPT_CHECKER_TIMEOUT") | pure 900
      let some n := s.toNat?
        | throw <| IO.userError s!"LAKE_KEPT_CHECKER_TIMEOUT: expected seconds, got '{s}'"
      if n == 0 then
        throw <| IO.userError "LAKE_KEPT_CHECKER_TIMEOUT: must be at least 1 second, got '0'"
      pure n
    some <$> KeptChecker.new cmd ws.lakeEnv.lean.sysroot (timeout * 1000)
  let mut exclude : Lean.NameSet := {}
  if let some file := (← IO.getEnv "LAKE_KEPT_EXCLUDE") then
    for line in (← IO.FS.lines file) do
      let line := line.trimAscii.copy
      if line.isEmpty then continue
      let name := line.toName
      if name.isAnonymous then
        throw <| IO.userError s!"LAKE_KEPT_EXCLUDE: {file}: '{line}' is not a module name"
      exclude := exclude.insert name
  return (checker?, exclude)

/--
The last record of each path in the stamped digest log at `file` (`DigestLog`) whose file still has the recorded stamp,
or none if the log cannot be read. A log with more than 10,000 paths has each path's file stamped (in this task, off
the build's way): a record whose file is gone or changed can never be used again. The log is written again from the
records kept (a new file renamed over it) when it has bytes after its last intact record (a crash cut a record short,
or bytes were damaged: records appended after them would never be read), when more than a tenth of its paths are
dead, or when it holds more than twice as many records as paths. A process that appends meanwhile (a check without
the build lock, `Workspace.checkNoBuild`) loses its appends to the replaced file, which costs it hashes, never a wrong
one. Every append of this process waits for this read (`appendDigestLog`).
-/
def loadDigestLog (file : FilePath) :
    BaseIO (Std.HashMap FilePath (Lean.ModuleUsage.FileStamp × Lean.ModuleUsage.Digest)) := do
  let .ok bytes ← (IO.FS.readBinFile file).toBaseIO | return {}
  let (records, intact) := DigestLog.decode bytes
  let latest := records.foldl (fun m (p, s, d) => m.insert p (s, d)) ({} : Std.HashMap _ _)
  let live ← if latest.size ≤ 10000 then pure latest else
    latest.foldM (init := {}) fun m p (s, d) => do
      let now? := match (← (Lean.ModuleUsage.fileStamp p).toBaseIO) with
        | .ok s? => s?
        | .error _ => none
      return if now? == some s then m.insert p (s, d) else m
  if intact < bytes.size || 10 * (latest.size - live.size) > latest.size || records.size > 2 * latest.size then
    let compact := live.fold (fun b p (s, d) => b.append (DigestLog.encode p s d)) ByteArray.empty
    let tmp := file.addExtension s!"tmp.{← IO.Process.getPID}"
    discard <| (do IO.FS.writeBinFile tmp compact; IO.FS.rename tmp file : IO Unit).toBaseIO
  return live

/-- The workspace's stamped digest log (`DigestLogState`), read in a task, if usage cutoff is on. -/
def mkDigestLog (ws : Workspace) : BaseIO DigestLogState := do
  unless ws.lakeEnv.usageCutoff do
    return { loaded := .pure {}, file? := none, handle := ← Std.Mutex.new (some none) }
  let file := DigestLog.file ws.root.lakeDir
  return { loaded := ← BaseIO.asTask (loadDigestLog file), file? := some file, handle := ← Std.Mutex.new none }

def mkBuildContext
  (ws : Workspace) (cfg : BuildConfig) (jobs : JobQueue)
  (cancelTk? : Option IO.CancelToken := none) (moduleTimes? : Option ModuleTimes := none)
  (kept : Option KeptChecker × Lean.NameSet := (none, {}))
: BaseIO BuildContext := return {
  keptChecker? := kept.1
  keptExclude := kept.2
  opaqueWs := ws
  toBuildConfig := {cfg with
    macosxDeploymentTarget? := ← id do
      if System.Platform.isOSX then
        match cfg.macosxDeploymentTarget? with
        | some ver => return some ver
        | none =>
          -- TODO: Consider adding `MACOSX_DEPLOYMENT_TARGET` to `Lake.Env`
          return some <| (← IO.getEnv "MACOSX_DEPLOYMENT_TARGET").getD "99.0"
      else
        return cfg.macosxDeploymentTarget?
    cancelTk?
    }
  outputsRef? := ← id do
    if cfg.outputsFile?.isSome && cfg.outputsIdx < ws.packages.size then
      some <$> CacheRef.mk
    else
      return none
  registeredJobs := jobs
  moduleTimes?
  sidecarCache := ← Shards.new 1024 {}
  fileDigests := ← Shards.new 1024 {}
  digestLog := ← mkDigestLog ws
  kernelProviders := ← Std.Mutex.new {}
  remoteReadStatus := ← IO.mkRef {}
  usageViews := ← Shards.new 1024 {}
  usageFacts := ← Std.Mutex.new {}
  usageCutoffInFlight := ← IO.mkRef 0
  remoteStats := ← IO.mkRef {}
  leanTrace := .ofHash (pureHash ws.lakeEnv.leanGithash)
    s!"Lean {Lean.versionStringCore}, commit {ws.lakeEnv.leanGithash}"
  leanIncludeDirs := ← ws.packages.mapM fun pkg => do
    unless pkg.bootstrap do
      return none
    let dir := pkg.bootstrapIncludeDir
    let mut trace := BuildTrace.nil "Lean includes"
    -- Must be kept up-to-date with the files `lean.h` can include
    for header in #["lean.h", "config.h", "version.h", "mimalloc.h"] do
      let leanH := TextFilePath.mk <| dir / "lean" / header
      match ← (computeTrace (n := IO) leanH).toBaseIO with
      | .ok fileTrace =>
        trace := trace.mix fileTrace
      | .error (.noFileOrDirectory ..) =>
        -- some headers (e.g., `mimalloc.h`) are optional
        -- missing required headers will be caught during compilation
        continue
      | _ =>
        return none
    return some (dir, trace)
}

/--
Receives the store of each build that `Workspace.startBuild` starts, where set. The resident Lake
process sets it for its builds, so that `lake resident status` counts what they hold; an ordinary
build leaves it unset.
-/
public builtin_initialize buildStoreObserver : IO.Ref (Option (IO.Ref BuildStore → BaseIO Unit)) ←
  IO.mkRef none

/-! ## The link record

Every hard link that Lake makes goes through `hardLinkRecorded` (`Util/IO.lean`), which keeps the new name in this
process's list. At the end of each build, and of each `lake cache` command that links, `flushLinkRecord` appends the
list to the tree's record under `flock` on `<key>.lock` in the cache's `links/` (`<key>`: the first 32 hexadecimal
digits of the SHA-256 of the real path of the workspace's root), which is never replaced: the names to `<key>.jsonl`,
one stamp line for each directory in which the build recorded a name to `<key>.dirs.jsonl`. Each file starts with the
header `{"v":1,"root":…,"lake":…,"size":…}` (`size`: the file's size after that write). A name's line is
`{"p":…,"d":…,"i":…,"pd":…,"pi":…,"c":…,"f":…}`, a stamp line `{"dir":…,"d":…,"i":…,"c":…,"f":…,"k":…}`, where `k` is
the flush at which the directory's chain starts: the carry (`linkCarryCheck`, before the first function that a build
runs) keeps the `k` of a directory that nobody changed since its latest stamp. Past twice a header's `size` and 1 MiB,
a flush rewrites both files, the stamps first. The resident Lake process's keep reads the records.
-/

namespace LinkRecord

/-- The records' directory of the Lake cache at `cacheDir`. -/
public def recordDir (cacheDir : FilePath) : FilePath :=
  cacheDir / "links"

/-- The key of the tree whose root is `root` (the first 32 hexadecimal digits of the SHA-256 of its real path), with
that real path. -/
public def treeKey (root : FilePath) : IO (String × FilePath) := do
  let real ← IO.FS.realPath root
  return (((sha256Bytes real.toString.toUTF8).hex.take 32).toString, real)

public def natOf (j : Json) (k : String) : Option Nat :=
  (j.getObjValAs? Nat k).toOption

public def strOf (j : Json) (k : String) : Option String :=
  (j.getObjValAs? String k).toOption

def headerLine (root : FilePath) (size : Nat) : String :=
  (Json.mkObj [("v", toJson (1 : Nat)), ("root", toJson root.toString), ("lake", toJson versionString),
    ("size", toJson size)]).compress

/-- The header of a file whose lines after it take `body` bytes, with the file's size after the write. -/
def withHeader (root : FilePath) (body : Nat) : String := Id.run do
  let mut size := body
  for _ in [0:8] do
    let next := (headerLine root size).utf8ByteSize + 1 + body
    if next == size then break
    size := next
  return headerLine root size

def nameLine (n : LinkName) (f : Nat) : String :=
  (Json.mkObj [("p", toJson n.path.toString), ("d", toJson n.dev.toNat), ("i", toJson n.ino.toNat),
    ("pd", toJson n.pdev.toNat), ("pi", toJson n.pino.toNat), ("c", toJson n.ctime), ("f", toJson f)]).compress

def stampLine (dir : String) (d i c f k : Nat) : String :=
  (Json.mkObj [("dir", toJson dir), ("d", toJson d), ("i", toJson i), ("c", toJson c), ("f", toJson f),
    ("k", toJson k)]).compress

/-- The lines of `text` that are not empty. -/
public def textLines (text : String) : Array String :=
  (text.splitOn "\n").foldl (fun (ls : Array String) l => if l.isEmpty then ls else ls.push l) #[]

def joinLines (ls : Array String) : String :=
  ls.foldl (fun (s : String) l => s ++ l ++ "\n") ""

/-- The header of a file's lines, where it is the link record's (`v` 1). -/
public def headerOf (ls : Array String) : Option Json :=
  ls[0]?.bind (Json.parse · |>.toOption) |>.filter (natOf · "v" == some 1)

/-- The directory of a recorded name. -/
public def dirOf (p : String) : String :=
  ((FilePath.mk p).parent.getD "/").toString

/-! The record's lines as `Json.compress` writes them (`nameLine`, `stampLine`: keys in order, numbers with no sign,
fraction or leading `0`, strings with no escape) are read here without `Json.parse`, and give the values that it
gives; any other line goes to `Json.parse`. -/

/-- The index after the bytes `lit` where `bs` holds them from `i`. -/
def litAt (bs : ByteArray) (i : Nat) (lit : ByteArray) : Option Nat := Id.run do
  if i + lit.size > bs.size then return none
  for k in [0:lit.size] do
    if bs.get! (i + k) != lit.get! k then return none
  return some (i + lit.size)

/-- The natural number that the decimal digits of `bs` from `i` write, and the index after them; none where there is
no digit or a leading `0`. -/
def natAt (bs : ByteArray) (i : Nat) : Option (Nat × Nat) := Id.run do
  let mut j := i
  let mut n := 0
  while j < bs.size do
    let b := bs.get! j
    unless 48 ≤ b && b ≤ 57 do break
    n := n * 10 + (b - 48).toNat
    j := j + 1
  if j == i || (j > i + 1 && bs.get! i == 48) then return none
  return some (n, j)

/-- The string whose content starts at `i` in `bs`, with no escape or control character, and the index after its
closing quote. -/
def strAt (bs : ByteArray) (i : Nat) : Option (String × Nat) := Id.run do
  let mut j := i
  while j < bs.size do
    let b := bs.get! j
    if b == 34 then break
    if b == 92 || b < 32 then return none
    j := j + 1
  if j ≥ bs.size then return none
  return (String.fromUTF8? (bs.extract i j)).map (·, j + 1)

def nameLits : Array ByteArray :=
  #["{\"c\":", ",\"d\":", ",\"f\":", ",\"i\":", ",\"p\":\"", ",\"pd\":", ",\"pi\":", "}"].map String.toUTF8

def stampLits : Array ByteArray :=
  #["{\"c\":", ",\"d\":", ",\"dir\":\"", ",\"f\":", ",\"i\":", ",\"k\":", "}"].map String.toUTF8

/-- A name line's `p`, `d`, `i`, `pd`, `pi`, `c` and `f`, where the bytes of `bs` from `lo` to `hi` are such a line
as `nameLine` writes it. -/
def nameFields? (bs : ByteArray) (lo hi : Nat) : Option (String × Nat × Nat × Nat × Nat × Nat × Nat) := do
  let i ← litAt bs lo nameLits[0]!
  let (c, i) ← natAt bs i
  let i ← litAt bs i nameLits[1]!
  let (d, i) ← natAt bs i
  let i ← litAt bs i nameLits[2]!
  let (f, i) ← natAt bs i
  let i ← litAt bs i nameLits[3]!
  let (ino, i) ← natAt bs i
  let i ← litAt bs i nameLits[4]!
  let (p, i) ← strAt bs i
  let i ← litAt bs i nameLits[5]!
  let (pd, i) ← natAt bs i
  let i ← litAt bs i nameLits[6]!
  let (pi, i) ← natAt bs i
  let i ← litAt bs i nameLits[7]!
  if i != hi then none
  return (p, d, ino, pd, pi, c, f)

/-- A stamp line's `dir`, `d`, `i`, `c`, `f` and `k`, where the bytes of `bs` from `lo` to `hi` are such a line as
`stampLine` writes it. -/
def stampFields? (bs : ByteArray) (lo hi : Nat) : Option (String × Nat × Nat × Nat × Nat × Nat) := do
  let i ← litAt bs lo stampLits[0]!
  let (c, i) ← natAt bs i
  let i ← litAt bs i stampLits[1]!
  let (d, i) ← natAt bs i
  let i ← litAt bs i stampLits[2]!
  let (dir, i) ← strAt bs i
  let i ← litAt bs i stampLits[3]!
  let (f, i) ← natAt bs i
  let i ← litAt bs i stampLits[4]!
  let (ino, i) ← natAt bs i
  let i ← litAt bs i stampLits[5]!
  let (k, i) ← natAt bs i
  let i ← litAt bs i stampLits[6]!
  if i != hi then none
  return (dir, d, ino, c, f, k)

/-- The bounds of the lines of `bs` that are not empty, as `textLines` splits the text. -/
public def lineBounds (bs : ByteArray) : Array (Nat × Nat) := Id.run do
  let mut out : Array (Nat × Nat) := #[]
  let mut lo := 0
  for i in [0:bs.size] do
    if bs.get! i == 10 then
      if i > lo then out := out.push (lo, i)
      lo := i + 1
  if bs.size > lo then out := out.push (lo, bs.size)
  return out

/-- A name line's `p`, where it has one as a string, with its `d`, `i`, `pd`, `pi`, `c` and `f`, where it has each as a
natural number: from the bytes of `bs` from `lo` to `hi`, read as `nameFields?` reads them, else by `Json.parse`. -/
public def nameOf? (bs : ByteArray) (lo hi : Nat) :
    Option (String × Option (Nat × Nat × Nat × Nat × Nat × Nat)) := Id.run do
  if let some (p, d, i, pd, pi, c, f) := nameFields? bs lo hi then return some (p, some (d, i, pd, pi, c, f))
  let some l := String.fromUTF8? (bs.extract lo hi) | return none
  let some j := (Json.parse l).toOption | return none
  let some p := strOf j "p" | return none
  let (some d, some i, some pd, some pi, some c, some f) :=
    (natOf j "d", natOf j "i", natOf j "pd", natOf j "pi", natOf j "c", natOf j "f") | return some (p, none)
  return some (p, some (d, i, pd, pi, c, f))

/-- The `f` of a line: read as `nameFields?` or `stampFields?` reads it, else by `Json.parse`. -/
def lineF? (l : String) : Option Nat :=
  let bs := l.toUTF8
  match nameFields? bs 0 bs.size with
  | some (_, _, _, _, _, _, f) => some f
  | none => match stampFields? bs 0 bs.size with
    | some (_, _, _, _, f, _) => some f
    | none => (Json.parse l).toOption.bind (natOf · "f")

/-- A name line's `p` and `f`, where it has both: read as `nameFields?` reads it, else by `Json.parse`. -/
def namePF? (l : String) : Option (String × Nat) :=
  let bs := l.toUTF8
  match nameFields? bs 0 bs.size with
  | some (p, _, _, _, _, _, f) => some (p, f)
  | none => do
    let j ← (Json.parse l).toOption
    return (← strOf j "p", ← natOf j "f")

/-- A stamp line's `dir` and `f`, where it has both: read as `stampFields?` reads it, else by `Json.parse`. -/
def stampDirF? (l : String) : Option (String × Nat) :=
  let bs := l.toUTF8
  match stampFields? bs 0 bs.size with
  | some (dir, _, _, _, f, _) => some (dir, f)
  | none => do
    let j ← (Json.parse l).toOption
    return (← strOf j "dir", ← natOf j "f")

/-- A stamp line's fields, read as `stampFields?` reads them, else by `Json.parse`. -/
public def stampOf? (l : String) : Option (String × Nat × Nat × Nat × Nat × Nat) := Id.run do
  let bs := l.toUTF8
  if let some x := stampFields? bs 0 bs.size then return some x
  let some j := (Json.parse l).toOption | return none
  let some dir := strOf j "dir" | return none
  let (some d, some i, some c, some f, some k) :=
    (natOf j "d", natOf j "i", natOf j "c", natOf j "f", natOf j "k") | return none
  return some (dir, d, i, c, f, k)

/-- The header of the bytes `bs`, whose non-empty lines are `bounds` (`lineBounds`), where it is the link record's. -/
public def headerAt? (bs : ByteArray) (bounds : Array (Nat × Nat)) : Option Json := do
  let (lo, hi) ← bounds[0]?
  headerOf #[← String.fromUTF8? (bs.extract lo hi)]

/-- Folds `f` over each name line of the record `bs` (a tree's `<key>.jsonl`): its `p`, `d`, `i`, `pd`, `pi`, `c` and
`f`; `none` where the record's header is not the link record's (`v` 1). A line that does not parse (a last line that a
flush is still writing) is left out. -/
public def foldNames? {σ : Type} (bs : ByteArray) (init : σ) (f : σ → String × Nat × Nat × Nat × Nat × Nat × Nat → σ) :
    Option σ := Id.run do
  let bounds := lineBounds bs
  if (headerAt? bs bounds).isNone then return none
  let mut acc := init
  for (lo, hi) in bounds[1:] do
    if let some (p, some (d, i, pd, pi, c, n)) := nameOf? bs lo hi then
      acc := f acc (p, d, i, pd, pi, c, n)
  return some acc

/-- Each name line of the record `text` (a tree's `<key>.jsonl`): its `p`, `d`, `i`, `pd`, `pi`, `c` and `f`. A record
whose header is not the link record's (`v` 1) names nothing, and a line that does not parse (a last line that a flush
is still writing) is left out. -/
public def parseNames (text : String) : Array (String × Nat × Nat × Nat × Nat × Nat × Nat) :=
  (foldNames? text.toUTF8 #[] Array.push).getD #[]

/-- Each stamp line of the record `text` (a tree's `<key>.dirs.jsonl`): its `dir`, `d`, `i`, `c`, `f` and `k`, as
`parseNames` reads the names. -/
public def parseStamps (text : String) : Array (String × Nat × Nat × Nat × Nat × Nat) := Id.run do
  let ls := textLines text
  if (headerOf ls).isNone then return #[]
  let mut out := #[]
  for l in ls[1:] do
    if let some s := stampOf? l then out := out.push s
  return out

/-- A stamp line as read. -/
public structure Stamp where
  d : Nat
  i : Nat
  c : Nat
  f : Nat
  k : Nat
  deriving Inhabited

/-- Each directory's latest stamp line (the largest `f`; of two, the later) among the lines `ls`. -/
def latestOf (ls : Subarray String) : Std.HashMap String Stamp := Id.run do
  let mut latest : Std.HashMap String Stamp := {}
  for l in ls do
    let some (dir, d, i, c, f, k) := stampOf? l | continue
    if (latest[dir]?).all (·.f ≤ f) then latest := latest.insert dir {d, i, c, f, k}
  return latest

/-- The stamp lines of the lines of a `.dirs.jsonl` after its header: each directory's latest line (the largest `f`),
and each line by its directory and `f`. -/
public def readStamps (ls : Array String) :
    Std.HashMap String Stamp × Std.HashMap (String × Nat) Stamp := Id.run do
  let mut latest : Std.HashMap String Stamp := {}
  let mut byFlush : Std.HashMap (String × Nat) Stamp := {}
  for l in ls[1:] do
    let some (dir, d, i, c, f, k) := stampOf? l | continue
    let s : Stamp := {d, i, c, f, k}
    byFlush := byFlush.insert (dir, f) s
    if (latest[dir]?).all (·.f ≤ f) then latest := latest.insert dir s
  return (latest, byFlush)

/-- The largest flush number of the lines `ls`. -/
def maxFlush (ls : Array String) : Nat :=
  ls.foldl (fun (m : Nat) l => max m ((lineF? l).getD 0)) 0

/-- The carry's check: each directory of the tree's own `.dirs.jsonl` whose latest stamp line the check found as the
directory is (device, inode, status-change time), with that line's `f` and `k`, and the directories whose latest line
the check found changed. -/
public structure Carry where
  held : Std.HashMap String (Nat × Nat) := {}
  changed : Std.HashSet String := {}
  /-- The check's time, in nanoseconds. -/
  ns : Nat := 0
  deriving Inhabited

/-- What a build's flush did. -/
public structure Flush where
  /-- The check's time (the watch log's `carryNs`). -/
  carryNs : Nat := 0
  error? : Option String := none
  deriving Inhabited

/-- The carry of the build that runs: its tree (its Lake cache directory and root), which `beginLinkBuild` sets, the
check once it ran, and what the last flush did. -/
public structure CarryState where
  tree? : Option (FilePath × FilePath) := none
  carry? : Option Carry := none
  lastFlush : Flush := {}
  deriving Inhabited

end LinkRecord

open LinkRecord in
-- Whether this build's check of the link record ran: read before the lock of `linkCarryState`
builtin_initialize linkCarryDone : IO.Ref Bool ← IO.mkRef false

open LinkRecord in
-- The carry of the build that runs (`LinkRecord.CarryState`)
builtin_initialize linkCarryState : Std.Mutex CarryState ← Std.Mutex.new {}

namespace LinkRecord

/-- Sets the tree of the build that starts, whose check has not run. -/
public def beginLinkBuild (cacheDir root : FilePath) : BaseIO Unit := do
  linkCarryState.atomically (modify fun s => {s with tree? := some (cacheDir, root), carry? := none})
  linkCarryDone.set false

def carryCheck (cacheDir root : FilePath) : BaseIO Carry := do
  let t0 ← IO.monoNanosNow
  let done (c : Carry) : BaseIO Carry := do return {c with ns := (← IO.monoNanosNow) - t0}
  let .ok (key, _) ← (treeKey root).toBaseIO | done {}
  let .ok text ← (IO.FS.readFile (recordDir cacheDir / s!"{key}.dirs.jsonl")).toBaseIO | done {}
  let ls := textLines text
  if (headerOf ls).isNone then
    return (← done {})
  let mut held : Std.HashMap String (Nat × Nat) := {}
  let mut changed : Std.HashSet String := {}
  for (dir, s) in latestOf ls[1:] do
    match ← (FilePath.mk dir).symlinkMetadata.toBaseIO with
    | .ok md =>
      if md.device.toNat == s.d && md.inode.toNat == s.i && timeNs md.statusChanged == s.c then
        held := held.insert dir (s.f, s.k)
      else changed := changed.insert dir
    | .error _ => changed := changed.insert dir
  done {held, changed}

end LinkRecord

open LinkRecord in
/--
The link record's check before the first function that a build runs ("the carry"): reads the tree's own stamp lines
once and `lstat`s each stamped directory. Later calls in the same build return at once.
-/
public def linkCarryCheck : BaseIO Unit := do
  if ← linkCarryDone.get then return
  linkCarryState.atomically do
    let s ← get
    if s.carry?.isSome then return
    let mut c : Carry := {}
    if let some (cacheDir, root) := s.tree? then
      c ← carryCheck cacheDir root
    set {s with carry? := some c}
  linkCarryDone.set true

namespace LinkRecord

/-- The record's text of a file whose lines after its header are `body`. -/
def headed (root : FilePath) (body : String) : String :=
  withHeader root body.utf8ByteSize ++ "\n" ++ body

/-- Replaces `file` with the header and `body`, by a new file `tmp` renamed into place. -/
def replaceWith (root file tmp : FilePath) (body : String) : IO Unit := do
  IO.FS.writeFile tmp (headed root body)
  IO.FS.rename tmp file

/-- Writes `lines` to the file `file` of the tree at `root`, whose header is `header?` and which is `empty` or not:
appended where the file has the record's header, else in a new file with the header (`tmp` names the replacement of a
file that has another one). -/
def appendLines (root file tmp : FilePath) (header? : Option Json) (empty : Bool) (lines : Array String) :
    IO Unit := do
  if lines.isEmpty then return
  let body := joinLines lines
  if header?.isSome || empty then
    let h ← IO.FS.Handle.mk file .append
    h.putStr (if header?.isSome then body else headed root body)
    h.flush
  else
    -- A file that this Lake does not read (another `v`, or no header) is replaced
    replaceWith root file tmp body

/-- Whether a flush rewrites a file of `size` bytes whose header is `header?`: larger than twice its header's `size`,
and than 1 MiB. -/
def tooBig (size : Nat) (header? : Option Json) : Bool :=
  match header? with
  | some h => size > 2 * (natOf h "size").getD 0 && size > 1048576
  | none => false

def flushCore (cacheDir root : FilePath) (names : Array LinkName) (carry : Carry) : IO Unit := do
  let (key, real) ← treeKey root
  let dir := recordDir cacheDir
  IO.FS.createDirAll dir
  let lock ← IO.FS.Handle.mk (dir / s!"{key}.lock") .append
  lock.lock
  try
    let namesFile := dir / s!"{key}.jsonl"
    let dirsFile := dir / s!"{key}.dirs.jsonl"
    let namesText ← if ← namesFile.pathExists then IO.FS.readFile namesFile else pure ""
    let dirsText ← if ← dirsFile.pathExists then IO.FS.readFile dirsFile else pure ""
    let oldNames := textLines namesText
    let dirsLs := textLines dirsText
    let namesHeader? := headerOf oldNames
    let dirsHeader? := headerOf dirsLs
    let oldDirs := if dirsHeader?.isSome then dirsLs else #[]
    let latest := latestOf oldDirs[1:]
    let f := max (maxFlush oldNames) (maxFlush oldDirs) + 1
    let nameLines := names.map (nameLine · f)
    let mut seen : Std.HashSet FilePath := {}
    let mut stampLines : Array String := #[]
    for n in names do
      let nd := n.path.parent.getD "/"
      if seen.contains nd then continue
      seen := seen.insert nd
      let .ok d ← nd.symlinkMetadata.toBaseIO | continue
      let ds := nd.toString
      let mut k := f
      if let some l := latest[ds]? then
        if let some (cf, ck) := carry.held[ds]? then
          -- The check found this line, and under the lock it is still the directory's latest
          if l.f == cf then k := ck
      stampLines := stampLines.push (stampLine ds d.device.toNat d.inode.toNat (timeNs d.statusChanged) f k)
    let nonce ← IO.monoNanosNow
    if tooBig namesText.utf8ByteSize namesHeader? || tooBig dirsText.utf8ByteSize dirsHeader? then
      -- The rewrite: the latest stamp line of each directory and the stamp lines of the kept names' flushes; the last
      -- line of each path whose `f` is at least the `k` of its directory's latest stamp line
      let allDirs := (oldDirs.extract 1 oldDirs.size) ++ stampLines
      let latest' := latestOf allDirs.toSubarray
      let allNames := (if namesHeader?.isSome then oldNames.extract 1 oldNames.size else #[]) ++ nameLines
      let mut last : Std.HashMap String (Nat × Nat) := {}
      let mut idx := 0
      for l in allNames do
        if let some (p, lf) := namePF? l then last := last.insert p (idx, lf)
        idx := idx + 1
      let mut keep : Std.HashSet Nat := {}
      let mut named : Std.HashSet (String × Nat) := {}
      for (p, (i, lf)) in last do
        if (latest'[dirOf p]?).any (·.k ≤ lf) then
          keep := keep.insert i
          named := named.insert (dirOf p, lf)
      let mut keptNames : Array String := #[]
      idx := 0
      for l in allNames do
        if keep.contains idx then keptNames := keptNames.push l
        idx := idx + 1
      let mut keptDirs : Array String := #[]
      for l in allDirs do
        let some (ds, lf) := stampDirF? l | continue
        if (latest'[ds]?).any (·.f == lf) || named.contains (ds, lf) then keptDirs := keptDirs.push l
      for (file, ls) in [(dirsFile, keptDirs), (namesFile, keptNames)] do
        replaceWith real file (dir / s!"{file.fileName.getD key}.{nonce}.tmp") (joinLines ls)
    else
      appendLines real dirsFile (dir / s!"{key}.dirs.{nonce}.tmp") dirsHeader? dirsText.isEmpty stampLines
      appendLines real namesFile (dir / s!"{key}.names.{nonce}.tmp") namesHeader? namesText.isEmpty nameLines
  finally
    lock.unlock

end LinkRecord

open LinkRecord in
/--
Appends the names that this process's hard links made since the last flush to the record of the tree at `root` on the
Lake cache at `cacheDir`, with the stamp of each directory in which it made one, and ends this build's carry. An empty
list writes nothing. A flush that fails leaves the names out (its error is in the result): a link that no record names
only marks keys.
-/
public def flushLinkRecord (cacheDir root : FilePath) : BaseIO LinkRecord.Flush := do
  let names ← takeLinkNames
  let carry ← linkCarryState.atomically (modifyGet fun s => (s.carry?.getD {}, {s with carry? := none, tree? := none}))
  linkCarryDone.set false
  let mut out : Flush := {carryNs := carry.ns}
  unless names.isEmpty do
    if let .error e ← (flushCore cacheDir root names carry).toBaseIO then
      out := {out with error? := some s!"could not write the link record of {root} in {recordDir cacheDir}: {e}"}
  let flushed := out
  linkCarryState.atomically (modify fun s => {s with lastFlush := flushed})
  return out

/-- Flushes to the record of the tree that `LinkRecord.beginLinkBuild` set, where one is set (`flushLinkRecord`). -/
public def flushLinkTree : BaseIO (Option LinkRecord.Flush) := do
  let some (cacheDir, root) ← linkCarryState.atomically (return (← get).tree?) | return none
  return some (← flushLinkRecord cacheDir root)

/-- What the last flush of the link record in this process did, which it leaves empty. -/
public def takeLinkFlush : BaseIO LinkRecord.Flush :=
  linkCarryState.atomically (modifyGet fun s => (s.lastFlush, {s with lastFlush := {}}))

/-- Gives the link record's state the value of a new process: no name, no tree, no check and no flush. -/
public def resetLinkRecord : BaseIO Unit := do
  discard takeLinkNames
  linkCarryState.atomically (set ({} : LinkRecord.CarryState))
  linkCarryDone.set false

/--
Set by the resident process for its builds, unset outside it: `Workspace.startBuild` gives it each build's store and
context before the build's job starts, so that a build of the resident process starts from its kept store. Where it is
unset, the build starts from an empty store and the link record's check runs before the build's first function.
-/
public builtin_initialize buildStartHook : IO.Ref (Option (IO.Ref BuildStore → BuildContext → BaseIO Unit)) ←
  IO.mkRef none

/--
Set by the resident process for its builds, unset outside it: `Workspace.startBuild` gives it each build's workspace
before `openStamps` schedules the reads of its stamp files, so that the process observes each stamp file no later than
the build reads it.
-/
public builtin_initialize stampOpenHook : IO.Ref (Option (Workspace → BaseIO Unit)) ← IO.mkRef none

def Workspace.startBuild
  (bctx : BuildContext) (build : FetchM α) (caption := "job computation")
: BaseIO (Job α) := do
  -- Each caller ends the build with `writeStamps`
  startStampWrites
  if let some observe ← stampOpenHook.get then observe bctx.workspace
  let bctx := {bctx with stamps := ← openStamps (bctx.workspace.packages.map (·.buildDir))}
  let observer? ← buildStoreObserver.get
  LinkRecord.beginLinkBuild bctx.workspace.lakeCache.dir bctx.workspace.root.dir
  let start? ← buildStartHook.get
  -- The resident process runs the check at the first key that its store does not serve
  if start?.isNone then linkCarryCheck
  let compute : SpawnM (Job α) := do
    if let some observe := observer? then
      SpawnM.ofFn fun _ _ _ store _ _ => observe store
    if let some begin := start? then
      SpawnM.ofFn fun _ _ _ store ctx _ => begin store ctx
    Job.async build (caption := caption)
  compute.run.run'.run bctx |>.run nilTrace

/--
Atomically replace the status left by remote mapping reads in one build, with `stopped` if the
build ended with its reads of the remote cache stopped, and how many times it stopped, resumed and
probed them if it ever stopped (see `noteRemoteRead`).
-/
def writeRemoteReadStatus (cache : Cache) (status : RemoteReadStatus) : IO Unit := do
  let obj := JsonObject.empty
    |>.insert "at" (← wallClockSecs)
    |>.insert "failures" status.failures
    |>.insert "lastError" status.lastError
  let obj := status.stopped?.elim obj (obj.insert "stopped" ·)
  let obj := if status.stops == 0 then obj else
    let obj := obj.insert "stops" status.stops
    let obj := obj.insert "resumes" status.resumes
    obj.insert "probes" status.probes
  writeFileAtomic cache.readStatusFile (obj : Json).pretty

/--
At the end of a build that takes claims (see `Env.remoteCacheClaimService?`) on a machine without
the shell that a detached push needs (see `canDetachPush`), runs `lake cache push` in the
foreground if the queue holds lines, with a warning (see `runForegroundPush`). With that shell,
the build's one detached push follows the build and uploads its last outputs (see
`startBuildPush`), so nothing is left to do here.
-/
def runQueuedPush (ws : Workspace) (logger : MonadLog BaseIO) : BaseIO Unit := do
  unless ws.lakeEnv.remoteCacheClaimService?.isSome do
    return
  if ← canDetachPush ws.lakeEnv then
    return
  let cache := ws.lakeCache
  let .ok md ← cache.pushQueueFile.metadata.toBaseIO
    | return
  if md.byteSize == 0 then
    return
  logger.logEntry (.warning s!"`{ws.lakeEnv.pushShell}` is missing (see `LAKE_PUSH_SHELL`), so \
    `lake cache push` runs before the build ends; log: {cache.pushLogFile}")
  match (← (runForegroundPush ws.lakeEnv cache).toBaseIO) with
  | .ok 0 => pure ()
  | .ok rc => logger.logEntry (.warning s!"`lake cache push` exited with code {rc}")
  | .error e => logger.logEntry (.warning s!"could not run `lake cache push`: {e}")

def failedOnlyForService (bctx : BuildContext) (result : MonitorResult) : BaseIO Bool := do
  let some rcfg := bctx.workspace.lakeEnv.remoteExec?
    | return false
  if rcfg.fallback == .compileLocally then return false
  return result.failures.size > 0 && result.failures.size == (← bctx.remoteStats.get).unavailableFailures

def finalizeBuild
  (cfg : BuildConfig) (bctx : BuildContext) (mctx : MonitorContext) (result : BuildResult α)
: IO α := do
  reportResult cfg mctx.out result
  writeStamps
  if let some mt := bctx.moduleTimes? then
    -- The record only orders compiles, so failing to save it warns instead of failing the build.
    let saved ← (mt.save (logger := mctx.logger)
      fun name => (·.leanFile) <$> bctx.workspace.findTargetModule? name).toBaseIO
    match saved with
    | .ok n =>
      if n > 0 && cfg.verbosity matches .verbose then
        print! mctx.out s!"Recorded compile times of {n} modules in {mt.path}\n"
    | .error e =>
      mctx.logger.logEntry (.warning s!"{mt.path}: failed to save module compile times: {e}")
  if bctx.workspace.lakeEnv.remoteExec?.isSome && cfg.verbosity != .quiet then
    let stats ← bctx.remoteStats.get
    -- `ok`, `unreachable` or `off: <reason>` from this process's decision; `idle` when no `hello`.
    let state ← remoteDecisionState
    print! mctx.out s!"{({stats with state}).line}\n"
    let env := bctx.workspace.lakeEnv
    print! mctx.out s!"{stats.usageCutoffLine env.usageCutoff env.usageCutoffKeep}\n"
    flush mctx.out
  -- The build is done with the service; stop the re-probe timer and the bridge before Lake goes on
  -- (e.g. `lake exe` runs).
  shutdownRemote
  let remoteStatus ← bctx.remoteReadStatus.get
  -- What a probe did after the last read of the build, which no job logged
  for msg in remoteStatus.notices do
    mctx.logger.logEntry (.trace msg)
  if remoteStatus.failures > 0 then
    if let .error e ← (writeRemoteReadStatus bctx.workspace.lakeCache remoteStatus).toBaseIO then
      mctx.logger.logEntry (.trace s!"could not write remote cache read status: {e}")
  let facts ← bctx.usageFacts.atomically get
  if facts.taken + facts.read + facts.artsTaken + facts.artsRead > 0 then
    let imports := facts.imports.toArray.size
    let arts := facts.arts.toArray.size
    let cells := facts.cells.toArray.size
    let frozen := facts.frozen.toArray.size
    mctx.logger.logEntry (.trace s!"usage cutoff: closure records taken from earlier reads {facts.taken}, \
      read {facts.read}; module-system artifact hashes taken {facts.artsTaken}, read {facts.artsRead}; \
      retained imports {imports}, arts {arts}, cells {cells}, frozen {frozen}")
  -- The build's push (if it started one) ends with the build, not with this process
  endBuildPush
  runQueuedPush bctx.workspace mctx.logger
  if let some outputsFile := cfg.outputsFile? then
    bctx.saveOutputs (logger := mctx.logger) mctx.out outputsFile
  -- After the build's last write (the stamps, the module times, the `.hash` files), its links go into the record
  let flushed ← flushLinkRecord bctx.workspace.lakeCache.dir bctx.workspace.root.dir
  if let some e := flushed.error? then
    mctx.logger.logEntry (.trace e)
  match result.out with
  | .ok a =>
    return a
  | .error e =>
    if cfg.noBuild && result.wantsRebuild then
      exitProcess noBuildCode.toUInt8
    else if (← failedOnlyForService bctx result) then
      exitProcess remoteUnavailableCode.toUInt8
    else
      throw (IO.userError e)

/-- The workspace build lock of the workspace whose Lake directory is `lakeDir`. -/
public def buildLockFile (lakeDir : FilePath) : FilePath :=
  lakeDir / "build.lock"

/-- What Lake prints while it waits for the workspace build lock `lockFile`. -/
public def buildLockWaitMessage (lockFile : FilePath) : String :=
  s!"waiting for another Lake process building this workspace to finish (lock: {lockFile})"

/--
Runs `act` holding an exclusive `flock` on the workspace's `.lake/build.lock`, so that two Lake
processes never build the same workspace at once (they would delete, rewrite, and cache each
other's outputs mid-build). The lock is released when `act` finishes, or by the OS when the
process dies. On Unix-like systems, the processes spawned while it is held inherit it (`spawnProc`,
which registers it as `buildLockHandle`), so if Lake is killed, the lock is held until they exit
too: the compiler of a killed Lake cannot write into the workspace while another Lake builds it.
A process that runs in a session of its own (the kept-module checker, the detached `lake cache push`,
the cache token command) does not inherit it. (Windows releases the lock with the process.)
Setting `LAKE_NO_BUILD_LOCK=1` disables it and the input lock (`acquireInputLock?`) of each module build
and each promotion to the build service.
-/
public def Workspace.withBuildLock (ws : Workspace) (act : IO α) : IO α := do
  if (← isBuildLockDisabled) then
    return ← act
  let lockFile := buildLockFile ws.root.lakeDir
  let h? ← try
    IO.FS.createDirAll ws.root.lakeDir
    pure (some (← IO.FS.Handle.mk lockFile .append))
  catch e =>
    IO.eprintln s!"warning: could not open build lock '{lockFile}', building without it: {e}"
    pure none
  let some h := h? | act
  unless (← h.tryLock) do
    IO.eprintln (buildLockWaitMessage lockFile)
    h.lock
  h.setInheritable true
  buildLockHandle.set (some h)
  try act finally
    buildLockHandle.set none
    h.unlock

/-- The build's cancellation token: its caller's (`BuildConfig.cancelTk?`), else a new one for `--fail-fast`. -/
def BuildConfig.mkCancelTk? (cfg : BuildConfig) : BaseIO (Option IO.CancelToken) :=
  match cfg.cancelTk? with
  | some tk => return some tk
  | none => if cfg.failFast then some <$> IO.CancelToken.new else pure none

/--
Run a build function in the Workspace's context using the provided configuration.
Reports incremental build progress and build logs. In quiet mode, only reports
failing build jobs (e.g., when using `-q` or non-verbose `--no-build`).
-/
public def Workspace.runFetchM
  (ws : Workspace) (build : FetchM α) (cfg : BuildConfig := {}) (caption := "job computation")
: IO α := ws.withBuildLock do
  let jobs ← mkJobQueue
  let cancelTk? ← cfg.mkCancelTk?
  let mctx ← mkMonitorContext cfg jobs cancelTk?
  let moduleTimes ← ModuleTimes.load (logger := mctx.logger) (ws.lakeDir / moduleTimesFileName)
  let bctx ← mkBuildContext ws cfg jobs cancelTk? (moduleTimes? := some moduleTimes) (kept := ← mkKeptCheck ws)
  let job ← startBuild bctx build caption
  let result ← monitorJob mctx job
  if let some checker := bctx.keptChecker? then checker.close
  finalizeBuild cfg bctx mctx result

def monitorBuild (mctx : MonitorContext) (job : Job (Job α)) : BaseIO (BuildResult α) := do
  let result ← monitorJob mctx job
  match result.out with
  | .ok job =>
    if let some a ← job.wait? then
      return {result with out := .ok a}
    else
      -- Job failed but was unreported in the monitor. It was likely not properly registered.
      return {result with out := .error <|
        "uncaught top-level build failure (this is likely a bug in the build script)"}
  | .error e =>
    return {result with out := .error e}

/--
Returns whether a build is needed to validate `build`. Does not report on the attempted build.

This is equivalent to checking whether `lake build --no-build` exits with code 0: it reads the same
kept-module settings (`mkKeptCheck`), so a module `LAKE_KEPT_EXCLUDE` lists needs a build when its
outputs were kept. Invalid settings, which fail that build, throw their error.
-/
public def Workspace.checkNoBuild
  (ws : Workspace) (build : FetchM (Job α))
: IO Bool := do
  let kept ← mkKeptCheck ws
  let jobs ← mkJobQueue
  let cfg := {noBuild := true}
  let mctx ← mkMonitorContext cfg jobs
  let bctx ← mkBuildContext ws cfg jobs (kept := kept)
  let job ← startBuild bctx build
  let result ← monitorBuild mctx job
  if let some checker := bctx.keptChecker? then discard <| checker.close.toBaseIO
  -- Ends the stamp writes that `startBuild` started (a check sets no stamps)
  writeStamps
  return result.isOk -- `isOk` means no failures, and thus no `--no-build` failures

/-- Run a build function in the Workspace's context and await the result. -/
public def Workspace.runBuild
  (ws : Workspace) (build : FetchM (Job α)) (cfg : BuildConfig := {})
: IO α := ws.withBuildLock do
  let jobs ← mkJobQueue
  let cancelTk? ← cfg.mkCancelTk?
  let mctx ← mkMonitorContext cfg jobs cancelTk?
  let moduleTimes ← ModuleTimes.load (logger := mctx.logger) (ws.lakeDir / moduleTimesFileName)
  let bctx ← mkBuildContext ws cfg jobs cancelTk? (moduleTimes? := some moduleTimes) (kept := ← mkKeptCheck ws)
  let job ← startBuild bctx build
  let result ← monitorBuild mctx job
  if cfg.forgetContext then Runtime.forget bctx
  if let some checker := bctx.keptChecker? then checker.close
  finalizeBuild cfg bctx mctx result

/-- Produce a build job in the Lake monad's workspace and await the result. -/
@[inline] public def runBuild
  (build : FetchM (Job α)) (cfg : BuildConfig := {})
: LakeT IO α := do (← getWorkspace).runBuild build cfg
