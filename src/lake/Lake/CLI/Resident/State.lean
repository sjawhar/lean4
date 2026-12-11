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

/-- How the resident process treats a `builtin_initialize` value of Lake from one build to the next. -/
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

/-- Every `builtin_initialize` value of Lake, reset before each build or kept with its reason. -/
public def processState : Array (Name × StateClass) := #[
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
  (`Lake.modulePromotions, .reset),
  (`Lake.untracedServiceRecords, .reset),
  (`Lake.promotedModules, .reset),
  (`Lake.serviceInputHashes, .reset),
  (`Lake.rejectedArchives, .reset),
  (`Lake.witnessesReaped, .reset),
  (`Lake.remoteReadProbeTask, .reset),
  (`Lake.remoteInvocationId, .reset),
  (`Lake.remoteDecisionRef, .reset),
  (`Lake.remoteMismatchWarned, .reset),
  (`Lake.remoteEpochRef, counter),
  (`Lake.remoteProbeTimer, .kept "`shutdownRemote` stops the timer at the end of each build"),
  (`Lake.remoteProbeTimerSerial, counter),
  (`Lake.remoteProbeAbandonedRef, .reset),
  (`Lake.remoteLogLock, bareLock),
  (`Lake.remoteDecisionReported, .reset),
  (`Lake.nativeArtifacts, .reset),
  (`Lake.nativePromotions, .reset),
  (`Lake.lostBlobRuns, .reset),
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
  (`Lake.buildSlots, .reset),
  (`Lake.lentSlotWaits, .reset),
  (`Lake.CacheToken.cached, .reset),
  (`Lake.tmpPathCount, counter),
  (`Lake.spawnMutex, bareLock),
  (`Lake.buildLockHandle, .kept "`withBuildLock` sets it for a build and clears it when the build ends"),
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
  (`Lake.exitBuild, "ends the build alone: its code becomes the build's exit status (`BuildExit.resident`)"),
  (`Lake.exitProcess, "calls `exitBuild`; the `forceExit` path is taken only where an exit ends the process"),
  (`Lake.finalizeBuild, "`--no-build` with a build needed (3) and a service-only failure (75) call \
    `exitProcess`, which ends the build"),
  (`Lake.cli, "ends the process only with `oneShot`, which the resident process never sets"),
  (`Lake.Resident.shutdown, "the resident process's own end, between builds or before its admission")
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
  (`Lake.modulePromotions, .writerOnly "the service promotions of this build, which a key that runs makes again"),
  (`Lake.untracedServiceRecords, .writerOnly "the untraced service records of this build; no key whose result is \
    such a record is kept"),
  (`Lake.promotedModules, .neverKept #[`module.ltar] "the modules that this build promoted; `ltar` reads it, and no \
    promoted result is kept"),
  (`Lake.serviceInputHashes, .writerOnly "the service's input hashes of this build's promoted or remote modules"),
  (`Lake.rejectedArchives, .writerOnly "the archives that this build could not unpack, which its jobs do not restore"),
  (`Lake.witnessesReaped, .writerOnly "whether this build removed the quarantine's old witnesses"),
  (`Lake.remoteReadProbeTask, remoteState),
  (`Lake.remoteInvocationId, .start false "a new invocation id of each build; the reuse writes the kept records again \
    with this build's id"),
  (`Lake.remoteDecisionRef, .start false "the remote decision, which each key that runs reads again"),
  (`Lake.remoteMismatchWarned, remoteState),
  (`Lake.remoteProbeAbandonedRef, remoteState),
  (`Lake.remoteDecisionReported, remoteState),
  (`Lake.nativeArtifacts, .record `Lake.registerNativeArtifact),
  (`Lake.nativePromotions, .writerOnly "the promotions of this build's native artifacts"),
  (`Lake.lostBlobRuns, .writerOnly "the runs again of native actions whose output the service lost"),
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
  (`Lake.linkCarryState, .start false "the check of the link record of this build's tree, made before its first \
    function"),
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

end Lake.Resident
