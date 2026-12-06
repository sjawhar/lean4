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
  /-- Given the value of a new process before each build. -/
  | reset
  /-- Kept, for the reason given. -/
  | kept (why : String)

/-- How the build graph that the resident process keeps treats a module facet. -/
public inductive FacetClass where
  /-- It touches a file: it runs at each build. -/
  | check
  /-- It computes from other facets' results and the configuration alone. -/
  | derived

/-- What a difference of a field of `BuildConfig` or `Lake.Env` from the last build does. -/
public inductive FieldClass where
  /-- The load reads it: the workspace is loaded again. -/
  | load
  /-- A derived facet reads it: the kept build graph is dropped. -/
  | derived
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
  (`Lake.remoteReadProbeTask, .kept "the last probe read's task, which ends by itself; the next probe replaces it"),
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
  (`Lake.importEnvCache, .kept "the imported environments of Lean's and Lake's own modules, which do \
    not change while the process runs; the process drops any other after each load \
    (`forgetWorkspaceImportEnvs`)"),
  (`Lake.graphHook, .kept "set once, at the process's start: each build begins its own part of the \
    kept build graph from it (`Lake.Resident.Graph`)"),
  (`Lake.buildSlots, .reset),
  (`Lake.lentSlotWaits, .reset),
  (`Lake.CacheToken.cached, .reset),
  (`Lake.tmpPathCount, counter),
  (`Lake.spawnMutex, bareLock),
  (`Lake.buildLockHandle, .kept "`withBuildLock` sets it for a build and clears it when the build ends"),
  (`Lake.buildExit, .reset),
  (`Lake.lendingWorkers, .reset),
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

/-- Each caller of `spawnProc`, `outputProc` or `runProc`, with where its child's output goes in a resident build. -/
public def spawnSites : Array (Name × String) := #[
  (`Lake.outputProc, "captured by the caller"),
  (`Lake.runProc, "captured by the caller"),
  (`Lake.outputLending, "captured by the caller"),
  (`Lake.rawProc, "captured by the caller"),
  (`Lake.captureProc?, "captured by the caller"),
  (`Lake.testProc, "null"),
  (`Lake.runForwarded, "piped, and written to the calling thread's streams: the client's in a resident build"),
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

/-- Each module facet of `Module.initFacetConfigs`, by its facet name. -/
public def facetClass : Array (Name × FacetClass) := #[
  (`module.input, .check),
  (`module.lean, .derived),
  (`module.header, .derived),
  (`module.imports, .derived),
  (`module.transImports, .derived),
  (`module.precompileImports, .derived),
  (`module.importInfo, .derived),
  (`module.presetup, .derived),
  (`module.setup, .derived),
  (`module.depTrace, .derived),
  (`module.depHash, .derived),
  (`module.deps, .derived),
  (`module.leanArts, .derived),
  (`module.elabArts, .check),
  (`module.irArts, .check),
  (`module.importArts, .derived),
  (`module.importAllArts, .derived),
  (`module.exportInfo, .derived),
  (`module.metaExportInfo, .derived),
  (`module.ltar, .check),
  (`module.olean, .derived),
  (`module.olean.server, .derived),
  (`module.olean.private, .derived),
  (`module.ilean, .derived),
  (`module.ir.sig, .derived),
  (`module.ir, .derived),
  (`module.c, .derived),
  (`module.bc, .derived),
  (`module.c.o, .check),
  (`module.c.o.export, .check),
  (`module.c.o.noexport, .check),
  (`module.bc.o, .check),
  (`module.o, .check),
  (`module.o.export, .check),
  (`module.o.noexport, .check),
  (`module.linkInfoExport, .derived),
  (`module.linkInfoNoExport, .derived),
  (`module.dynlib, .check)
]

/-- Each field of `Lake.BuildConfig`, with its parent `LogConfig`'s. The kept build graph compares the
`derived` fields (`derivedView` in `Lake.CLI.Resident.Graph`), which must name the same fields. -/
public def buildConfigFields : Array (Name × FieldClass) := #[
  (`failLv, .buildOnly),
  (`outLv, .buildOnly),
  (`ansiMode, .buildOnly),
  (`out, .buildOnly),
  (`oldMode, .derived),
  (`trustHash, .derived),
  (`noBuild, .buildOnly),
  (`failFast, .buildOnly),
  (`verbosity, .buildOnly),
  (`showSuccess, .buildOnly),
  (`outputsFile?, .buildOnly),
  (`outputsIdx, .buildOnly),
  (`leanOptOverrides, .derived),
  (`macosxDeploymentTarget?, .derived),
  (`forgetContext, .buildOnly),
  (`cancelTk?, .buildOnly)
]

/--
Each field of `Lake.Env`. The resident process compares the `load` fields (`envLoadView` in
`Lake.CLI.Resident.Server`), and the kept build graph the `derived` fields (`derivedView` in
`Lake.CLI.Resident.Graph`), which must name the same fields.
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
  (`usageCutoff, .derived),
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

end Lake.Resident
