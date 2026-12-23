/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Init.Data.Array.Basic
import Lean.PrivateName
import Init.Meta.Defs
import Init.NotationExtra

/-! # The state of Lake that the resident Lake process holds from one build to the next

Each table classes every member of a class of Lake's code, and the test `residentInventory` holds
it to the code: a new member that no table names fails it.
-/

open Lean

namespace Lake.Resident

/-- How the resident process treats an initialized value of Lake from one build to the next. -/
public inductive StateClass where
  /-- Given the value of a new process before each build, and again when the build ends. -/
  | reset
  /-- Kept, for the reason given. -/
  | kept (why : String)

/-- What a difference of a field of `Lake.Env` from the last build does. -/
public inductive FieldClass where
  /-- The load reads it: the workspace is loaded again. -/
  | load
  /-- Only the build reads it: the new value replaces the old one in the kept workspace. -/
  | buildOnly

/-- The declaration that a builtin elaborator or macro attribute adds for the private definition
`decl` of `mod` (`Lean.declareBuiltin`), by the name that `residentInventory` lists. -/
def regBuiltin (mod decl : Name) : Name :=
  decl ++ `_regBuiltin ++ (mkPrivateNameCore mod decl).appendIndexAfter 1

/-- The anonymous `builtin_initialize` of `Lake.DSL.Attributes`, by its hygienic name. -/
def testRunnerInit : Name :=
  `Lake.initFn |>.str "_@" |>.str "Lake" |>.str "DSL" |>.str "Attributes"
    |>.num 945171751 |>.str "_hygCtx" |>.str "_hyg" |>.num 2

def counter : StateClass := .kept "a counter that only grows; its values stay unique over the process's builds"
def bareLock : StateClass := .kept "a lock that holds no value"
def attrReg : StateClass := .kept "registers an attribute of Lake's DSL; no build's state"
def extension : StateClass := .kept "registers an environment extension of Lake's DSL; no build's state"
def builtin : StateClass := .kept "registers a builtin elaborator or macro of Lake's DSL; no build's state"

/-- Every initialized value of Lake, reset before each build or kept with its reason. -/
public def processState : Array (Name × StateClass) := #[
  (`Lake.checkOnly, .kept "true only while the background check runs; cleared after its tasks stop or end"),
  (`Lake.compilerMemo, .reset),
  (`Lake.macrosMemo, .reset),
  (`Lake.registry, .kept "the claims this process holds; their compiles release them before the build ends"),
  (`Lake.claimIds, counter),
  (`Lake.claimWaits, .kept "the waits for claims, which end before their build does"),
  (`Lake.runningCompiles, .kept "the count of compiles that run, zero between builds"),
  (`Lake.claimParty, .reset),
  (`Lake.deferrals, .reset),
  (`Lake.claimSightings, .reset),
  (`Lake.buildPush, .kept "`endBuildPush` clears it at the end of each build"),
  (`Lake.noHardLinkDirs, .reset),
  (`Lake.inputLockWarned, .reset),
  (`Lake.processStderr, .reset),
  (`Lake.rejectedArchives, .reset),
  (`Lake.witnessesReaped, .reset),
  (`Lake.remoteReadProbeTask, .reset),
  (`Lake.remoteInvocationId, .reset),
  (`Lake.remoteDecisionRef, .reset),
  (`Lake.remoteInlineSourcePathRef, .reset),
  (`Lake.remoteMismatchWarned, .reset),
  (`Lake.remoteEpochRef, counter),
  (`Lake.remoteProbeTimer, .kept "`shutdownRemote` stops the timer at the end of each build"),
  (`Lake.remoteProbeTimerSerial, counter),
  (`Lake.remoteProbeAbandonedRef, .reset),
  (`Lake.remoteLogLock, bareLock),
  (`Lake.remoteDecisionReported, .reset),
  (`Lake.stampFiles, .reset),
  (`Lake.stampPending, .reset),
  (`Lake.stampWriter, .kept "each build starts and ends its writer (`startStampWrites`, `writeStamps`); \
    its generation only grows"),
  (`Lake.stampWriting, bareLock),
  (`Lake.stampOpenHook, .reset),
  (`Lake.stampWriteHook, .reset),
  (`Lake.parsedUsages, .reset),
  (`Lake.dropFileLock, bareLock),
  (testRunnerInit, attrReg),
  (`Lake.packageAttr, attrReg),
  (`Lake.packageDepAttr, attrReg),
  (`Lake.postUpdateAttr, attrReg),
  (`Lake.scriptAttr, attrReg),
  (`Lake.defaultScriptAttr, attrReg),
  (`Lake.leanLibAttr, attrReg),
  (`Lake.leanExeAttr, attrReg),
  (`Lake.externLibAttr, attrReg),
  (`Lake.inputFileAttr, attrReg),
  (`Lake.inputDirAttr, attrReg),
  (`Lake.targetAttr, attrReg),
  (`Lake.defaultTargetAttr, attrReg),
  (`Lake.testDriverAttr, attrReg),
  (`Lake.lintDriverAttr, attrReg),
  (`Lake.moduleFacetAttr, attrReg),
  (`Lake.packageFacetAttr, attrReg),
  (`Lake.libraryFacetAttr, attrReg),
  (`Lake.nameExt, extension),
  (`Lake.dirExt, extension),
  (`Lake.optsExt, extension),
  (`Lake.importEnvCache, .kept "the imported environments of Lean's and Lake's own modules under the \
    current search path, which do not change while the process runs; the process drops any other after \
    each load (`forgetWorkspaceImportEnvs`)"),
  (`Lake.importEnvMisses, .kept "the process's imports of Lake's configuration environment over its \
    life (`configImports`): the process ends after a build that makes it pass one (`Server.serveBuild`)"),
  (`Lake.beforeImportEnv, .kept "set once the process has finished a load that imported: a later import \
    records that the check before the load missed it (`Server.importsAgain`, `missedHandover`)"),
  (`Lake.afterImportEnv, .kept "set by each load of the resident process to its build's import hold, and unset when \
    the load ends (`Server.importHold`, `Server.endLoad`)"),
  (`Lake.loadObserver, .kept "set only by a build that loads, from before its driver parses the command line to the \
    end of its load (`Server.runBuild`, `Server.endLoad`)"),
  (`Lake.buildSlots, .reset),
  (`Lake.lentSlotWaits, .reset),
  (`Lake.CacheToken.cached, .reset),
  (`Lake.tmpPathCount, counter),
  (`Lake.spawnMutex, bareLock),
  (`Lake.buildLockHandle, .kept "`withBuildLock` sets it for a build and clears it when the build ends"),
  (`Lake.buildLockWaitShown, .kept "set only by the client of `lake build` before it builds in its own process \
    (`exit-timeout`), which a resident process never runs, so it stays false there"),
  (`Lake.buildExit, .reset),
  (`Lake.lendingWorkers, .reset),
  (`Lake.buildStoreObserver, .reset),
  (`Lake.buildStartHook, .reset),
  (`Lake.storeHook, .reset),
  (`Lake.registerHook, .reset),
  (`Lake.sourceStatHook, .reset),
  (`Lake.outputStatHook, .reset),
  (`Lake.remoteLineHook, .reset),
  (`Lake.remoteStatHook, .reset),
  (`Lake.serviceHook, .reset),
  (`Lake.nativeHook, .reset),
  (`Lake.linkNames, .reset),
  (`Lake.linkCarryDone, .reset),
  (`Lake.linkCarryState, .reset),
  (`Lake.ReadBroker.state, .kept "the reads in flight, which end before their build does"),
  (`Lake.ReadBroker.waiters, .kept "the count of reads in flight, zero between builds"),
  (`Lake.RemoteExec.connRef, .kept "`shutdownRemote` closes the bridge at the end of each build"),
  (`Lake.RemoteExec.connSerial, counter),
  (`Lake.RemoteExec.waiters, .kept "the count of requests in flight, zero between builds"),
  (regBuiltin `Lake.DSL.Config `Lake.DSL.elabDirConst, builtin),
  (regBuiltin `Lake.DSL.Config `Lake.DSL.elabGetConfig, builtin),
  (regBuiltin `Lake.DSL.Config `Lake.DSL.elabNameConst, builtin),
  (regBuiltin `Lake.DSL.Key `Lake.DSL.expandModuleTargetKeyLit, builtin),
  (regBuiltin `Lake.DSL.Key `Lake.DSL.expandPackageTargetKeyLit, builtin),
  (regBuiltin `Lake.DSL.Meta `Lake.DSL.elabMetaIf, builtin),
  (regBuiltin `Lake.DSL.Meta `Lake.DSL.elabRunIO, builtin),
  (regBuiltin `Lake.DSL.Package `Lake.DSL.elabPackageCommand, builtin),
  (regBuiltin `Lake.DSL.Package `Lake.DSL.expandPostUpdateDecl, builtin),
  (regBuiltin `Lake.DSL.Require `Lake.DSL.expandRequireDecl, builtin),
  (regBuiltin `Lake.DSL.Script `Lake.DSL.expandScriptDecl, builtin),
  (regBuiltin `Lake.DSL.Targets `Lake.DSL.elabInputDirCommand, builtin),
  (regBuiltin `Lake.DSL.Targets `Lake.DSL.elabInputfileCommand, builtin),
  (regBuiltin `Lake.DSL.Targets `Lake.DSL.elabLeanExeCommand, builtin),
  (regBuiltin `Lake.DSL.Targets `Lake.DSL.elabLeanLibCommand, builtin),
  (regBuiltin `Lake.DSL.Targets `Lake.DSL.expandExternLibCommand, builtin),
  (regBuiltin `Lake.DSL.Targets `Lake.DSL.expandLibraryFacetDecl, builtin),
  (regBuiltin `Lake.DSL.Targets `Lake.DSL.expandModuleFacetDecl, builtin),
  (regBuiltin `Lake.DSL.Targets `Lake.DSL.expandPackageFacetDecl, builtin),
  (regBuiltin `Lake.DSL.Targets `Lake.DSL.expandTargetCommand, builtin),
  (regBuiltin `Lake.DSL.VerLit `Lake.DSL.elabEvalVersion, builtin),
  (regBuiltin `Lake.DSL.VerLit `Lake.DSL.expandVerLit, builtin)
]

/-- Each definition of Lake that calls an exit of the process, with what it does in a resident build. -/
public def exitSites : Array (Name × String) := #[
  (`Lake.exitBuild, "gives the client what the build wrote to descriptors 1 and 2 until then (`BuildExit.resident`'s \
    `beforeExit`), then ends the build alone: its code becomes the build's exit status"),
  (`Lake.exitProcess, "calls `exitBuild`; the `forceExit` path is taken only where an exit ends the process"),
  (`Lake.finalizeBuild, "`--no-build` with a build needed (3) and a service-only failure (75) call \
    `exitProcess`, which ends the build"),
  (`Lake.cli, "ends the process only with `oneShot`, which the resident process never sets"),
  (`Lake.Resident.shutdown, "the resident process's own end: once no client is served, during a build whose client \
    has gone on `SIGTERM`, or before its admission")
]

/--
Each caller of `spawnProc`, `spawnProcWithStderr`, `outputProc` or `runProc`, with where its child's
output goes in a resident build.
-/
public def spawnSites : Array (Name × String) := #[
  (`Lake.outputProc, "captured by the caller"),
  (`Lake.runProc, "captured by the caller"),
  (`Lake.outputLending, "captured by the caller"),
  (`Lake.rawProc, "captured by the caller"),
  (`Lake.captureProc?, "captured by the caller"),
  (`Lake.testProc, "null"),
  (`Lake.runForwarded, "piped, and written to the calling thread's streams: the client's in a resident build"),
  (`Lake.spawnProcWithStderr, "standard error `childStderr`: piped and copied to the client's; standard \
    input and output as its caller gives them"),
  (`Lake.runCompiler, "captured by the caller"),
  (`Lake.startBuildPush, "null; the push writes its own log"),
  (`Lake.runForegroundPush, "captured into the push's log"),
  (`Lake.KeptChecker.start, "standard input and output piped to Lake; standard error `childStderr`: \
    piped and copied to the client's"),
  (`Lake.CacheToken.run, "standard output piped to Lake; standard error `childStderr`: piped and \
    copied to the client's"),
  (`Lake.ReadBroker.runCurl, "standard output null, standard error piped to Lake"),
  (`Lake.RemoteExec.spawnBridge, "standard input and output piped to Lake; standard error \
    `childStderr`: piped and copied to the client's"),
  (`Lake.CacheService.runTransfer, "piped to Lake"),
  (`Lake.CacheService.downloadArtifacts.fetchUrls, "captured by the caller"),
  (`Lake.findLeanSysroot?, "captured by the caller"),
  (`Lake.LeanInstall.get.getGithash, "captured by the caller"),
  (`Lake.Workspace.updateToolchain, "the Elan restart: `runForwarded`, so its output reaches the client"),
  (`Lake.env, "`lake env` and `lake exe`, which never run in a resident build"),
  (`Lake.Workspace.evalLeanFile, "`lake lean`, which never runs in a resident build"),
  (`Lake.lake.env, "`lake env`, which never runs in a resident build"),
  (`Lake.serve, "`lake serve`, which never runs in a resident build"),
  (`Lake.Samply.requireCmd, "`lake samply`, which never runs in a resident build"),
  (`Lake.Samply.run, "`lake samply`, which never runs in a resident build"),
  (`Lake.Check.whichExe, "`lake check` and `lake comparator`, which never run in a resident build"),
  (`Lake.Check.runSandBoxedWithStdoutTo.pipedOutput, "`lake check` and `lake comparator`, which never run \
    in a resident build"),
  (`Lake.Check.runSandBoxedWithStdout, "`lake check` and `lake comparator`, which never run in a resident \
    build"),
  (`Lake.Check.runSandBoxedExitCode, "`lake check` and `lake comparator`, which never run in a resident \
    build"),
  (`Lake.Check.runSandBoxedBuild, "`lake check` and `lake comparator`, which never run in a resident build"),
  (`Lake.Resident.signal, "null: a `kill` of a checked process, or of the process group of a start \
    shell that another client started"),
  (`Lake.Resident.spawnProcess, "null: the resident process's standard streams are null")
]

/--
Each field of `Lake.Env`. The resident process compares the `load` fields (`envLoadView` in
`Lake.CLI.Resident.Server`), which must name the same fields.
-/
public def lakeEnvFields : Array (Name × FieldClass) := #[
  (`lake, .load),
  (`lean, .load),
  (`elan?, .load),
  (`reservoirApiUrl, .load),
  (`githashOverride, .load),
  (`pkgUrlMap, .load),
  (`noCache, .load),
  (`enableArtifactCache?, .buildOnly),
  (`restoreAllArtifacts?, .buildOnly),
  (`usageCutoff, .buildOnly),
  (`usageCutoffKeep, .buildOnly),
  (`usageCutoffReadTasks?, .buildOnly),
  (`logUsageCutoffRecords, .buildOnly),
  (`verifyRetrace, .buildOnly),
  (`traceRetrace, .buildOnly),
  (`noSystemCache, .load),
  (`lakeCache?, .load),
  (`lakeSystemCache?, .load),
  (`lakeConfig?, .load),
  (`cacheKey?, .buildOnly),
  (`cacheArtifactEndpoint?, .buildOnly),
  (`cacheRevisionEndpoint?, .buildOnly),
  (`cacheService?, .buildOnly),
  (`cacheTokenCmd?, .buildOnly),
  (`remoteCache?, .buildOnly),
  (`remoteExec?, .buildOnly),
  (`remoteCacheQueue, .buildOnly),
  (`remoteCacheAliases, .buildOnly),
  (`remoteCacheClaims, .buildOnly),
  (`claimTakeoverSecs, .buildOnly),
  (`claimDeferSecs, .buildOnly),
  (`claimSlots, .buildOnly),
  (`pushShell, .buildOnly),
  (`initLeanPath, .load),
  (`initLeanSrcPath, .load),
  (`initSharedLibPath, .load),
  (`initPath, .load),
  (`toolchain, .load)
]

/-- What a difference of a field of `Lake.BuildConfig` from the last build does to the kept results. -/
public inductive ConfigClass where
  /-- The monitor applies it when it reports a job, a reused one too: no fallback. -/
  | report (why : String)
  /-- It changes a result: a difference from the last build is the fallback `options`. -/
  | result (why : String)

/-- Each field of `Lake.BuildConfig` (`Build/Context.lean:26-51`), with what a difference from the last build does. -/
public def buildConfigFields : Array (Name × ConfigClass) := #[
  (`failLv, .report "`--wfail` and `--iofail`: the monitor fails the build on a replayed job's entry too"),
  (`outLv, .report "the level of the entries that the monitor prints, of a replayed job's log too"),
  (`ansiMode, .report "how the monitor prints"),
  (`out, .report "where the monitor prints"),
  (`oldMode, .result "`--old`: the checks of the traces by modification times"),
  (`trustHash, .result "`--rehash`: the checks read no `.hash` file and hash each file again"),
  (`noBuild, .result "`--no-build`: a key that needs a build fails instead"),
  (`failFast, .report "`--fail-fast`: the build stops scheduling jobs after a failure; a kept result is the same"),
  (`verbosity, .result "`-v` and `-q`: a registered job's caption can hold it (Build/Library.lean:108-113)"),
  (`showSuccess, .report "whether the monitor prints the build's success"),
  (`outputsFile?, .result "`-o`: only an `irArts` run adds a module's entry to the file (Build/Module.lean)"),
  (`outputsIdx, .result "the package whose outputs `-o` records"),
  (`leanOptOverrides, .result "`lake lint`'s options of each module's compile"),
  (`macosxDeploymentTarget?, .result "the deployment target of a native link on macOS"),
  (`forgetContext, .report "whether the build's context stays allocated after the build"),
  (`cancelTk?, .report "the build's cancellation token, which stops jobs and changes no kept result")
]

/-- How a per-build table of the resident process stands to the kept results ("The four lists", `perBuildTables`). -/
public inductive TableClass where
  /-- A record: one key's job writes it, and another key's job or the build's end reads it, so the reuse of a kept key
  writes it again through `writer`. -/
  | record (writer : Name)
  /-- Only its writer reads it. -/
  | writerOnly (why : String)
  /-- No module or library job touches it. -/
  | untouched (why : String)
  /-- The process sets it at each build's start, before any reuse; with `fallback`, a kept result reads it, so that a
  difference from the keeping build's is the fallback `options`. -/
  | start (fallback : Bool) (why : String)
  /-- Its readers, by facet, are never kept. -/
  | neverKept (readers : Array Name) (why : String)

def hook : TableClass := .start false "a hook that the resident process sets at each build's start; it holds no result"
def claims : TableClass := .writerOnly "the remote cache's claims of the jobs that run, which they release"
def usageCache : TableClass := .writerOnly "a cache of the usage cutoff that the jobs that run fill and read"
def remoteState : TableClass :=
  .start false "the build service's state of this build, made again at its start; each key that runs reads it again"

/--
Each per-build table: each row of `processState` classed `reset`, and each field of `BuildContext`
(`Build/Context.lean`), classed against the kept results.
-/
public def perBuildTables : Array (Name × TableClass) := #[
  (`Lake.compilerMemo, .start true "the C compiler's identity, which a kept native key's trace holds"),
  (`Lake.macrosMemo, .start true "the C compiler's predefined macros, which a kept native key's trace holds"),
  (`Lake.claimParty, claims),
  (`Lake.deferrals, claims),
  (`Lake.claimSightings, claims),
  (`Lake.noHardLinkDirs, .writerOnly "the caches whose file system did not hard-link; their inserts read it"),
  (`Lake.inputLockWarned, .writerOnly "whether an input lock's warning was printed in this build"),
  (`Lake.processStderr, .start false "the client's standard error, set at each build's start"),
  (`Lake.rejectedArchives, .writerOnly "the archives that this build could not unpack, which its jobs do not restore"),
  (`Lake.witnessesReaped, .writerOnly "whether this build removed the quarantine's old witnesses"),
  (`Lake.remoteReadProbeTask, remoteState),
  (`Lake.remoteInvocationId, .start false "a new invocation id of each build; the reuse writes the kept records again \
    with this build's id"),
  (`Lake.remoteDecisionRef, .start false "the remote decision, which each key that runs reads again"),
  (`Lake.remoteInlineSourcePathRef, remoteState),
  (`Lake.remoteMismatchWarned, remoteState),
  (`Lake.remoteProbeAbandonedRef, remoteState),
  (`Lake.remoteDecisionReported, remoteState),
  (`Lake.stampFiles, .start false "the stamp files, read again at each build's start"),
  (`Lake.stampPending, .writerOnly "the stamp changes of this build, which its end writes"),
  (`Lake.stampOpenHook, hook),
  (`Lake.stampWriteHook, hook),
  (`Lake.parsedUsages, usageCache),
  (`Lake.buildSlots, .untouched "the build slots of the jobs that run, which no result holds"),
  (`Lake.lentSlotWaits, .untouched "the waits for lent build slots, which no result holds"),
  (`Lake.CacheToken.cached, .start false "the cache token, read again at the build's first request"),
  (`Lake.buildExit, .start false "how an exit of this build ends it, set at each build's start"),
  (`Lake.lendingWorkers, .start false "whether this build lends its task pool's workers"),
  (`Lake.buildStoreObserver, hook),
  (`Lake.buildStartHook, hook),
  (`Lake.storeHook, hook),
  (`Lake.registerHook, hook),
  (`Lake.sourceStatHook, hook),
  (`Lake.outputStatHook, hook),
  (`Lake.remoteLineHook, hook),
  (`Lake.remoteStatHook, hook),
  (`Lake.serviceHook, hook),
  (`Lake.nativeHook, hook),
  (`Lake.linkNames, .writerOnly "the names that this build's hard links made, which its end writes to the link record"),
  (`Lake.linkCarryDone, .start false "whether this build's check of the link record ran"),
  (`Lake.linkCarryState, .start false "the tree of this build's link record, set at its start, and the check of its \
    stamp lines, made at the build's first call of `linkCarryCheck`"),
  (`Lake.BuildContext.leanTrace, .start false "Lean's githash, which the key fixes for the process"),
  (`Lake.BuildContext.leanIncludeDirs, .start true "a bootstrap package's include trace, which each kept `c.o` \
    trace mixes in"),
  (`Lake.BuildContext.registeredJobs, .record `Lake.JobQueue.push),
  (`Lake.BuildContext.remoteReadStatus, .writerOnly "the read failures of the remote cache of the jobs that run, \
    which the build's end writes"),
  (`Lake.BuildContext.remoteStats, .record `Lake.writeRemoteStats),
  (`Lake.BuildContext.outputsRef?, .start true "`-o`'s table: a build with `-o` is the fallback `options`"),
  (`Lake.BuildContext.stamps, .start false "the stamp files as the build found them; each key that runs reads them"),
  (`Lake.BuildContext.moduleTimes?, .record `Lake.ModuleTimes.markSeen),
  (`Lake.BuildContext.moduleBuildState?, .start false "each build's module service and promotion state, which \
    `Workspace.startBuild` makes new; a key that runs fills it, and the keep keeps no module that it holds as promoted \
    or untraced (`serviceModules`)"),
  (`Lake.BuildContext.nativeBuildState?, .record `Lake.registerNativeArtifactIn),
  (`Lake.BuildContext.sidecarCache, usageCache),
  (`Lake.BuildContext.fileDigests, usageCache),
  (`Lake.BuildContext.digestLog, usageCache),
  (`Lake.BuildContext.kernelProviders, usageCache),
  (`Lake.BuildContext.usageViews, usageCache),
  (`Lake.BuildContext.usageFacts, usageCache),
  (`Lake.BuildContext.keptChecker?, .start false "the kept-module checker, which each key that runs asks"),
  (`Lake.BuildContext.keptExclude, .start false "the modules that the kept-module checker leaves out"),
  (`Lake.BuildContext.usageCutoffInFlight, .untouched "the count of the usage cutoff's reads in flight")
]

public inductive BackgroundClass where
  | own (why : String)
  | unset (why : String)
  | guarded (why : String)
  | reset (why : String)
  | shared (why : String)

public def backgroundGlobals : Array (Name × BackgroundClass) :=
  let hooks := #[`Lake.buildStartHook, `Lake.storeHook, `Lake.registerHook, `Lake.sourceStatHook,
    `Lake.outputStatHook, `Lake.remoteLineHook, `Lake.remoteStatHook, `Lake.serviceHook, `Lake.nativeHook,
    `Lake.stampOpenHook, `Lake.stampWriteHook, `Lake.buildStoreObserver]
  let guarded := #[`Lake.registry, `Lake.claimIds, `Lake.claimWaits, `Lake.runningCompiles, `Lake.buildPush,
    `Lake.remoteProbeTimer, `Lake.remoteProbeTimerSerial, `Lake.tmpPathCount, `Lake.spawnMutex,
    `Lake.buildLockHandle, `Lake.ReadBroker.state, `Lake.ReadBroker.waiters, `Lake.RemoteExec.connRef,
    `Lake.RemoteExec.connSerial, `Lake.RemoteExec.waiters, `Lake.stampWriter, `Lake.stampWriting,
    `Lake.dropFileLock]
  let globals := processState.map fun (name, cls) =>
    (name, if hooks.contains name then .unset "the build and record hooks are cleared before background work"
      else if guarded.contains name then .guarded "check-only mode stops the write, spawn or service request before it"
      else match cls with
      | .reset => .reset "the background check is joined before resetProcessState and the next build"
      | .kept why => .shared why)
  globals ++ (perBuildTables.filterMap fun (name, _) =>
    match name with
    | .str `Lake.BuildContext _ =>
      some (name, .own "a fresh check context; no build reads its queues, tables or configuration")
    | _ => none)

/-- How a Lake definition that changes a name in a directory before the link record's check (`linkCarryCheck`) stands
to that check. -/
public inductive WriteClass where
  /-- It runs only after a trigger in each of its callers in a build: each caller that calls it before the check
  changes a name through it. -/
  | afterTrigger (why : String)
  /-- It changes only names that the link record never stamps (no link is recorded in their directories). -/
  | unstamped (why : String)
  /-- It runs outside a build and a linking `lake cache` command. -/
  | outsideBuild (why : String)

def buildCommand : WriteClass :=
  .afterTrigger "a build action's command, which its job runs in the build that it gives `buildAction` (or one of its \
    runners), after the check"
def gitQuery : WriteClass :=
  .unstamped "runs a `git` query in a repository, which writes no file under a build directory or the Lake cache"
def cachePush : WriteClass :=
  .unstamped "`lake cache push`'s own files in the Lake cache (its staging directory, queue, locks, logs), in which no \
    link is recorded"
def residentFile : WriteClass :=
  .unstamped "the resident process's private files (its directories, records, locks, secrets, logs), outside every \
    build directory and the Lake cache"
def checkCommand : WriteClass :=
  .outsideBuild "`lake check`'s sandboxed runs and their temporary files, outside a build of this process"
def initCommand : WriteClass := .outsideBuild "`lake new` and `lake init`, which make a package and build nothing"
def loadStep : WriteClass :=
  .outsideBuild "the workspace's load or `lake update`, which run before a build starts (and in the resident process, \
    before its build's start)"

/--
Each Lake definition that changes a name in a directory before the link record's check and neither runs the check first
nor calls a definition that runs it on every path, with why that does not delay a carry.
-/
public def writeSites : Array (Name × WriteClass) := #[
  -- `Util/IO.lean`
  (`Lake.createParentDirs, .afterTrigger "makes the directories of a path that its caller writes next"),
  (`Lake.writeBinFileToNewTmp, .afterTrigger "the temporary file of `publishNewFile` and `writeBinFileReplacing`"),
  (`Lake.publishNewFile, .afterTrigger "publishes the file that its caller names (`writeBinFileIfNew`, \
    `writeFileIfNew`)"),
  (`Lake.writeBinFileIfNew, .afterTrigger "a new cache entry of `Cache.insertEntry` and of `lake cache unstage`, each \
    after its check"),
  (`Lake.writeFileIfNew, .afterTrigger "the file that its caller names (`Cache.writeOutputsCore`'s mappings)"),
  (`Lake.writeBinFileReplacing, .afterTrigger "a cache entry of `lake cache unstage --overwrite`, after the command's \
    check"),
  (`Lake.writeFileFlushed, .afterTrigger "the temporary file that its caller renames into place (`writeFileAtomic`, \
    `Cache.writeUsageIndex`)"),
  (`Lake.writeBinFileFlushed, .afterTrigger "the file that its caller names: `copyFile`'s copy, and the temporary file \
    of `CacheService.writeArtifactCopy` and of `Cache.writeUsageIndex`'s compact record"),
  (`Lake.copyFile, .afterTrigger "a copy that `restoreArtifact`, `placeFileAs` and `lake cache stage` make after their \
    checks"),
  (`Lake.writeFileAtomic, .unstamped "a status, queue or record file: the Lake cache's read status, push queue and \
    push status, a cache mapping under `outputs/`, the resident process's records"),
  (`Lake.copyDirAll, .outsideBuild "copies a local dependency when the workspace's load materializes it"),
  -- `Util/Lock.lean`, which no Lake code calls
  (`Lake.busyAcquireLockFile.busyLoop, .outsideBuild "the lock file of `withLockFile`, which no Lake code calls"),
  (`Lake.withLockFile, .outsideBuild "removes the lock file that its caller names; no Lake code calls it"),
  -- `Util/Git.lean`
  (`Lake.GitRepo.captureGit, gitQuery),
  (`Lake.GitRepo.captureGit?, gitQuery),
  (`Lake.GitRepo.testGit, gitQuery),
  (`Lake.GitRepo.testExecGit, .outsideBuild "runs `git fetch` in a dependency's repository for `fetchRevision?`, which \
    the workspace's load and `lake update` run"),
  (`Lake.GitRepo.execGit, .outsideBuild "`git` commands that change a dependency's repository (init, fetch, checkout, \
    clean), which the workspace's load and `lake update` run"),
  (`Lake.GitRepo.clone, .outsideBuild "clones a dependency when the workspace's load materializes it"),
  -- the transfers of the Lake cache and of the remote cache
  (`Lake.CacheToken.run, .unstamped "runs the cache token command, whose standard output is the token"),
  (`Lake.CacheToken.withCurlArgs, .unstamped "the token's header file, a temporary file in `$TMPDIR`"),
  (`Lake.ReadBroker.runCurl, .afterTrigger "the broker's `curl` writes each body to the file its read names: under the \
    build's temporary directory for `ReadBroker.getUrl?`, or the temporary name beside an artifact in the Lake cache \
    for `ReadBroker.download`, whose caller (`resolveArtifact`) checks before it sends the read"),
  (`Lake.ReadBroker.runLoop, .afterTrigger "runs `runCurl` for each run of the reads that wait, so its writes are those \
    of the reads that `getUrl?` and `download` sent"),
  (`Lake.ReadBroker.enqueue, .afterTrigger "starts `runLoop` for the reads that wait, which `send` adds"),
  (`Lake.ReadBroker.finish, .afterTrigger "sends a failed read again through `enqueue`"),
  (`Lake.ReadBroker.send, .afterTrigger "adds a read to the broker's queue (`enqueue`)"),
  (`Lake.ReadBroker.sendWithToken, .afterTrigger "sends a read through `send` for `getUrl?` and `download`"),
  (`Lake.ReadBroker.getUrl?, .unstamped "a read's body file under the build's temporary directory, which it removes"),
  (`Lake.ReadBroker.download, .afterTrigger "a download into the Lake cache's artifacts for `downloadRemoteArtifact`, \
    which `resolveArtifact` calls after its check"),
  (`Lake.RemoteExec.spawnBridge, .unstamped "starts the build service's bridge, which writes a file only when a later \
    request materializes an output, in `buildAction` or `Module.promote`, after the check"),
  (`Lake.getUrl?, .unstamped "`curl` writes the body to a temporary file in `$TMPDIR`"),
  (`Lake.getUrl, .unstamped "runs `curl`, whose standard output is the body"),
  (`Lake.downloadArtifactCore, .afterTrigger "a download into the Lake cache's artifacts for `resolveArtifact`, after \
    its check"),
  (`Lake.downloadRemoteArtifact, .afterTrigger "a download into the Lake cache's artifacts for `resolveArtifact`, \
    after its check"),
  (`Lake.CacheService.downloadArtifact, .outsideBuild "downloads one artifact into the Lake cache; no Lake code calls \
    it"),
  (`Lake.CacheService.writeArtifactCopy, .afterTrigger "a copy of a downloaded artifact for `runTransfer`'s monitor \
    and `downloadArtifacts`, each after the check"),
  (`Lake.CacheService.monitorTransfer.handleTransfer, .afterTrigger "moves a download into place in `runTransfer`'s \
    monitor, after `runTransfer`'s check"),
  (`Lake.CacheService.monitorTransfer, .afterTrigger "`runTransfer`'s monitor, after its check"),
  (`Lake.CacheService.downloadArtifacts.createExtraPaths, .afterTrigger "copies a downloaded artifact for \
    `downloadArtifacts`, after its check"),
  (`Lake.CacheService.downloadArtifacts.fetchUrls, .unstamped "the request's body, a temporary file in `$TMPDIR`, and \
    `curl`, whose standard output is the answer"),
  (`Lake.CacheService.requestRemoteObject, .unstamped "`curl` writes the answer's header and body to temporary files \
    in `$TMPDIR`"),
  (`Lake.CacheService.downloadRevisionOutputs?, .unstamped "a revision's mappings file under the Lake cache's \
    `revisions/`, in which no link is recorded"),
  (`Lake.uploadS3, .unstamped "uploads a file with `curl`, which writes no local file"),
  (`Lake.CacheMap.updateFile, .unstamped "a mappings file that `-o` or a `lake cache` command names, in which no link \
    is recorded"),
  (`Lake.CacheMap.writeFile, .unstamped "a mappings file that `-o` or a `lake cache` command names, in which no link \
    is recorded"),
  (`Lake.Cache.writeOutputsCore, .unstamped "an input's mapping under the Lake cache's `outputs/`, in which no link is \
    recorded"),
  (`Lake.Cache.writeUsageIndex, .unstamped "the usage index under the Lake cache, in which no link is recorded"),
  (`Lake.Cache.appendPushQueue, .unstamped "the Lake cache's push queue and its lock file"),
  -- the build's own actions and records
  (`Lake.compileLeanIR, buildCommand),
  (`Lake.compileLeanModule, buildCommand),
  (`Lake.compileO, buildCommand),
  (`Lake.mkArgs, .afterTrigger "the response file of `compileStaticLib`, `compileSharedLib` and `compileExe`"),
  (`Lake.compileStaticLib, buildCommand),
  (`Lake.compileSharedLib, buildCommand),
  (`Lake.compileExe, buildCommand),
  (`Lake.Internal.compileLeanO, buildCommand),
  (`Lake.Internal.linkLeanSharedLib, buildCommand),
  (`Lake.download, .afterTrigger "a download into the path its caller names: `Package.fetchBuildArchive`'s archive, \
    in `buildAction`'s build, and `downloadArtifactCore`'s artifact"),
  (`Lake.untar, .afterTrigger "unpacks a build archive for `Package.fetchBuildArchive`, after its check, and for \
    `lake unpack` (`Package.unpack`), outside a build"),
  (`Lake.tar, .outsideBuild "packs a build directory for `lake pack` (`Package.pack`)"),
  (`Lake.BuildMetadata.writeFile, .afterTrigger "a trace of `writeFetchTrace`, `writeBuildTrace` and \
    `NativeArtifact.notePromoted`, each after its check"),
  (`Lake.setAccessRightsIfChanged, .afterTrigger "the mode of a file of `relinkToEntry`, \
    `Cache.saveArtifactIfMatches`, `resolveArtifact` and `restoreArtifact`, each after its check"),
  (`Lake.reapWitnesses, .afterTrigger "removes old witnesses from the Lake cache's quarantine for the unpack of \
    `Module.recBuildElabArts.fetchFromCache?`, after its check"),
  (`Lake.quarantineAs, .afterTrigger "moves a file into the Lake cache's quarantine for `Cache.quarantine`, after its \
    check"),
  (`Lake.Module.rejectArchive, .afterTrigger "clears a module's outputs and moves an archive that did not unpack into \
    the Lake cache's quarantine, for `Module.recBuildElabArts.fetchFromCache?`, after its check"),
  (`Lake.runCompiler, .unstamped "runs the C compiler to print its version, its predefined macros or a tool's path; it \
    writes no file"),
  (`Lake.KeptChecker.start, .unstamped "starts the kept-module checker, a process of its own that reads a module's \
    outputs and writes no file under a build directory or the Lake cache"),
  (`Lake.lockInputFile, .unstamped "an input lock file in the Lake cache's `locks/`"),
  (`Lake.prepareLeanCommand.mkArgs, .unstamped "the module setup of `lake lean`'s command, a temporary file in \
    `$TMPDIR`"),
  (`Lake.writeModuleTimesFile, .unstamped "`.lake/module-times.tsv` and its temporary file"),
  (`Lake.appendRemoteLog, .unstamped "the log of `LAKE_REMOTE_EXEC_LOG`"),
  (`Lake.appendDigestLog, .unstamped "the usage cutoff's digest log, `.lake/usage-digests`"),
  (`Lake.loadDigestLog, .unstamped "rewrites the usage cutoff's digest log, `.lake/usage-digests`"),
  (`Lake.Workspace.withBuildLock, .unstamped "the workspace build lock, `.lake/build.lock`"),
  (`Lake.LinkRecord.replaceWith, .unstamped "the link record's own files in the Lake cache's `links/`"),
  (`Lake.LinkRecord.appendLines, .unstamped "the link record's own files in the Lake cache's `links/`"),
  (`Lake.LinkRecord.flushCore, .unstamped "the link record's own files and lock in the Lake cache's `links/`"),
  (`Lake.appendCarryLog, .unstamped "the log of `LAKE_LINK_CARRY_LOG`"),
  (`Lake.writeStampFile, .outsideBuild "writes a stamp file for Lake's tests; no Lake code calls it"),
  (`Lake.rotatePushLog, cachePush),
  (`Lake.startBuildPush, .unstamped "the push's follow file and log in the Lake cache, and the spawn of the detached \
    `lake cache push`, which runs the check itself before its first link"),
  (`Lake.runForegroundPush, .unstamped "the push's log in the Lake cache, and the run of `lake cache push`, which runs \
    the check itself before its first link"),
  -- `lake cache push`
  (`Lake.recordDrop, cachePush),
  (`Lake.claimTaker, cachePush),
  (`Lake.stageMapping, cachePush),
  (`Lake.stageOutputs, cachePush),
  (`Lake.stageModule, cachePush),
  (`Lake.stageAlias, cachePush),
  (`Lake.stageLine, cachePush),
  (`Lake.stageChunk, cachePush),
  (`Lake.pushRemoteCache, cachePush),
  -- commands that build nothing in this process
  (`Lake.env, .outsideBuild "`lake env`'s command"),
  (`Lake.lake.env, .outsideBuild "`lake env`'s command"),
  (`Lake.Workspace.evalLeanFile, .outsideBuild "`lake lean`'s run of `lean`"),
  (`Lake.Package.uploadRelease, .outsideBuild "`lake upload`'s run of `gh`"),
  (`Lake.Package.unpack, .outsideBuild "`lake unpack`"),
  (`Lake.serve, .outsideBuild "`lake serve`'s server"),
  (`Lake.Samply.requireCmd, .outsideBuild "`lake samply`'s check of a command"),
  (`Lake.Samply.run, .outsideBuild "`lake samply`'s profile"),
  (`Lake.Shake.run, .outsideBuild "`lake shake`'s rewrite of the sources"),
  (`Lake.BuiltinLint.recordExceptionsToFiles, .outsideBuild "`lake lint`'s exceptions files"),
  (`Lake.lake.translateConfig, .outsideBuild "`lake translate-config`'s new configuration file"),
  (`Lake.Check.whichExe, checkCommand),
  (`Lake.Check.runSandBoxedWithStdoutTo.pipedOutput, checkCommand),
  (`Lake.Check.runSandBoxedWithStdout, checkCommand),
  (`Lake.Check.runSandBoxedExitCode, checkCommand),
  (`Lake.Check.runSandBoxedBuild, checkCommand),
  (`Lake.Check.safeResolveWorkspace, checkCommand),
  (`Lake.Check.safeResolveDeps, checkCommand),
  (`Lake.Check.withSafeCheckExport, checkCommand),
  (`Lake.Check.safeLakeBuild, checkCommand),
  (`Lake.Check.withRunExporter, checkCommand),
  (`Lake.Check.runExternalKernel, checkCommand),
  (`Lake.createLeanActionWorkflow, initCommand),
  (`Lake.initPkg, initCommand),
  (`Lake.init, initCommand),
  (`Lake.new, initCommand),
  -- the load
  (`Lake.findLeanSysroot?, .outsideBuild "runs `lean --print-prefix` when Lake finds its toolchain, before a build"),
  (`Lake.LeanInstall.get.getGithash, .outsideBuild "runs `lean --githash` when Lake finds its toolchain, before a \
    build"),
  (`Lake.importConfigFile, loadStep),
  (`Lake.Manifest.save, loadStep),
  (`Lake.Manifest.saveEntries, loadStep),
  (`Lake.materializeGitRepo, loadStep),
  (`Lake.reuseManifest, loadStep),
  (`Lake.Workspace.updateToolchain, loadStep),
  -- the resident process
  (`Lake.Resident.spawnProcess, .outsideBuild "the client starts the resident process before it sends its build"),
  (`Lake.Resident.signal, .unstamped "sends a signal with `kill`, which writes no file"),
  (`Lake.Resident.ensurePrivateDir, residentFile),
  (`Lake.Resident.withPodLock, residentFile),
  (`Lake.Resident.removeLifecycleFile, residentFile),
  (`Lake.Resident.appendLogLine, residentFile),
  (`Lake.Resident.appendBytes, .unstamped
    "the log of `LAKE_RESIDENT_WATCH_LOG` and the keep's pending files beside it"),
  (`Lake.Resident.PendingLog.remove, .unstamped "a keep's pending file beside the log of `LAKE_RESIDENT_WATCH_LOG`"),
  (`Lake.Resident.startServe, residentFile)
]

/--
How a definition of Lake's load (`Lake.Load`, the CLI's `--packages` parse in `lakeLongOption` and `mkLoadConfig`) that
reads a file, probes a path, lists a directory or starts a process stands to the load's recorder (`Lake.noteLoad`),
whose record decides whether the resident process reuses the loaded workspace.
-/
public inductive LoadReadClass where
  /-- It tells `noteLoad` what each of its `reads` reads, before the read, or the state after its own write. -/
  | recorded (reads : Nat) (why : String)
  /-- Each of its callers in the load tells `noteLoad` what it reads. -/
  | byCaller (why : String)
  /-- A lookup of the update path, whose answer the manifest that the load writes pins: the next load reads the
  manifest, not this. -/
  | pinnedByManifest (why : String)
  /-- No step of the load of `lake build` calls it. -/
  | notLoad (why : String)
  /-- The resident process calls it before a load, with the recorder unarmed, and decides no reuse by it. -/
  | resident (why : String)

/-- Each definition of Lake's load that reads, other than through another definition of this table. -/
public def loadReadSites : Array (Name × LoadReadClass) := #[
  -- `CLI/Main.lean`
  (`Lake.LakeOptions.mkLoadConfig, .recorded 1 "the workspace root's real path"),
  -- `Load/Manifest.lean`
  (`Lake.Manifest.load, .recorded 1 "the root manifest, and each dependency's"),
  (`Lake.Manifest.loadEntries, .recorded 1 "a `--packages` file, and the package overrides file"),
  -- `Load/Toml.lean`
  (`Lake.loadLakeConfig, .recorded 1 "whether the system configuration file exists"),
  (`Lake.loadLakeConfigCore, .recorded 1 "the system configuration file"),
  (`Lake.loadTomlConfig, .recorded 1 "a package's TOML configuration file"),
  -- `Load/Package.lean`
  (`Lake.resolveConfigFile, .recorded 5 "the real path of each configuration file that it tries, and whether \
    `lakefile.toml` is beside a `lakefile.lean`"),
  (`Lake.configFileExists, .notLoad "whether a configuration file exists, for `lake cache stage`, `lake clean` and \
    `lake env`"),
  (`Lake.realConfigFile, .notLoad "the configuration file of `lake setup-file` (`Lake.setupFile`)"),
  -- `Load/Lean/Elab.lean`
  (`Lake.importIdentity, .byCaller "the import cache's key: `importModulesUsingCache` records each module that an \
    import reads outside the toolchain's, which the resident process's key covers"),
  (`Lake.importModulesUsingCache, .recorded 1 "each module of a lakefile's import outside the toolchain's, with each \
    file that the import read for it, after the import"),
  (`Lake.configImportCached, .resident "`Server.importsAgain`'s check before a load, which hands a build over and \
    decides no reuse"),
  (`Lake.elabConfigFile, .recorded 1 "the lakefile, where Lake elaborates it"),
  (`Lake.importConfigFileCore, .byCaller "the compiled configuration, which `importConfigFile` notes before it probes \
    it"),
  (`Lake.importConfigFile, .recorded 7 "the lakefile, the compiled configuration and its trace before they are read, \
    and both again after Lake writes them"),
  -- `Load/Materialize.lean`
  (`Lake.materializeGitRepo, .recorded 12 "the remote URL, the revision and the working tree's state that the load \
    leaves in the repository"),
  (`Lake.materializeGitRepo.resolveUrl, .recorded 2 "whether a URL is a local path, and its real path"),
  (`Lake.materializeGitRepo.checkout, .byCaller "the revision that it checks out, which `materializeGitRepo` notes"),
  (`Lake.materializeGitRepo.checkDiff, .byCaller "the working tree's state, which `materializeGitRepo` notes"),
  (`Lake.mkPath, .recorded 3 "whether a copied dependency's directory exists, and the copy that the load makes"),
  (`Lake.Dependency.materialize, .pinnedByManifest "Reservoir's lookups of a package and its versions"),
  (`Lake.Dependency.materialize.materializeGit, .recorded 1 "the revision of the dependency that the update took"),
  (`Lake.Dependency.materialize.mkDep, .recorded 1 "the dependency directory's real path"),
  (`Lake.PackageEntry.materialize.mkDep, .recorded 1 "the dependency directory's real path"),
  -- `Load/Resolve.lean`
  (`Lake.reuseManifest, .recorded 1 "whether the manifest's packages directory exists, and both directories after the \
    load renames it"),
  (`Lake.Workspace.updateToolchain, .recorded 4 "the `lean-toolchain` files of the root and of its direct \
    dependencies; Lake ends the build where it updates the toolchain")
]

/--
Why a site that writes a file, spawns a process, calls the build service or takes a field out of a stream does not obey
check-only mode.
-/
public inductive CheckOnlyClass where
  /-- No run of the background check reaches it. -/
  | unreachable (why : String)

/-- Each site that does not use check-only mode's flag (`Lake.getCheckOnly`), by its declaration's name. -/
public def checkOnlySites : Array (Name × CheckOnlyClass) := #[
  (`Lake.AnsiMode.isEnabled, .unreachable
    "only stream loggers (OutStream.logger, OutStream.getLogger) and the build driver's monitor ask whether their \
    output stream is a terminal; the check's facet functions log to their job's log"),
  (`Lake.BuiltinLint.recordExceptionsToFiles, .unreachable "only the lint command records exception files"),
  (`Lake.CacheMap.writeCacheEntries, .unreachable
    "updateFile and writeFile, its only callers, return in check-only mode before they open the file"),
  (`Lake.CacheService.downloadArtifacts.fetchUrls, .unreachable
    "downloadArtifacts rejects check-only mode before its URL request helper runs"),
  (`Lake.Check.runExternalKernel, .unreachable "only the check command runs the external kernel"),
  (`Lake.Check.runSandBoxedWithStdoutTo.pipedOutput.loop, .unreachable
    "pipedOutput copies the output of a process that spawnProc just started; check-only mode refuses the spawn"),
  (`Lake.Check.safeLakeBuild, .unreachable "only the check and comparator commands prepare sandbox builds"),
  (`Lake.Check.safeResolveDeps, .unreachable "only the check and comparator commands resolve sandbox dependencies"),
  (`Lake.Check.safeResolveWorkspace, .unreachable "only the check and comparator commands load sandbox workspaces"),
  (`Lake.Check.withRunExporter, .unreachable "only the check command prepares an export"),
  (`Lake.Check.withSafeCheckExport, .unreachable "only the check command prepares a sandbox export"),
  (`Lake.KeptChecker.writeRequests, .unreachable
    "start runs it only on a checker that it has just spawned, and check-only mode refuses the spawn"),
  (`Lake.LinkRecord.appendLines, .unreachable "flushLinkRecord rejects check-only mode before calling flushCore"),
  (`Lake.LinkRecord.flushCore, .unreachable "flushLinkRecord rejects check-only mode before its file operations"),
  (`Lake.LinkRecord.replaceWith, .unreachable "only flushCore and its appendLines helper replace a link record"),
  (`Lake.Manifest.save, .unreachable "only workspace loading and dependency updates save the manifest"),
  (`Lake.Manifest.saveEntries, .unreachable "only workspace loading and dependency updates save manifest entries"),
  (`Lake.RemoteExec.call, .unreachable "callService, its only caller, refuses check-only mode before the request"),
  (`Lake.RemoteExec.sayHello, .unreachable
    "connect and probe say hello only on a bridge that spawnBridge just started; check-only mode refuses the spawn"),
  (`Lake.Resident.PendingLog.remove, .unreachable "only the keep removes its pending file, not facet functions"),
  (`Lake.Resident.Server.reply, .unreachable
    "the server writes to a client's error stream at the end of that client's build; the check serves no client"),
  (`Lake.Resident.appendBytes, .unreachable
    "the watch, the check and the keep write the watch log and the keep's pending files, not facet functions"),
  (`Lake.Resident.appendLogLine, .unreachable
    "the client, the server protocol and the idle deadline write their logs, not facet functions"),
  (`Lake.Resident.ensurePrivateDir, .unreachable "resident admission prepares the private directory before any check"),
  (`Lake.Resident.removeLifecycleFile, .unreachable
    "only resident shutdown, a failed start and the reap of a retired slot remove a process's record, lock, exit \
    status, secret and pod entry; no facet function or check reaches it"),
  (`Lake.Resident.reply, .unreachable
    "the client copies the server's output to its own stdout and stderr; no facet function runs in the client"),
  (`Lake.Resident.request, .unreachable
    "the client reads its streams' terminal flags for its build frame; no facet function runs in the client"),
  (`Lake.Resident.startServe, .unreachable "the resident command starts the server; no facet starts one"),
  (`Lake.Resident.watchLogFile?, .unreachable
    "a build and startBackground read the watch log's path, warning on stderr, before the check sets the flag"),
  (`Lake.Resident.withPodLock, .unreachable "resident admission locks the pod registry outside the check"),
  (`Lake.Samply.run, .unreachable "only the samply command writes its profiling configuration"),
  (`Lake.Shake.run, .unreachable "only the shake command rewrites source files"),
  (`Lake.UsagePack.write, .unreachable
    "packUsageRecords runs after a compile or service run, both refused in check-only mode; acceptKept returns first"),
  (`Lake.Workspace.updateToolchain, .unreachable "only dependency updates write the toolchain file"),
  (`Lake.Workspace.withBuildLock, .unreachable
    "the build driver takes the workspace lock; the check calls facet functions directly"),
  (`Lake.busyAcquireLockFile.busyLoop, .unreachable "no Lake code calls the legacy lock-file helper"),
  (`Lake.claimTaker, .unreachable "only the cache push command takes queued claims"),
  (`Lake.copyToStream, .unreachable
    "it copies the output of a process that spawnProc has just started; check-only mode refuses the spawn"),
  (`Lake.createLeanActionWorkflow, .unreachable "only package initialization writes a CI workflow"),
  (`Lake.exitProcess, .unreachable "only the end of a build or of a command calls it, to end the process"),
  (`Lake.flush, .unreachable "only the build driver's monitor and result report flush their output stream"),
  (`Lake.importConfigFile, .unreachable "workspace loading imports configuration before the check"),
  (`Lake.init, .unreachable "only the init command creates package files"),
  (`Lake.initPkg, .unreachable "only package initialization writes a new lakefile"),
  (`Lake.lake.cache.stage, .unreachable "only the cache stage command stages outputs"),
  (`Lake.lake.cache.unstage, .unreachable "only the cache unstage command creates the destination directory"),
  (`Lake.lake.setupFile, .unreachable "only the setup-file command reads a module header from standard input"),
  (`Lake.lake.translateConfig, .unreachable "only the translate-config command writes translated configuration"),
  (`Lake.logToStream, .unreachable
    "only stream loggers (MonadLog.stream, OutStream.logger), which commands and the build driver make, call it; \
    the check's facet functions log to their job's log"),
  (`Lake.materializeGitRepo, .unreachable "workspace loading materializes dependency repositories before the check"),
  (`Lake.new, .unreachable "only the new command creates a package directory"),
  (`Lake.prepareLeanCommand.mkArgs, .unreachable "only the lean command writes a temporary module setup"),
  (`Lake.print!, .unreachable "only the build driver's monitor and result report print to the build's output stream"),
  (`Lake.pushRemoteCache, .unreachable "only the cache push command runs the pusher"),
  (`Lake.quarantineUnlessReplaced, .unreachable "only the cache push command captures an entry for quarantine"),
  (`Lake.recordDrop, .unreachable "only the cache push command records rejected queue entries"),
  (`Lake.reuseManifest, .unreachable "only dependency resolution reuses manifests and moves the packages directory"),
  (`Lake.stageAlias, .unreachable "only the cache push command stages alias mappings"),
  (`Lake.stageChunk, .unreachable "only the cache push command creates a staging chunk"),
  (`Lake.stageLine, .unreachable "only the cache push command stages queue lines"),
  (`Lake.stageMapping, .unreachable "only the cache push command stages remote mappings"),
  (`Lake.stageModule, .unreachable "only the cache push command stages module archives"),
  (`Lake.stageOutputs, .unreachable "only the cache push command stages output mappings"),
  (`Lake.withLockFile, .unreachable "no Lake code calls the legacy lock-file helper"),
  (`Lake.writeFileAtomic, .unreachable
    "no facet function calls it: the cache map's writers return in check-only mode first, and its other callers are \
    the build driver's read status, cache push, and the resident process's record writes; a record write that runs \
    beside a check (the flag is process-wide) skips createParentDirs, whose directory admission made, and the \
    removal of a temporary file whose write or rename failed"),
  (`Lake.writeFileFlushed, .unreachable
    "no facet function calls it: its callers are writeFileAtomic, whose record writes beside a check must still write \
    (see its entry), and Cache.writeUsageIndex, which returns in check-only mode first"),
]

end Lake.Resident
