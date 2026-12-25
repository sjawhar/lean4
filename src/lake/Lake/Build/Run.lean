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
import Lake.Build.Common
import Lake.Build.ToolchainTrace
import Lean.Util.ToolchainDigest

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

/-- The sink of the decision records (`BuildContext.decisionSink?`), opened for append at the file that
`LAKE_USAGE_DECISIONS` names, if it names one; a file it cannot open is reported on standard error, and the build then
writes no records. -/
def mkDecisionSink? : BaseIO (Option DecisionSink) := do
  let some path ← IO.getEnv "LAKE_USAGE_DECISIONS" | return none
  if path.isEmpty then return none
  match ← (IO.FS.Handle.mk path .append).toBaseIO with
  | .ok h => return some { handle := ← Std.Mutex.new h }
  | .error e =>
    discard <| (IO.eprintln s!"LAKE_USAGE_DECISIONS: cannot open {path}: {e}").toBaseIO
    return none

/-- The decision's per-build state (`BuildContext.usage`): the local store in the workspace's Lake cache, whose memo the
store's toolchain index seeds when the first decision or self-check needs it (`ensureToolchainIndex`), the control it
holds now, the directory beside the store where the toolchain's verification goes when the toolchain's own directory is
not writable, the toolchain's admission now, with its pin (`Lean.Toolchain.admitPinned`; none for a toolchain without
`compilerDigest`), which every reuse route asks before it reuses anything, trace-current replays included, the manifest
that admission read (`.error` without one), the build's one read of it, and `lean --runtime-digest` in the environment
a compile gets, started first in a task of its own, which the build's runtime pin takes (`Lake.localRuntimeDigest`). -/
def mkUsageContext (ws : Workspace) : BaseIO UsageContext := do
  let runtimeEnv := (← compileEnvOf ws.lakeEnv.leanEnv ws.lakeEnv.lean.sysroot).push
    ("PATH", leanCompilePath ws.lakeEnv.lean.lean)
  let runtimeDigestKey := s!"{ws.lakeEnv.lean.lean}\n{runtimeEnv}"
  let runtimeDigest ← BaseIO.asTask (prio := .dedicated) (measureRuntime ws.lakeEnv.lean.lean runtimeEnv)
  let store ← Lake.Usage.Store.local (usageStoreCache ws.lakeEnv ws.lakeCache) ws.root.dir
  let control ← match ← store.control.toBaseIO with
    | .ok c => pure c
    | .error e => pure (.error (toString e))
  let verifiedFallback := ws.lakeCache.dir / "usage" / "toolchain-verified"
  let lean := ws.lakeEnv.lean
  -- The manifest's stamp across the admission's read of it, which the read checks' cache of its files takes
  let manifestFile := lean.sysroot / Lean.Toolchain.manifestFile
  let before ← Lean.Toolchain.stampOf manifestFile
  let start ← if lean.compilerDigest.isEmpty then pure none else
    match ← (Lean.Toolchain.admitPinned lean.sysroot verifiedFallback outputProc).toBaseIO with
    | .ok r => pure (some r)
    | .error e => pure (some (.error (lean.sysroot, toString e)))
  -- The build's one read of the manifest is its admission's: the toolchain traces, the stored index's key, the
  -- toolchain facts (`usageToolchain`) and the read checks' listed files take it; a failed admission, or none, gives
  -- `.error`, and each of them its fallback
  let manifest : Except String Lean.Toolchain.Manifest := match start with
    | some (.ok pin) => .ok pin.manifest
    | some (.error (_, e)) => .error e
    | none => .error "the toolchain has no compiler digest, so no admission read its manifest"
  if let (.ok m, some stamp) := (manifest, before) then
    if (← Lean.Toolchain.stampOf manifestFile) == some stamp then
      discard <| (primeListedFiles lean.sysroot stamp m).toBaseIO
  -- The memo takes the admitted manifest's projection now (cheap: no file is read), which every setup's walk of the
  -- toolchain's modules reads (`toolchainImportArts`); the stored index seeds the rest of the memo when the build first
  -- needs it (`ensureToolchainIndex`): a build whose every module is trace-current decides nothing and loads none
  if let .ok m := manifest then store.memo.toolchain.set (some (lean.sysroot.toString, m.exact?))
  return {
    store, control, start, toolchain := ← Std.Mutex.new none, verifiedFallback
    contribs := ← Std.Mutex.new {}, entries := ← Std.Mutex.new #[], pending := ← Std.Mutex.new #[]
    storeUnwritable := ← Std.Mutex.new none, checkFailed := ← Std.Mutex.new none
    stopCheckpoints := ← IO.mkRef false, checkpointWarnings := ← Std.Mutex.new #[], runtimes := ← Std.Mutex.new {}
    checkpointNow := ← IO.mkRef (pure ()), toolchainIndex := ← Std.Mutex.new none, manifest, runtimeDigest
    runtimeDigestKey
  }

def mkBuildContext
  (ws : Workspace) (cfg : BuildConfig) (jobs : JobQueue)
  (cancelTk? : Option IO.CancelToken := none) (moduleTimes? : Option ModuleTimes := none)
: BaseIO BuildContext := do
  -- The build's one admission (`UsageContext.start`): its manifest is the one the toolchain traces read
  let usage ← mkUsageContext ws
  return {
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
      }
    outputsRef? := ← id do
      if cfg.outputsFile?.isSome && cfg.outputsIdx < ws.packages.size then
        some <$> CacheRef.mk
      else
        return none
    registeredJobs := jobs
    moduleTimes?
    moduleCells := ← Std.Mutex.new {}
    remoteReadStatus := ← IO.mkRef {}
    decisionSink? := ← mkDecisionSink?
    usage
    importIds := ← Std.Mutex.new {}
    remoteStats := ← IO.mkRef {}
    leanTrace := .ofHash (pureHash ws.lakeEnv.toolchainStamp)
      s!"Lean {Lean.versionStringCore}, compiler {ws.lakeEnv.toolchainStamp}"
    toolchainTraces := ← toolchainTraces ws.lakeEnv.lean usage.manifest
    cancelTk?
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

/--
Writes `entries`, those of the build's compiles, to the store (`Lake.Usage.Store.write`: each after its blobs, which the
compile put there), once a checkpoint's check passed (`commitCheckpoint`). A store that cannot be written fails no
build: its first failure is kept (`UsageContext.storeUnwritable`), the build writes no further entry, and one warning at
its end names its path and why (`settleBuild`).
-/
def writeUsageEntries (bctx : BuildContext) (entries : Array Lake.Usage.Entry) : BaseIO Unit := do
  if entries.isEmpty || (← bctx.usage.storeUnwritable.atomically get).isSome then
    return
  for e in entries do
    if let .error err ← (bctx.usage.store.write e).toBaseIO then
      bctx.usage.storeUnwritable.atomically (modify (·.orElse fun _ => some s!"{bctx.usage.store.root}: {err}"))
      return

/--
The check of the toolchain against the build's start pin (`UsageContext.start`, `Lean.Toolchain.admitAgainst`), and of
each Lean runtime the build's keys bind (`UsageContext.runtimes`) against a fresh measurement (`measureRuntime`): `none`
when both pass, else why. A toolchain without `compilerDigest` (bound by its githash) has no admission; its runtimes are
still checked.
-/
def checkToolchain (bctx : BuildContext) : BaseIO (Option String) := do
  if let some (.ok pin) := bctx.usage.start then
    match ← (Lean.Toolchain.admitAgainst pin).toBaseIO with
    | .ok (.ok ()) => pure ()
    | .ok (.error (file, why)) => return some s!"{file}: {why}"
    | .error err => return some s!"could not check the toolchain at {pin.root}: {err}"
  for (_, p) in (← bctx.usage.runtimes.atomically get).toList do
    let now ← measureRuntime p.lean p.env
    unless now == p.digest? do
      return some s!"{p.lean} --runtime-digest: the Lean runtime changed during the build \
        ({p.digest?.getD "unmeasured"} when the build's keys took it, {now.getD "unmeasured"} now)"
  return none

/--
A checkpoint of the build's commit (PC14 r9, r10; `Lake.traceCommitted`). It takes the publications queued so far
(`UsageContext.pending`, `UsageContext.entries`), then freezes the open segment (`Internal.closeSegment`: a job still
running tags its result with the next), then checks the toolchain against the build's start pin (`checkToolchain`).
When the check passes, it writes the build's commit record for the frozen segment (`Internal.writeCommitRecord`), then
the publications it took, in the order the build queued them. When it fails, it keeps why (`UsageContext.checkFailed`)
and puts the publications back for the build's end (`settleBuild`), which aborts them; no later checkpoint commits. A
toolchain not admitted at the start has no pin: its checkpoints commit and publish nothing, and its publications wait
for the end too. Checkpoints run one at a time (they hold `checkFailed`). `warn` gets each warning.
-/
def commitCheckpoint (bctx : BuildContext) (warn : String → BaseIO Unit) : BaseIO Unit :=
  bctx.usage.checkFailed.atomically do
    if (← get).isSome then return
    let pending ← bctx.usage.pending.atomically (modifyGet fun ps => (ps, #[]))
    let entries ← bctx.usage.entries.atomically (modifyGet fun es => (es, #[]))
    let some (_, seg) ← Internal.closeSegment | return
    let putBack : BaseIO Unit := do
      bctx.usage.pending.atomically (modify (pending ++ ·))
      bctx.usage.entries.atomically (modify (entries ++ ·))
    if let some (.error _) := bctx.usage.start then
      putBack
      return
    if let some why ← checkToolchain bctx then
      set (some why)
      putBack
      return
    if let .error e ← (Internal.writeCommitRecord seg).toBaseIO then
      warn s!"could not write the build's commit record: {e}; no later build reuses this build's local results"
    for p in pending do
      if let .error e ← p.publish.toBaseIO then
        warn s!"could not write {p.what}: {e}"
    writeUsageEntries bctx entries

/-- The interval between two checkpoints of a build (`startCheckpoints`), in milliseconds. -/
def checkpointIntervalMs : Nat := 60000

/--
Starts the build's checkpoint timer: a dedicated thread that runs `commitCheckpoint` every `checkpointIntervalMs` until
the build's jobs have ended (`UsageContext.stopCheckpoints`), or the build's commit has ended, which it looks at every
200 ms, so that it ends soon after the build. Its warnings wait for the build's end (`UsageContext.checkpointWarnings`).
-/
def startCheckpoints (bctx : BuildContext) : BaseIO Unit := do
  bctx.usage.stopCheckpoints.set false
  let id? ← Internal.runningBuildId
  let warn (w : String) : BaseIO Unit := bctx.usage.checkpointWarnings.atomically (modify (·.push w))
  -- A lock's release runs a checkpoint first when another process waits on it (`InputLock.releasePublishing`)
  bctx.usage.checkpointNow.set (commitCheckpoint bctx warn)
  let running : BaseIO Bool := do
    return !(← bctx.usage.stopCheckpoints.get) && (← Internal.runningBuildId) == id?
  let loop : IO Unit := do
    let mut waited := 0
    while ← running do
      IO.sleep 200
      waited := waited + 200
      if waited ≥ checkpointIntervalMs then
        waited := 0
        if ← running then
          commitCheckpoint bctx warn
  discard <| IO.asTask loop (prio := .dedicated)

/--
Settles every result of the build once its jobs have ended (PC14 r9, r10): it stops the checkpoint timer and runs the
last checkpoint (`commitCheckpoint`), which commits what the build made since the one before. When a check of the
build failed, Lake deletes every trace file the build wrote in a segment that its record does not cover
(`BuildCommit.uncommitted`), so that no later build reuses those results, runs each pending publication's `abort`
instead (a held remote cache claim is marked `failed`), writes nothing more outside the workspace, and returns why: the
build fails. With a toolchain not admitted at the start, the build's publications are aborted and its store entries
dropped, and the build does not fail for it.
-/
def settleBuild (bctx : BuildContext) (logger : MonadLog BaseIO) : BaseIO (Option String) := do
  bctx.usage.stopCheckpoints.set true
  let warn (w : String) : BaseIO Unit := logger.logEntry (.warning w)
  commitCheckpoint bctx warn
  for w in ← bctx.usage.checkpointWarnings.atomically (modifyGet fun ws => (ws, #[])) do
    warn w
  if let some why ← bctx.usage.storeUnwritable.atomically get then
    warn s!"the usage store cannot be written ({why}), so this build wrote no store entry from then on: no later \
      build keeps a module from those compiles"
  let commit? ← Internal.endBuildCommit
  let pending ← bctx.usage.pending.atomically (modifyGet fun ps => (ps, #[]))
  let entries ← bctx.usage.entries.atomically (modifyGet fun es => (es, #[]))
  for p in pending do
    discard <| p.abort.toBaseIO
  let some why ← bctx.usage.checkFailed.atomically get | return none
  let traces := commit?.map (·.uncommitted) |>.getD #[]
  for t in traces do
    discard <| (removeFileIfExists t).toBaseIO
  return some s!"{why}: the toolchain changed during the build, so Lake retracted every result of this build after its \
    last passing check ({traces.size} traces deleted; {pending.size} publications and {entries.size} store entries not \
    written)"

def Workspace.startBuild
  (bctx : BuildContext) (build : FetchM α) (caption := "job computation")
: BaseIO (Job α) := do
  -- Each caller ends the build with `writeStamps` and `settleBuild`
  startStampWrites
  Internal.beginBuildCommit (commitRecordsDir bctx.workspace.lakeCache.dir)
  startCheckpoints bctx
  let bctx := {bctx with stamps := ← openStamps (bctx.workspace.packages.map (·.buildDir))}
  let compute := Job.async build (caption := caption)
  compute.run.run'.run bctx |>.run nilTrace

/--
Reports how the build found the store's toolchain index (`Lake.Usage.ToolchainIndex.load`), and saves a new one when the
build's memo indexed more of the toolchain than it was seeded with (`Lake.Usage.ToolchainIndex.save`). A build that
never needed the memo (`ensureToolchainIndex`: every module trace-current) loaded none and saves none. A store that
cannot be written saves none; a failed save fails no build, and is reported.
-/
def writeToolchainIndex (bctx : BuildContext) (logger : MonadLog BaseIO) : BaseIO Unit := do
  let some state ← bctx.usage.toolchainIndex.atomically get | return
  unless state.note.isEmpty do logger.logEntry (.trace state.note)
  if (← bctx.usage.storeUnwritable.atomically get).isSome then return
  match ← (Lake.Usage.ToolchainIndex.save bctx.usage.store.root state bctx.usage.store.memo).toBaseIO with
  | .ok (some note) => logger.logEntry (.trace note)
  | .ok none => pure ()
  | .error e => logger.logEntry (.warning s!"toolchain index: could not save it ({e}), so the next build indexes the \
      toolchain's records again")

/--
Trims the build's local usage store (`Lake.Usage.Store.trim`) at the build's end, at most once per
`LAKE_USAGE_TRIM_INTERVAL` seconds (an hour, from the time `trim.last` was written), under a lock that no build waits
for (`trim.lock`, taken with `tryLock`): a build that finds it held, or a trim done less than that ago, skips. The
policy is `LAKE_USAGE_TRIM_AGE` and `LAKE_USAGE_TRIM_HELD_AGE` (seconds; `Lake.Usage.TrimPolicy`). A failure fails no
build: it is logged at the verbose level, as what the trim removed is.
-/
def trimUsageStore (bctx : BuildContext) (logger : MonadLog BaseIO) : BaseIO Unit := do
  let store := bctx.usage.store
  let envNat (name : String) (dflt : Nat) : BaseIO Nat := return ((← IO.getEnv name).bind String.toNat?).getD dflt
  let interval ← envNat "LAKE_USAGE_TRIM_INTERVAL" 3600
  let policy : Lake.Usage.TrimPolicy :=
    {age := ← envNat "LAKE_USAGE_TRIM_AGE" 86400, heldAge := ← envNat "LAKE_USAGE_TRIM_HELD_AGE" 604800}
  let run : IO Unit := do
    unless ← (store.root / "idx").isDir do return
    let lock ← IO.FS.Handle.mk (store.root / "trim.lock") .append
    unless ← lock.tryLock do return
    try
      -- The clock is the file system's: the modification time of a file written now
      let probe := store.root / s!"trim.now.tmp.{← IO.Process.getPID}"
      IO.FS.writeFile probe ""
      let now := (← probe.metadata).modified
      IO.FS.removeFile probe
      let last := store.root / "trim.last"
      if let .ok m ← last.metadata.toBaseIO then
        if (now.sec - m.modified.sec).toNat < interval then return
      IO.FS.writeFile last ""
      let r ← store.trim now policy
      logger.logEntry (.trace s!"usage store {store.root}: trimmed {r.entries} superseded entries and {r.blobs} blobs \
        ({r.bytes} bytes)")
    finally
      lock.unlock
  if let .error e ← run.toBaseIO then
    logger.logEntry (.trace s!"usage store {store.root}: the trim failed: {e}")

def finalizeBuild
  (cfg : BuildConfig) (bctx : BuildContext) (mctx : MonitorContext) (result : BuildResult α)
: IO α := do
  let showRemote := bctx.workspace.lakeEnv.remoteExec?.isSome && cfg.verbosity != .quiet
  let stats ← if showRemote then bctx.remoteStats.get else pure default
  -- The build's last checkpoint commits or retracts every result of the build before it is reported (`settleBuild`)
  let retracted? ← settleBuild bctx mctx.logger
  if let some why := retracted? then
    mctx.logger.logEntry (.error why)
  let result := if retracted?.isSome then {result with out := .error "build failed"} else result
  -- The retry line precedes the completion or failure report, so it adds no line between that report and the
  -- remote summary.
  if showRemote then
    print! mctx.out s!"lake: retries: {stats.retried}\n"
  reportResult cfg mctx.out result
  writeStamps
  -- One save per build, after its last checkpoint: none for a build whose toolchain changed during it (`settleBuild`
  -- retracted its results), nor for one whose toolchain was not admitted at its start, whose memo served no reuse
  if bctx.usage.start matches some (.ok _) && retracted?.isNone then
    writeToolchainIndex bctx mctx.logger
  -- The stats of the cache entries the build saved, read at rest now that their tick has passed
  storePendingEntryStats
  -- What no build directory holds any more leaves the usage store, at most hourly (`trimUsageStore`)
  trimUsageStore bctx mctx.logger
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
  if showRemote then
    -- `ok`, `unreachable` or `off: <reason>` from this process's decision; `idle` when no `hello`.
    let state ← remoteDecisionState
    print! mctx.out s!"{({stats with state}).line}\n"
    print! mctx.out s!"{stats.usageLine}\n"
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
  -- The build's push (if it started one) ends with the build, not with this process
  endBuildPush
  runQueuedPush bctx.workspace mctx.logger
  -- The `-o` file names the build's results outside the workspace: none after a retraction, and none from a toolchain
  -- not admitted at the start, whose results are this build's only
  if let some outputsFile := cfg.outputsFile? then
    if retracted?.isNone && !(bctx.usage.start matches some (.error _)) then
      bctx.saveOutputs (logger := mctx.logger) mctx.out outputsFile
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

/--
Runs `act` holding an exclusive `flock` on the workspace's `.lake/build.lock`, so that two Lake
processes never build the same workspace at once (they would delete, rewrite, and cache each
other's outputs mid-build). The lock is released when `act` finishes, or by the OS when the
process dies. On Unix-like systems, the processes spawned while it is held inherit it (`spawnProc`,
which registers it as `buildLockHandle`), so if Lake is killed, the lock is held until they exit
too: the compiler of a killed Lake cannot write into the workspace while another Lake builds it.
A process that runs in a session of its own (the detached `lake cache push`, the cache token command) does not inherit it. (Windows releases the lock with the process.)
Setting `LAKE_NO_BUILD_LOCK=1` disables it and the input lock (`acquireInputLock?`) of each module build
and each promotion to the build service.
-/
public def Workspace.withBuildLock (ws : Workspace) (act : IO α) : IO α := do
  if (← isBuildLockDisabled) then
    return ← act
  let lockFile := ws.root.lakeDir / "build.lock"
  let h? ← try
    IO.FS.createDirAll ws.root.lakeDir
    pure (some (← IO.FS.Handle.mk lockFile .append))
  catch e =>
    IO.eprintln s!"warning: could not open build lock '{lockFile}', building without it: {e}"
    pure none
  let some h := h? | act
  unless (← h.tryLock) do
    IO.eprintln s!"waiting for another Lake process building this workspace to finish \
      (lock: {lockFile})"
    h.lock
  h.setInheritable true
  buildLockHandle.set (some h)
  try act finally
    buildLockHandle.set none
    h.unlock

/--
Run a build function in the Workspace's context using the provided configuration.
Reports incremental build progress and build logs. In quiet mode, only reports
failing build jobs (e.g., when using `-q` or non-verbose `--no-build`).
-/
public def Workspace.runFetchM
  (ws : Workspace) (build : FetchM α) (cfg : BuildConfig := {}) (caption := "job computation")
: IO α := ws.withBuildLock do
  let jobs ← mkJobQueue
  let cancelTk? ← if cfg.failFast then some <$> IO.CancelToken.new else pure none
  let mctx ← mkMonitorContext cfg jobs cancelTk?
  let moduleTimes ← ModuleTimes.load (logger := mctx.logger) (ws.lakeDir / moduleTimesFileName)
  let bctx ← mkBuildContext ws cfg jobs cancelTk? (moduleTimes? := some moduleTimes)
  let job ← startBuild bctx build caption
  let result ← monitorJob mctx job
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

This is equivalent to checking whether `lake build --no-build` exits with code 0.
-/
public def Workspace.checkNoBuild
  (ws : Workspace) (build : FetchM (Job α))
: IO Bool := do
  let jobs ← mkJobQueue
  let cfg := {noBuild := true}
  let mctx ← mkMonitorContext cfg jobs
  let bctx ← mkBuildContext ws cfg jobs
  let job ← startBuild bctx build
  let result ← monitorBuild mctx job
  -- Ends the stamp writes and the commit that `startBuild` started (a check sets no stamps); a check whose results the
  -- last checkpoint retracted is not up to date
  writeStamps
  let retracted? ← settleBuild bctx mctx.logger
  return result.isOk && retracted?.isNone -- `isOk` means no failures, and thus no `--no-build` failures

/--
Runs `build` under `--no-build` (`BuildConfig.noBuild`) and gives its result, or `none` when a job failed, as when a
module of it is not up to date, or when the build's last checkpoint retracted it: the build compiles nothing, restores
nothing from Lake's artifact cache (`BuildConfig.noRestore`), sets no stamp, and removes no output that its check at
rest finds changed
(`Module.outputsAtRest`). Takes no build lock (the caller holds it, `Workspace.withBuildLock`) and ends its build as
every build ends (`writeStamps`, `settleBuild`), so that the next one can begin, but finishes none (no push, no outputs
file): `lake usage audit sample` runs one per sampled module.
-/
public def Workspace.tryNoBuild
  (ws : Workspace) (build : FetchM (Job α)) (cfg : BuildConfig := {})
: IO (Option α) := do
  let jobs ← mkJobQueue
  let cfg := {cfg with noBuild := true, noRestore := true}
  let mctx ← mkMonitorContext cfg jobs
  let bctx ← mkBuildContext ws cfg jobs
  let job ← startBuild bctx build
  let result ← monitorBuild mctx job
  writeStamps
  let retracted? ← settleBuild bctx mctx.logger
  return if retracted?.isSome then none else result.out.toOption

/-- Run a build function in the Workspace's context and await the result. -/
public def Workspace.runBuild
  (ws : Workspace) (build : FetchM (Job α)) (cfg : BuildConfig := {})
: IO α := ws.withBuildLock do
  let jobs ← mkJobQueue
  let cancelTk? ← if cfg.failFast then some <$> IO.CancelToken.new else pure none
  let mctx ← mkMonitorContext cfg jobs cancelTk?
  let moduleTimes ← ModuleTimes.load (logger := mctx.logger) (ws.lakeDir / moduleTimesFileName)
  let bctx ← mkBuildContext ws cfg jobs cancelTk? (moduleTimes? := some moduleTimes)
  let job ← startBuild bctx build
  let result ← monitorBuild mctx job
  if cfg.forgetContext then Runtime.forget bctx
  finalizeBuild cfg bctx mctx result

/-- Produce a build job in the Lake monad's workspace and await the result. -/
@[inline] public def runBuild
  (build : FetchM (Job α)) (cfg : BuildConfig := {})
: LakeT IO α := do (← getWorkspace).runBuild build cfg
