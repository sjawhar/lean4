/-
Copyright (c) 2021 Mac Malone. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Authors: Mac Malone
-/
module

prelude
public import Lake.Config.Cache
public import Lake.Config.Context
public import Lake.Build.Job.Basic
public import Lake.Build.ModuleTimes
public import Std.Sync.Mutex
public import Lean.Data.PersistentHashMap
public import Lake.Build.RemoteStats
public import Lake.Build.StampStore
public import Lake.Build.Usage.Store
public import Lean.Util.ToolchainDigest
import Lake.Util.Proc

open System
namespace Lake

/-- Configuration options for a Lake build. -/
public structure BuildConfig extends LogConfig where
  /-- Whether to use modification times for trace checking. -/
  oldMode : Bool := false
  /-- Whether to trust `.hash` files. -/
  trustHash : Bool := true
  /-- Early exit if a target has to be rebuilt. -/
  noBuild : Bool := false
  /--
  Restore nothing from Lake's artifact cache: a module whose outputs are not the ones its trace records needs a build
  (with `noBuild`, the build fails). `lake usage audit sample` sets it, so that the outputs it compares stay as found.
  -/
  noRestore : Bool := false
  /-- Stop scheduling new build jobs after the first required target failure. -/
  failFast : Bool := false
  /-- Verbosity level (`-q`, `-v`, or neither). -/
  verbosity : Verbosity := .normal
  /-- Whether to print a message when the build finishes successfully (if not quiet). -/
  showSuccess : Bool := false
  /-- File to save tracked input-to-output mappings from the build of a package. -/
  outputsFile? : Option FilePath := none
  /-- When tracking input-to-output mappings, the workspace index of the tracked package. -/
  outputsIdx : Nat := 0
  /--
  Per-package Lean option overrides, applied to every module whose owning
  package's `baseName` appears as a key. When `recFetchSetup` builds module
  `M`, the `LeanOptions` associated with `M.pkg.baseName` (if any) are appended
  to `M.leanOptions`, overriding clashing entries.

  Used by `lake lint` to inject `linter.extra`/`linter.all` into every module
  of a target package (so transitively-imported first-party modules capture
  linter-tagged warnings), without touching dependencies.
  -/
  leanOptOverrides : Lean.NameMap Lean.LeanOptions := {}
  /--
  The miniumum OS version to target on MacOS.

  If a minimum is not set, linkers default the minimum to the host major version and
  will emit warnings if any lineed libraries (including system libraries) exceed the minium.
  Thus, the linker will complain when building on a system with an unset minimum and system
  libraries which require a higher minor version.

  ```
  ld64.lld: warning: /usr/lib/system/libsystem_kernel.dylib has version 13.5.0, which is newer than target minimum of 13.0.0
  ```

  To silence such warnings, Lake sets this far into the future by default (e.g., `99.0`).
  However, that itself can be wrong if a consumer of Lean library uses the minimum OS version
  to determine compatibility (e.g., Python does this). The far-flung version would then
  imply zero compatibility.

  In such cases, the desired deployment target can be manually specified . Depending on
  the desired scope, it can be set per-target, for all targets within a buld (with this),
  or across all builds with the environment variable `MACOSX_DEPLOYMENT_TARGET`.
  -/
  macosxDeploymentTarget? : Option String := none
  /--
  Whether to leave the build context (`BuildContext`) allocated after the build (`Runtime.forget`) instead of freeing
  it. Freeing the caches of a large workspace takes seconds on one thread, so a command that exits right after its
  build sets this (`lake build`). A process that runs more builds must not.
  -/
  forgetContext : Bool := false
  /--
  Whether this build is the fetch of a reader: a command that reads outputs the build service holds (README, "Outputs
  the service holds") and starts no build, `lake env`, `lake serve`, `lake pack`, `lake upload` or `lake shake`. Such a
  run starts no build action and runs no producer of a lost held output (`getNoBuild`). `BuildConfig.asReader` sets it.
  -/
  heldReader : Bool := false
  /-- Whether the build reads the usage store's local backend only (`--offline`; `Lake.Usage.sharedStore?`). -/
  offline : Bool := false

/--
Whether the build should show progress information.

`Verbosity.quiet` hides progress and, for a `noBuild`,
`Verbosity.verbose` shows progress.
-/
public def BuildConfig.showProgress (cfg : BuildConfig) : Bool :=
  (cfg.noBuild ∧ cfg.verbosity == .verbose) ∨ cfg.verbosity != .quiet

/--
`cfg` for the fetch of a reader (`BuildConfig.heldReader`). Under the user's `--no-build`, the run stays a plain
`--no-build` run, which refuses the same actions and differs only in its messages and its exit code 3.
-/
public def BuildConfig.asReader (cfg : BuildConfig) : BuildConfig :=
  {cfg with heldReader := !cfg.noBuild}

/--
Mutable reference of registered build jobs, the most recently registered first.

Registering a job prepends it, which takes constant time. The build's tasks reach the reference,
so Lean marks it, and every value stored in it, as shared between threads, and never updates such
a value in place: pushing onto an array here would copy every job queued since the build monitor
last took them.
-/
@[expose] -- for codegen
public def JobQueue := IO.Ref (List OpaqueJob)

/-- Returns a new empty job queue. -/
@[inline] public def mkJobQueue : BaseIO JobQueue :=
  IO.mkRef []

/--
A value split into `n` shards, each behind its own mutex, so that threads that use different shards do not wait for
each other. The data of a key with hash `h` is in shard `Shards.index n h`.
-/
public structure Shards (n : Nat) (α : Type) where
  shards : Vector (Std.Mutex α) n

/-- `n` shards, each holding `a`. -/
public def Shards.new (n : Nat) (a : α) : BaseIO (Shards n α) :=
  return ⟨← (Vector.replicate n ()).mapM fun _ => Std.Mutex.new a⟩

/-- The shard of hash `h` among `n`, from its high bits: a `Lean.PersistentHashMap` in a shard branches on the low
bits. -/
@[inline] public def Shards.index (n : Nat) [NeZero n] (h : UInt64) : Fin n :=
  ⟨(h >>> 32).toNat % n, Nat.mod_lt _ (Nat.pos_of_ne_zero (NeZero.ne n))⟩

/-- The shard of a key with hash `h`. -/
@[inline] public def Shards.get [NeZero n] (s : Shards n α) (h : UInt64) : Std.Mutex α :=
  s.shards[Shards.index n h]

/-- Non-404 failures observed while reading input-hash mappings in one Lake build. -/
public structure RemoteReadStatus where
  failures : Nat := 0
  lastError : String := ""
  /--
  How many reads of the shared remote cache in a row failed without an answer: their transfers
  waited for a remote that did not answer, or could not reach it (see `noteRemoteRead`).
  -/
  unansweredInRow : Nat := 0
  /-- When that row started (`IO.monoMsNow`, see `noteRemoteRead`). -/
  unansweredSince : Nat := 0
  /--
  Why this build stopped reading the shared remote cache, while it has (see `noteRemoteRead`). A
  probe read that gets an answer (see `probeRemoteRead`) resumes the reads.
  -/
  stopped? : Option String := none
  /--
  When (`IO.monoMsNow`) the build last stopped or resumed its reads of the remote cache: a read
  sent before then counts for nothing (see `noteRemoteRead`).
  -/
  changedAt : Nat := 0
  /-- How many times the build stopped reading the remote cache. -/
  stops : Nat := 0
  /-- How many times a probe read that got an answer resumed the reads. -/
  resumes : Nat := 0
  /-- How many probe reads the build sent (see `probeRemoteRead`). -/
  probes : Nat := 0
  /-- Whether a probe read is in flight. -/
  probing : Bool := false
  /-- From when (`IO.monoMsNow`) the next probe read may go, while the reads are stopped. -/
  probeAt : Nat := 0
  /--
  The resumptions of the reads that no job has logged yet: a probe ends in no job, so the next read
  of the build, or the end of the build, logs what it did (see `remoteReadsStopped`).
  -/
  notices : Array String := #[]
  deriving Inhabited

/-- Add one read-through failure to a build's remote status. -/
public def RemoteReadStatus.add (message : String) (status : RemoteReadStatus) : RemoteReadStatus :=
  {status with failures := status.failures + 1, lastError := message}

/-- Where a build appends its decision records (`LAKE_USAGE_DECISIONS`), one DECISION.json object per line. -/
public structure DecisionSink where
  handle : Std.Mutex IO.FS.Handle

/-- The toolchain as every COMPILE.json of the build holds it (`Lake.Usage.CompileSpec`). -/
public structure UsageToolchain where
  /-- The toolchain directory (the sysroot of the `lean` that compiles). -/
  root : FilePath
  compilerDigest : Sha256
  /-- The core modules' contribution records as the toolchain's manifest lists them (`Lake.Usage.coreContribDigest`). -/
  coreContribDigest : Sha256
  githash : String
  /-- `lean --runtime-digest` in this machine's runtime; `none` if it could not match a mapping. -/
  runtimeDigest : Option Sha256

/--
A write that leaves the workspace, which the build makes only after a check of the toolchain against its build-start
pin passes and its commit record covers the result (`Lake.publishAfterAdmission`, `Lake.commitCheckpoint`): `publish`
writes it, and `abort` undoes what the build did toward it (e.g., marks a remote cache claim `failed`) when a check
fails and `publish` never runs.
-/
public structure PendingPublication where
  /-- What it writes, for a warning when the write fails. -/
  what : String
  publish : IO Unit
  abort : IO Unit := pure ()

/--
A Lean runtime that the build's keys bind (`Lake.localRuntimeDigest`): the `lean` and compile environment it was
measured for, and the digest (hex) its first measurement in the build gave, `none` when it could not be measured.
-/
public structure RuntimePin where
  lean : FilePath
  env : Array (String × String)
  digest? : Option String

/--
`lean --runtime-digest` run with `env` and nothing inherited, through `Lake.outputProc` (`Lake.spawnProc`, as every
process Lake starts): the runtime digest (hex), `none` when it cannot be measured: `lean` refuses to measure a runtime
with a mapping that matches no file at its path (a deleted file or a `memfd`, src/runtime/runtime_digest.cpp
`open_matched` and `lean_runtime_digest_startup`) and exits with an error.
-/
public def measureRuntime (lean : FilePath) (env : Array (String × String)) : BaseIO (Option String) := do
  let out? ← (outputProc {
    cmd := lean.toString, args := #["--runtime-digest"], env := env.map (fun (n, v) => (n, some v))
    inheritEnv := false}).toBaseIO
  let .ok out := out? | return none
  let d := out.stdout.trimAscii.copy
  let hex (c : Char) := c.isDigit || ('a' ≤ c && c ≤ 'f')
  if out.exitCode == 0 && d.length == 64 && d.all hex then return some d else return none

/--
What a build's decisions share (`Lake.Usage.decide`): the store, which holds the build's memo and the control the build
reads once, when it first needs it (`Lake.Usage.Store.control`); the toolchain's admission when the build started,
with what it pinned (`start`), and the directory its verification falls back to when the toolchain's own is not
writable; the toolchain facts (`UsageToolchain`, made on first use); the SHA-256 of each module's `.qcontrib` as the job
that made or kept its outputs recorded it; and what the build publishes outside the workspace, which it writes once a
check of the toolchain against the pin passes and its commit record covers it (`Lake.commitCheckpoint`): the entries
of its compiles, and the queue of its other publications (Lake cache mappings, remote cache queue lines).
-/
public structure UsageContext where
  store : Lake.Usage.Store
  /-- The toolchain's admission when the build started (`Lean.Toolchain.admitPinned`), with its pin, against which
  every later check of the build compares (`Lean.Toolchain.admitAgainst`); else the first file that differs, with why.
  `none` for a toolchain without `compilerDigest`, which has no admission. -/
  start : Option (Except (FilePath × String) Lean.Toolchain.Pin)
  verifiedFallback : FilePath
  toolchain : Std.Mutex (Option (Except String UsageToolchain))
  contribs : Std.Mutex (Lean.NameMap Sha256)
  entries : Std.Mutex (Array Lake.Usage.Entry)
  /-- The build's publications outside the workspace but its store entries, in the order the build made them
  (`Lake.publishAfterAdmission`); a checkpoint takes those queued before it (`Lake.commitCheckpoint`). -/
  pending : Std.Mutex (Array PendingPublication)
  /-- The first failure to write the store (its path and why), after which the build writes no entry; reported once, at
  the build's end (`Lake.settleBuild`). A lost entry loses keeps, never soundness. -/
  storeUnwritable : Std.Mutex (Option String)
  /-- The first check of the toolchain against `start` that failed during the build, with why; then no later
  checkpoint commits, and the build fails at its end (`Lake.settleBuild`). Checkpoints hold it while they run, so they
  run one at a time. -/
  checkFailed : Std.Mutex (Option String)
  /-- Set when the build's jobs have ended: the checkpoint timer (`Lake.startCheckpoints`) then stops. -/
  stopCheckpoints : IO.Ref Bool
  /-- The warnings of the checkpoints that the timer ran, which the build logs at its end (`Lake.settleBuild`). -/
  checkpointWarnings : Std.Mutex (Array String)
  /--
  The Lean runtimes the build's keys bind, by `lean` and compile environment (`Lake.localRuntimeDigest`): the first
  measurement in the build is its pin. Every check of the build measures each again (`Lake.commitCheckpoint`): a
  change fails the check, and the segment does not commit, as a toolchain replacement does (plan task 4.21).
  -/
  runtimes : Std.Mutex (Std.HashMap String RuntimePin)
  /-- The build's checkpoint (`Lake.commitCheckpoint`), which an input lock's release runs when another Lake process
  waits on the lock (`Lake.InputLock.releasePublishing`); nothing before the build starts its checkpoints. -/
  checkpointNow : IO.Ref (BaseIO Unit)

/-- The traces of the toolchain's files that its stamp (`BuildContext.leanTrace`) does not cover
(`Lake.toolchainTraces`). -/
public structure ToolchainTraces where
  /-- The files that an import loads of the toolchain's modules outside the compiler, which the import traces of a
  module that imports one hold (`Lake.addToolchainImport`). -/
  modules : BuildTrace
  /-- The files that a native compile of a Lean C file can read (`Lake.nativeCompileFile`): the toolchain's headers,
  and its bundled C compiler, linker and archiver with the files they load. Every such compile's trace holds it. -/
  nativeCompile : BuildTrace
  /-- The files that a native link with Lean's flags can read (`Lake.nativeLinkFile`): those of `nativeCompile`, and
  the libraries of `lib/lean` that the flags name. Every such link's trace holds it. -/
  nativeLink : BuildTrace
  /-- The files of `leanir` outside the compiler's identity (`Lake.leanirFile`): `bin/leanir`, the `LeanIR` modules'
  parts and library, and the toolchain's shared libraries it loads. The trace of every module whose code generation is
  postponed holds it, and so does the trace of that code generation (`Lake.leanirTrace`). -/
  leanir : BuildTrace
  /-- The real paths of the files of the toolchain's native-tool bundle (`Lake.nativeCompileFile`), which admission
  verified against the manifest: a native step reuses its output only when every tool it runs is one of them
  (`Lake.Internal.nativeReuse`). Empty for a toolchain without a readable manifest. -/
  bundle : Array String

/-- A Lake context with a build configuration and additional build data. -/
public structure BuildContext extends BuildConfig, Context where
  leanTrace : BuildTrace
  toolchainTraces : ToolchainTraces
  leanIncludeDirs : Array (Option (FilePath × BuildTrace))
  registeredJobs : JobQueue
  /-- Read-through failures that `finalizeBuild` writes to `remote-status-read.json`. -/
  remoteReadStatus : IO.Ref RemoteReadStatus
  /-- Counts and state for the build-service end-of-build line (`lake: remote: …`, contract C5.1). -/
  remoteStats : IO.Ref RemoteStats
  /--
  The build's module service and promotion state, which `Lake.Build.Module` keeps here (`moduleBuildState`). It is
  `Dynamic` because its type is defined there, and `Workspace.startBuild` makes a new, empty cell for each build.
  -/
  moduleBuildState? : Option (Std.Mutex (Option Dynamic)) := none
  /-- The build's native artifacts and promotions, which `Lake.Build.RemoteExec` keeps here (`nativeBuildState`), as
  `moduleBuildState?` holds the modules'. -/
  nativeBuildState? : Option (Std.Mutex (Option Dynamic)) := none
  /--
  The build's module lines of `LAKE_REMOTE_EXEC_LOG` that wait for its end, which `Lake.Build.RemoteExec` keeps here
  (`deferModuleLine`), as `nativeBuildState?` holds its native state. `mkBuildContext` makes this cell, not
  `Workspace.startBuild`, because the end of the build (`flushModuleLines`) gets the context from before
  `startBuild`.
  -/
  deferredModuleLines : Std.Mutex (Option Dynamic)
  /--
  Input-to-output(s) map for hashes of the tracked package's artifacts.
  If `none`, tracking outputs is disabled for this build.
  -/
  outputsRef? : Option CacheRef := none
  /--
  Cancellation token for the build. Once the token is set, job continuations
  (e.g., `Job.mapM` / `Job.bindM`) error instead of scheduling new work;
  already-running tasks complete normally. If `none`, cancellation is disabled.
   Only the build monitor should set this token: reporting assumes that a counted failure exists when the token is set.
  -/
  cancelTk? : Option IO.CancelToken := none
  /-- The stamp files of the workspace's packages as the build found them (`openStamps`). -/
  stamps : StampView := {}
  /--
  The workspace's module-times record: compile priorities read at the start of the build, and the
  compile times recorded during it. `none` when the build does not compile (`checkNoBuild`).
  -/
  moduleTimes? : Option ModuleTimes := none
  /--
  The cell of each module that a setup outside the module system has walked (`Lake.ModuleCell`, by module name), made
  once per build. The values are `Dynamic` because `Lake.ModuleCell` holds Lake's build types. Concurrent jobs share
  it, so the map is persistent: an update copies only the nodes it changes.
  -/
  moduleCells : Std.Mutex (Lean.PHashMap Lean.Name Dynamic)
  /-- The sink of the decision records, if `LAKE_USAGE_DECISIONS` names a file. -/
  decisionSink? : Option DecisionSink
  /-- What the build's decisions share (`UsageContext`). -/
  usage : UsageContext
  /--
  The hash of each file this build hands compiles as an import artifact, by its absolute normalized path, with the
  object (device, inode and state, `Lake.stateOf`) that Lake stored with that hash (`Lake.recordImportIds`): taken
  around the read that gave the hash, after Lake's own steps on the file since; none yet where Lake holds none that is
  still the object at the path, which the first compile that is handed the file verifies by reading its bytes
  (`Lake.recordedObj?`) and records here. `none` for a file that two artifacts of the build gave different hashes, or
  whose bytes are not the ones hashed. A compile's open of an import artifact is keyed only if it reached the object
  recorded here (`Lake.ModuleReads.ofLeanRecord`).
  -/
  importIds : Std.Mutex (Std.HashMap String (Option (Hash × Option ((UInt64 × UInt64) × String))))

/-- A transformer to equip a monad with a `BuildContext`. -/
public abbrev BuildT := ReaderT BuildContext

/-- A monad equipped with a Lake build context. -/
public abbrev MonadBuild (m : Type → Type u) :=
  MonadReaderOf BuildContext m

public instance [Pure m] : MonadLift LakeM (BuildT m) where
  monadLift x := fun ctx => pure <| x.run ctx.toContext

@[inline] public def getBuildContext [MonadBuild m] : m BuildContext :=
  readThe BuildContext


@[inline] public def getLeanTrace [Functor m] [MonadBuild m] : m BuildTrace :=
  (·.leanTrace) <$> getBuildContext

@[inline] public def getBuildConfig [Functor m] [MonadBuild m] : m BuildConfig :=
  (·.toBuildConfig) <$> getBuildContext

@[inline] public def getModuleTimes? [Functor m] [MonadBuild m] : m (Option ModuleTimes) :=
  (·.moduleTimes?) <$> getBuildContext

@[inline] public def getStamps [Functor m] [MonadBuild m] : m StampView :=
  (·.stamps) <$> getBuildContext

@[inline, inherit_doc BuildConfig.oldMode]
public def getIsOldMode [Functor m] [MonadBuild m] : m Bool :=
  (·.oldMode) <$> getBuildConfig

@[inline, inherit_doc BuildConfig.trustHash]
public def getTrustHash [Functor m] [MonadBuild m] : m Bool :=
  (·.trustHash) <$> getBuildConfig

/-- Whether the build may start no build action: under the user's `--no-build` (`BuildConfig.noBuild`), or in a
reader's run (`BuildConfig.heldReader`). -/
@[inline] public def getNoBuild [Functor m] [MonadBuild m] : m Bool :=
  (fun cfg => cfg.noBuild || cfg.heldReader) <$> getBuildConfig

@[inline, inherit_doc BuildConfig.heldReader]
public def getHeldReader [Functor m] [MonadBuild m] : m Bool :=
  (·.heldReader) <$> getBuildConfig

@[inline, inherit_doc BuildConfig.noRestore]
public def getNoRestore [Functor m] [MonadBuild m] : m Bool :=
  (·.noRestore) <$> getBuildConfig

@[inline, inherit_doc BuildConfig.verbosity]
public def getVerbosity [Functor m] [MonadBuild m] : m Verbosity :=
  (·.verbosity) <$> getBuildConfig

@[inline] public def getIsVerbose [Functor m] [MonadBuild m] : m Bool :=
  (· == .verbose) <$> getVerbosity

@[inline] public def getIsQuiet [Functor m] [MonadBuild m] : m Bool :=
  (· == .quiet) <$> getVerbosity

@[inline, inherit_doc BuildConfig.leanOptOverrides]
public def getLeanOptOverrides [Functor m] [MonadBuild m]
    : m (Lean.NameMap Lean.LeanOptions) :=
  (·.leanOptOverrides) <$> getBuildConfig

@[inline, inherit_doc BuildConfig.macosxDeploymentTarget?]
public def getMacOSXDeploymentTarget? [Functor m] [MonadBuild m] : m (Option String) :=
  (·.macosxDeploymentTarget?) <$> getBuildConfig
