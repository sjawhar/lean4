/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lake.Build.Index
public import Lake.Build.Run
import all Lake.Build.Run
public import Lake.Config.Workspace
public import Lake.CLI.Resident.Watch
public import Lake.CLI.Resident.Dir
import Lake.Build.Job.Register
public import Lake.Build.RemoteExec
import all Lake.Build.RemoteExec
public import Lake.Build.RemoteStats
import Lake.Build.Module
public import Lake.Build.CcIdentity
import Lake.Build.ModuleTimes
import Lake.Build.StampStore
import Lake.Build.Infos
import Lake.Build.Facets
import Lake.Config.ExternLib
import Lake.Config.LeanExe
import Lake.Config.LeanLib
import Lake.Config.Module
import Lake.Util.IO
import Lean.Data.Json
public import Lean.Data.PersistentHashSet
import Std.Data.HashMap
import Std.Data.HashSet
public import Std.Sync.Mutex
import Init.Data.Array.QSort
import Init.Data.String.Legacy
import Init.While

/-! # The kept results of the resident process

With the watch on, the process keeps the store of its last build (the kept results) and, beside it, what Lake already
holds at the build's end, each tied to its key by the key on top of the fetch's call stack: each job that
`withRegisterJob` registered, each `LAKE_REMOTE_EXEC_LOG` line, `remoteStats` change and native artifact of a key's
job, each module's source identity as Lake's stat gave it, the files whose link counts are above Lake's own, and the
keys whose outputs have no service record only because the build did not use the service. It records no fetch and no
file that a job checks.

- **The keep** (`Reuse.endBuild`, after the `exit` frame, on the freeing task): fills the rows and records of the units
  this build ran, then publishes the kept store, edges, classes and candidate identities together. Before the watch is
  on, an arriving build stops the keep without publishing any partial state.
- **The background check** (`Reuse.check`, after `Watch.runWalk` publishes): runs each candidate key's function in its
  own check-only context, serves fetches from the kept store, compares its trace or result and the candidate file
  identities, and removes each changed unit with all units above it. A build stops it before changing the environment.
- **The start of a build** (`Reuse.begin`): the drain, the watch's roots, the identity of each package's stamp files as
  the build read them, a fallback (`first`, `reload`, `setup`, `checking`, `overflow`, `unplaced`, `gap`, `options`) that drops the kept
  results; else the `lstat` of each kept module's source, each kept module of a package whose stamp file something
  other than this process wrote, the `modules` key of each library of the glob fallback, the seeds, the dirty units by
  the stored edges, and the store as the kept store less the keys of the dirty units.
- **At the first store hit of a clean key** (`storeHook`): a drain, which takes out of the store the keys that the build
  has not reached of each unit that it names and of each unit above it, then the registration walk: from that key,
  through the filled-in rows, each kept key that it reaches for the first time in the build gets its kept registered
  jobs put back into the build's `registeredJobs` and its records written again.
-/

open System Lean

namespace Lake.Resident

/-! ## The table (`keepRows`)

One row for each built-in facet of a module, a library, a package, an executable, an extern library, an input file and
an input directory (`Module.initFacetConfigs`, `Build/Module.lean`, and the others). A row says whether Lake memoizes
the facet, whether its function registers a job, the records its jobs write, whether the process never keeps its keys
(with the reason), whether it is a module's link key, and the declarations that the facet's function names, which
`residentInventory` holds to Lake's code (`names`). The keys that its function fetches, in Lake's order and with Lake's
own branch conditions, are `fillRow`'s, which fills a row in from the configuration and the results in a store.
-/

public inductive KeepComparison where
  | trace
  | result (fn : Name)

/-- One row of the table. -/
public structure KeepRow where
  facet : Name
  memoize : Bool := true
  compare : KeepComparison := .trace
  registers : Bool := false
  records : Array String := #[]
  /-- The reason the process never keeps the facet's keys, if it never does. -/
  never? : Option String := none
  /-- A module's link key (`linkInfoExport`, `linkInfoNoExport`, `dynlib`): a unit of its own, not one of its module's
  unit. -/
  link : Bool := false
  /-- The declarations that the facet's function uses, through the Lake definitions it calls, to fetch, to read the
  configuration and to register a job. -/
  names : Array Name := #[]

/-- The table, one row for each built-in facet. -/
public def keepRows : Array KeepRow := #[
  -- Module facets (`Build/Module.lean`, `Build/Infos.lean`, `Build/Facets.lean`)
  {facet := Module.inputFacet, records := #["sourceIdentity"],
   names := #[`Lake.LeanLibConfig.globs, `Lake.LeanLibConfig.roots, `Lake.LeanLibConfig.srcDir,
   `Lake.Package.defaultTargets, `Lake.PackageConfig.buildArchive, `Lake.PackageConfig.buildDir,
   `Lake.PackageConfig.lintDriver, `Lake.PackageConfig.srcDir, `Lake.PackageConfig.testDriver]},
  {facet := Module.leanFacet,
   names := #[`Lake.Module.input]},
  {facet := Module.headerFacet,
   names := #[`Lake.Module.input]},
  {facet := Module.importsFacet,
   names := #[`Lake.Module.input]},
  {facet := Module.transImportsFacet, compare := .result `Lake.Resident.compareModules,
   names := #[`Lake.LeanLibConfig.srcDir, `Lake.Module.imports, `Lake.Module.transImports, `Lake.PackageConfig.srcDir]},
  {facet := Module.precompileImportsFacet, compare := .result `Lake.Resident.compareModules,
   names := #[`Lake.LeanLibConfig.precompileLibrary, `Lake.LeanLibConfig.precompileModules, `Lake.LeanLibConfig.srcDir,
   `Lake.Module.imports, `Lake.Module.precompileImports, `Lake.PackageConfig.precompileModules,
   `Lake.PackageConfig.srcDir]},
  {facet := Module.importInfoFacet, compare := .result `Lake.Resident.compareImportInfo,
   names := #[`Lake.LeanConfig.allowNonModules, `Lake.LeanConfig.requiresModuleSystem, `Lake.LeanLib.extraDep,
   `Lake.LeanLibConfig.globs, `Lake.LeanLibConfig.roots, `Lake.LeanLibConfig.srcDir, `Lake.Module.header,
   `Lake.Module.metaExportInfo, `Lake.Package.defaultTargets, `Lake.PackageConfig.buildArchive,
   `Lake.PackageConfig.lintDriver, `Lake.PackageConfig.srcDir, `Lake.PackageConfig.testDriver,
   `Lake.PackageConfig.version]},
  {facet := Module.presetupFacet,
   names := #[`Lake.ExternLib.dynlib, `Lake.LeanConfig.buildType, `Lake.LeanConfig.leanOptions,
   `Lake.LeanConfig.moreLeanArgs, `Lake.LeanConfig.platformIndependent, `Lake.LeanConfig.precompileImports,
   `Lake.LeanLib.extraDep, `Lake.LeanLib.shared, `Lake.LeanLibConfig.precompileLibrary,
   `Lake.LeanLibConfig.precompileModules, `Lake.Module.dynlib, `Lake.Module.dynlibs, `Lake.Module.importInfo,
   `Lake.Module.input, `Lake.Module.plugins, `Lake.Module.precompileImports, `Lake.Module.transImports,
   `Lake.ModuleLibJobs.dynlibs, `Lake.ModuleLibJobs.externLibs, `Lake.ModuleLibJobs.plugins,
   `Lake.Package.defaultTargets, `Lake.Package.externLibs, `Lake.PackageConfig.bootstrap,
   `Lake.PackageConfig.buildArchive, `Lake.PackageConfig.lintDriver, `Lake.PackageConfig.precompileModules,
   `Lake.PackageConfig.testDriver, `Lake.Target.fetchIn]},
  {facet := Module.setupFacet, registers := true,
   never? := some "reads a snapshot of the build store and the usage facts (Build/Module.lean)",
   names := #[`Lake.LeanLibConfig.globs, `Lake.LeanLibConfig.roots, `Lake.Module.input, `Lake.Module.metaExportInfo,
   `Lake.Module.presetup, `Lake.ModulePreSetup.dynlibs, `Lake.ModulePreSetup.plugins, `Lake.Package.defaultTargets,
   `Lake.PackageConfig.bootstrap, `Lake.PackageConfig.buildArchive, `Lake.PackageConfig.lintDriver,
   `Lake.PackageConfig.testDriver, `Lake.withRegisterJob]},
  {facet := Module.depTraceFacet,
   names := #[`Lake.Module.presetup]},
  {facet := Module.depHashFacet,
   names := #[`Lake.Module.presetup]},
  {facet := Module.depsFacet,
   names := #[`Lake.Module.presetup]},
  {facet := Module.leanArtsFacet, memoize := false,
   names := #[`Lake.Module.irArts]},
  {facet := Module.elabArtsFacet, registers := true, records := #["remoteLine", "remoteStats", "moduleTimes"],
   names := #[`Lake.ExternLib.dynlib, `Lake.LeanConfig.buildType, `Lake.LeanConfig.moreLeanArgs,
   `Lake.LeanConfig.platformIndependent, `Lake.LeanConfig.precompileImports, `Lake.LeanConfig.weakLeanArgs,
   `Lake.LeanLib.shared, `Lake.LeanLibConfig.globs, `Lake.LeanLibConfig.precompileLibrary,
   `Lake.LeanLibConfig.precompileModules, `Lake.LeanLibConfig.roots, `Lake.Module.dynlib, `Lake.Module.dynlibs,
   `Lake.Module.elabArts, `Lake.Module.input, `Lake.Module.metaExportInfo, `Lake.Module.plugins,
   `Lake.Module.precompileImports, `Lake.Module.presetup, `Lake.Module.transImports, `Lake.ModuleLibJobs.dynlibs,
   `Lake.ModuleLibJobs.externLibs, `Lake.ModuleLibJobs.plugins, `Lake.ModulePreSetup.dynlibs,
   `Lake.ModulePreSetup.plugins, `Lake.Package.defaultTargets, `Lake.Package.externLibs, `Lake.PackageConfig.bootstrap,
   `Lake.PackageConfig.buildArchive, `Lake.PackageConfig.buildDir, `Lake.PackageConfig.enableArtifactCache?,
   `Lake.PackageConfig.irDir, `Lake.PackageConfig.leanLibDir, `Lake.PackageConfig.lintDriver,
   `Lake.PackageConfig.precompileModules, `Lake.PackageConfig.restoreAllArtifacts?, `Lake.PackageConfig.testDriver,
   `Lake.Target.fetchIn, `Lake.withRegisterJob]},
  {facet := Module.irArtsFacet, registers := true,
   names := #[`Lake.LeanConfig.platformIndependent, `Lake.LeanLibConfig.globs, `Lake.LeanLibConfig.roots,
   `Lake.Module.elabArts, `Lake.Module.input, `Lake.Module.metaExportInfo, `Lake.Module.presetup,
   `Lake.ModulePreSetup.dynlibs, `Lake.ModulePreSetup.plugins, `Lake.Package.defaultTargets,
   `Lake.PackageConfig.bootstrap, `Lake.PackageConfig.buildArchive, `Lake.PackageConfig.buildDir,
   `Lake.PackageConfig.enableArtifactCache?, `Lake.PackageConfig.irDir, `Lake.PackageConfig.leanLibDir,
   `Lake.PackageConfig.lintDriver, `Lake.PackageConfig.restoreAllArtifacts?, `Lake.PackageConfig.testDriver,
   `Lake.withRegisterJob]},
  {facet := Module.importArtsFacet,
   names := #[`Lake.Module.exportInfo]},
  {facet := Module.importAllArtsFacet,
   names := #[`Lake.Module.metaExportInfo]},
  {facet := Module.exportInfoFacet,
   names := #[`Lake.Module.elabArts, `Lake.Module.importInfo, `Lake.Module.input]},
  {facet := Module.metaExportInfoFacet,
   names := #[`Lake.Module.exportInfo, `Lake.Module.importInfo, `Lake.Module.irArts]},
  {facet := Module.ltarFacet, registers := true,
   never? := some "reads the build's promoted modules (`ModuleBuildState.promoted`, Build/Module.lean)",
   names := #[`Lake.Module.irArts, `Lake.Package.defaultTargets, `Lake.PackageConfig.buildArchive,
   `Lake.PackageConfig.buildDir, `Lake.PackageConfig.enableArtifactCache?, `Lake.PackageConfig.irDir,
   `Lake.PackageConfig.leanLibDir, `Lake.PackageConfig.lintDriver, `Lake.PackageConfig.restoreAllArtifacts?,
   `Lake.PackageConfig.testDriver, `Lake.withRegisterJob]},
  {facet := Module.oleanFacet,
   names := #[`Lake.Module.elabArts]},
  {facet := Module.oleanServerFacet,
   names := #[`Lake.Module.elabArts]},
  {facet := Module.oleanPrivateFacet,
   names := #[`Lake.Module.elabArts]},
  {facet := Module.ileanFacet,
   names := #[`Lake.Module.elabArts]},
  {facet := Module.irSigFacet,
   names := #[`Lake.Module.irArts]},
  {facet := Module.irFacet,
   names := #[`Lake.Module.irArts]},
  {facet := Module.cFacet,
   names := #[`Lake.Module.irArts]},
  {facet := Module.bcFacet,
   names := #[`Lake.Module.irArts]},
  {facet := Module.coFacet, memoize := false,
   names := #[`Lake.Module.coExport, `Lake.Module.coNoExport]},
  {facet := Module.coExportFacet, registers := true, records := #["remoteLine", "remoteStats", "nativeArtifact"],
   names := #[`Lake.LeanConfig.buildType, `Lake.LeanConfig.moreLeancArgs, `Lake.LeanConfig.weakLeancArgs,
   `Lake.Module.c, `Lake.Package.defaultTargets, `Lake.PackageConfig.bootstrap, `Lake.PackageConfig.buildArchive,
   `Lake.PackageConfig.buildDir, `Lake.PackageConfig.enableArtifactCache?, `Lake.PackageConfig.irDir,
   `Lake.PackageConfig.lintDriver, `Lake.PackageConfig.restoreAllArtifacts?, `Lake.PackageConfig.testDriver,
   `Lake.withRegisterJob]},
  {facet := Module.coNoExportFacet, registers := true, records := #["remoteLine", "remoteStats", "nativeArtifact"],
   names := #[`Lake.LeanConfig.buildType, `Lake.LeanConfig.moreLeancArgs, `Lake.LeanConfig.weakLeancArgs,
   `Lake.Module.c, `Lake.Package.defaultTargets, `Lake.PackageConfig.bootstrap, `Lake.PackageConfig.buildArchive,
   `Lake.PackageConfig.buildDir, `Lake.PackageConfig.enableArtifactCache?, `Lake.PackageConfig.irDir,
   `Lake.PackageConfig.lintDriver, `Lake.PackageConfig.restoreAllArtifacts?, `Lake.PackageConfig.testDriver,
   `Lake.withRegisterJob]},
  {facet := Module.bcoFacet, registers := true,
   names := #[`Lake.LeanConfig.buildType, `Lake.LeanConfig.moreLeancArgs, `Lake.LeanConfig.weakLeancArgs,
   `Lake.Module.bc, `Lake.Package.defaultTargets, `Lake.PackageConfig.buildArchive, `Lake.PackageConfig.buildDir,
   `Lake.PackageConfig.enableArtifactCache?, `Lake.PackageConfig.irDir, `Lake.PackageConfig.lintDriver,
   `Lake.PackageConfig.restoreAllArtifacts?, `Lake.PackageConfig.testDriver, `Lake.withRegisterJob]},
  {facet := Module.oFacet, memoize := false,
   names := #[`Lake.LeanConfig.backend, `Lake.Module.bco, `Lake.Module.co]},
  {facet := Module.oExportFacet, memoize := false,
   names := #[`Lake.LeanConfig.backend, `Lake.Module.bco, `Lake.Module.coExport]},
  {facet := Module.oNoExportFacet, memoize := false,
   names := #[`Lake.LeanConfig.backend, `Lake.Module.coNoExport]},
  {facet := Module.linkInfoExportFacet, link := true, compare := .result `Lake.Resident.compareLinkInfo,
   names := #[`Lake.ExternLib.static, `Lake.LeanConfig.moreLinkArgs, `Lake.LeanConfig.weakLinkArgs,
   `Lake.LeanLib.moreLinkLibs, `Lake.LeanLib.moreLinkObjs, `Lake.LeanLibConfig.nativeFacets, `Lake.Module.transImports,
   `Lake.ModuleFacet.fetch, `Lake.Package.externLibs, `Lake.Package.transDeps, `Lake.Target.fetchIn]},
  {facet := Module.linkInfoNoExportFacet, link := true, compare := .result `Lake.Resident.compareLinkInfo,
   names := #[`Lake.ExternLib.static, `Lake.LeanConfig.moreLinkArgs, `Lake.LeanConfig.weakLinkArgs,
   `Lake.LeanLib.moreLinkLibs, `Lake.LeanLib.moreLinkObjs, `Lake.LeanLibConfig.nativeFacets, `Lake.Module.transImports,
   `Lake.ModuleFacet.fetch, `Lake.Package.externLibs, `Lake.Package.transDeps, `Lake.Target.fetchIn]},
  {facet := Module.dynlibFacet, registers := true, link := true,
   records := #["remoteLine", "remoteStats", "nativeArtifact"],
   names := #[`Lake.ExternLib.dynlib, `Lake.LeanConfig.moreLinkArgs, `Lake.LeanConfig.weakLinkArgs,
   `Lake.LeanLib.moreLinkLibs, `Lake.LeanLib.shared, `Lake.LeanLibConfig.nativeFacets,
   `Lake.LeanLibConfig.precompileLibrary, `Lake.LeanLibConfig.precompileModules, `Lake.Module.dynlib,
   `Lake.Module.imports, `Lake.ModuleFacet.fetch, `Lake.Package.defaultTargets, `Lake.Package.externLibs,
   `Lake.PackageConfig.bootstrap, `Lake.PackageConfig.buildArchive, `Lake.PackageConfig.buildDir,
   `Lake.PackageConfig.enableArtifactCache?, `Lake.PackageConfig.leanLibDir, `Lake.PackageConfig.lintDriver,
   `Lake.PackageConfig.precompileModules, `Lake.PackageConfig.restoreAllArtifacts?, `Lake.PackageConfig.testDriver,
   `Lake.Target.fetchIn, `Lake.withRegisterJob]},
  -- Library facets (`Build/Library.lean`)
  {facet := LeanLib.defaultFacet, compare := .result `Lake.Resident.compareUnit,
   names := #[`Lake.LeanLib.defaultFacets, `Lake.LeanLib.facetCore]},
  {facet := LeanLib.modulesFacet, compare := .result `Lake.Resident.compareModules,
   names := #[`Lake.LeanLib.extraDep, `Lake.LeanLibConfig.globs, `Lake.LeanLibConfig.srcDir, `Lake.Module.imports,
   `Lake.PackageConfig.srcDir]},
  {facet := LeanLib.elabArtsFacet, compare := .result `Lake.Resident.compareUnit,
   names := #[`Lake.LeanLib.modules, `Lake.Module.elabArts]},
  {facet := LeanLib.irArtsFacet, compare := .result `Lake.Resident.compareUnit,
   names := #[`Lake.LeanLib.modules, `Lake.Module.irArts]},
  {facet := LeanLib.leanArtsFacet, memoize := false,
   names := #[`Lake.LeanLib.irArts]},
  {facet := LeanLib.staticFacet, registers := true,
   names := #[`Lake.LeanLib.modules, `Lake.LeanLib.moreLinkObjs, `Lake.LeanLibConfig.libName,
   `Lake.LeanLibConfig.libPrefixOnWindows, `Lake.LeanLibConfig.nativeFacets, `Lake.ModuleFacet.fetch,
   `Lake.Package.defaultTargets, `Lake.PackageConfig.bootstrap, `Lake.PackageConfig.buildArchive,
   `Lake.PackageConfig.buildDir, `Lake.PackageConfig.enableArtifactCache?, `Lake.PackageConfig.libPrefixOnWindows,
   `Lake.PackageConfig.lintDriver, `Lake.PackageConfig.nativeLibDir, `Lake.PackageConfig.restoreAllArtifacts?,
   `Lake.PackageConfig.testDriver, `Lake.Target.fetchIn, `Lake.withRegisterJob]},
  {facet := LeanLib.staticExportFacet, registers := true,
   names := #[`Lake.LeanLib.modules, `Lake.LeanLib.moreLinkObjs, `Lake.LeanLibConfig.libName,
   `Lake.LeanLibConfig.libPrefixOnWindows, `Lake.LeanLibConfig.nativeFacets, `Lake.ModuleFacet.fetch,
   `Lake.Package.defaultTargets, `Lake.PackageConfig.bootstrap, `Lake.PackageConfig.buildArchive,
   `Lake.PackageConfig.buildDir, `Lake.PackageConfig.enableArtifactCache?, `Lake.PackageConfig.libPrefixOnWindows,
   `Lake.PackageConfig.lintDriver, `Lake.PackageConfig.nativeLibDir, `Lake.PackageConfig.restoreAllArtifacts?,
   `Lake.PackageConfig.testDriver, `Lake.Target.fetchIn, `Lake.withRegisterJob]},
  {facet := LeanLib.sharedFacet, registers := true, records := #["remoteLine", "remoteStats", "nativeArtifact"],
   names := #[`Lake.ExternLib.dynlib, `Lake.LeanConfig.moreLinkArgs, `Lake.LeanConfig.weakLinkArgs,
   `Lake.LeanLib.modules, `Lake.LeanLib.moreLinkLibs, `Lake.LeanLib.moreLinkObjs, `Lake.LeanLib.shared,
   `Lake.LeanLibConfig.libName, `Lake.LeanLibConfig.libPrefixOnWindows, `Lake.LeanLibConfig.nativeFacets,
   `Lake.LeanLibConfig.roots, `Lake.Module.transImports, `Lake.ModuleFacet.fetch, `Lake.Package.defaultTargets,
   `Lake.Package.externLibs, `Lake.PackageConfig.bootstrap, `Lake.PackageConfig.buildArchive,
   `Lake.PackageConfig.buildDir, `Lake.PackageConfig.enableArtifactCache?, `Lake.PackageConfig.leanLibDir,
   `Lake.PackageConfig.libPrefixOnWindows, `Lake.PackageConfig.lintDriver, `Lake.PackageConfig.nativeLibDir,
   `Lake.PackageConfig.restoreAllArtifacts?, `Lake.PackageConfig.testDriver, `Lake.Target.fetchIn,
   `Lake.withRegisterJob]},
  {facet := LeanLib.extraDepFacet, compare := .result `Lake.Resident.compareUnit,
   names := #[`Lake.LeanLib.extraDepTargets, `Lake.LeanLibConfig.needs, `Lake.Package.extraDep,
   `Lake.Package.fetchTargetJob, `Lake.PartialBuildKey.fetchIn]},
  -- Package facets (`Build/Package.lean`)
  {facet := Package.depsFacet, compare := .result `Lake.Resident.comparePackages},
  {facet := Package.transDepsFacet, compare := .result `Lake.Resident.comparePackages,
   names := #[`Lake.Package.transDeps]},
  {facet := Package.defaultModulesFacet, compare := .result `Lake.Resident.compareModules,
   names := #[`Lake.LeanExeConfig.exeName, `Lake.LeanExeConfig.extraDepTargets, `Lake.LeanExeConfig.nativeFacets,
   `Lake.LeanExeConfig.needs, `Lake.LeanExeConfig.root, `Lake.LeanExeConfig.srcDir, `Lake.LeanLib.modules,
   `Lake.Module.transImports, `Lake.Package.defaultTargets]},
  {facet := Package.extraDepFacet, registers := true, compare := .result `Lake.Resident.compareUnit,
   names := #[`Lake.Package.defaultTargets, `Lake.Package.extraDepTargets, `Lake.Package.fetchTargetJob,
   `Lake.Package.optBuildCache, `Lake.PackageConfig.buildArchive, `Lake.PackageConfig.buildDir,
   `Lake.PackageConfig.lintDriver, `Lake.PackageConfig.preferReleaseBuild, `Lake.PackageConfig.testDriver,
   `Lake.withRegisterJob]},
  {facet := Package.optBuildCacheFacet, never? := some "a package's build cache (Build/Package.lean)",
   names := #[`Lake.Package.optGitHubRelease, `Lake.Package.optReservoirBarrel,
   `Lake.PackageConfig.preferReleaseBuild]},
  {facet := Package.buildCacheFacet, registers := true, never? := some "a package's build cache (Build/Package.lean)"},
  {facet := Package.optReservoirBarrelFacet, registers := true,
   never? := some "a package's build cache (Build/Package.lean)",
   names := #[`Lake.Package.defaultTargets, `Lake.PackageConfig.buildArchive, `Lake.PackageConfig.lintDriver,
   `Lake.PackageConfig.testDriver]},
  {facet := Package.reservoirBarrelFacet, registers := true,
   never? := some "a package's build cache (Build/Package.lean)"},
  {facet := Package.optGitHubReleaseFacet, registers := true,
   never? := some "a package's build cache (Build/Package.lean)",
   names := #[`Lake.PackageConfig.releaseRepo]},
  {facet := Package.gitHubReleaseFacet, registers := true,
   never? := some "a package's build cache (Build/Package.lean)"},
  -- Executable facets (`Build/Executable.lean`)
  {facet := LeanExe.defaultFacet, memoize := false,
   names := #[`Lake.LeanExe.exe]},
  {facet := LeanExe.exeFacet, registers := true,
   names := #[`Lake.LeanExeConfig.exeName, `Lake.LeanExeConfig.extraDepTargets, `Lake.LeanExeConfig.nativeFacets,
   `Lake.LeanExeConfig.needs, `Lake.LeanExeConfig.root, `Lake.LeanExeConfig.srcDir,
   `Lake.LeanExeConfig.supportInterpreter, `Lake.Module.linkInfoExport, `Lake.Module.linkInfoNoExport,
   `Lake.Package.defaultTargets, `Lake.PackageConfig.binDir, `Lake.PackageConfig.buildArchive,
   `Lake.PackageConfig.buildDir, `Lake.PackageConfig.enableArtifactCache?, `Lake.PackageConfig.lintDriver,
   `Lake.PackageConfig.restoreAllArtifacts?, `Lake.PackageConfig.testDriver, `Lake.withRegisterJob]},
  -- Extern library facets (`Build/ExternLib.lean`): functions of the lakefile
  {facet := ExternLib.defaultFacet, memoize := false, never? := some "an extern library (Build/ExternLib.lean)",
   names := #[`Lake.ExternLib.static]},
  {facet := ExternLib.staticFacet, registers := true, never? := some "an extern library (Build/ExternLib.lean)",
   names := #[`Lake.ExternLibConfig.getPath, `Lake.withRegisterJob]},
  {facet := ExternLib.sharedFacet, registers := true, never? := some "an extern library (Build/ExternLib.lean)",
   names := #[`Lake.ExternLib.static, `Lake.LeanConfig.moreLinkArgs, `Lake.Package.defaultTargets,
   `Lake.PackageConfig.buildArchive, `Lake.PackageConfig.lintDriver, `Lake.PackageConfig.testDriver,
   `Lake.withRegisterJob]},
  {facet := ExternLib.dynlibFacet, registers := true, never? := some "an extern library (Build/ExternLib.lean)",
   names := #[`Lake.ExternLib.shared, `Lake.withRegisterJob]},
  -- Input files and directories (`Build/InputFile.lean`): their files are inputs of the lakefile
  {facet := InputFile.defaultFacet, registers := true, never? := some "an input file (Build/InputFile.lean)",
   names := #[`Lake.InputFileConfig.path, `Lake.InputFileConfig.text, `Lake.withRegisterJob]},
  {facet := InputDir.defaultFacet, registers := true, never? := some "an input directory (Build/InputFile.lean)",
   names := #[`Lake.InputDirConfig.filter, `Lake.InputDirConfig.path, `Lake.InputDirConfig.text, `Lake.withRegisterJob]}
]

/-- The rows by facet. -/
def rowMap : Std.HashMap Name KeepRow :=
  keepRows.foldl (fun m r => m.insert r.facet r) {}

/-- The module facets of the table. -/
def moduleRows : Array KeepRow :=
  keepRows.filter (·.facet.getRoot == Module.facetKind)

/-- The row of a key's facet, if it is a facet of the table. -/
@[inline] def rowOf? : BuildKey → Option KeepRow
  | .facet _ f => rowMap[f]?
  | _ => none

/--
Why the process never keeps a key whose row is `row?`, if it never does: a key of a function of the lakefile (a custom
target, or a facet with no row, as a lakefile's own facet), or a row's `never?`.
-/
@[inline] def neverKeptRow? (row? : Option KeepRow) : Option String :=
  match row? with
  | some r => r.never?
  | none => some "a function of the lakefile (a custom target or facet, DSL/Targets.lean)"

def neverKept? (key : BuildKey) : Option String :=
  neverKeptRow? (rowOf? key)

/-- The unit of a key whose row is `row?` (`rowOf?`). -/
@[inline] def unitKeyRow (key : BuildKey) (row? : Option KeepRow) : BuildKey :=
  match key with
  | .facet t@(.packageModule ..) _ => if row?.any (·.link) then key else t
  | k => k

/-- The unit of a key, whose keys are decided together: a module's key for each of its facets but its link keys, which
read the same source and outputs, else the key itself. -/
@[inline] def unitKey (key : BuildKey) : BuildKey :=
  unitKeyRow key (rowOf? key)

@[inline] def mkey (m : Module) (f : Name) : BuildKey := .facet m.key f
@[inline] def lkey (l : LeanLib) (f : Name) : BuildKey := .facet l.key f
@[inline] def pkey (p : Package) (f : Name) : BuildKey := .facet p.key f

/-- The result of `info`'s job in `snap`, where it finished `.ok`. -/
@[inline] def resultIn? (snap : BuildStore) (info : BuildInfo) [FamilyOut BuildData info.key α] :
    BaseIO (Option α) := do
  let some job := snap.getInfo? info | return none
  unless ← IO.hasFinished job.task do return none
  match job.task.get with
  | .ok a _ => return some a
  | .error .. => return none

/-- Whether `snap` holds the key `key`. -/
@[inline] def held (snap : BuildStore) (key : BuildKey) : Bool :=
  (snap.get? key).isSome

/-- The keys that a row's function fetches, filled in, and whether it fetches a target of the lakefile (`needs`,
`extraDepTargets`, `dynlibs`, `plugins`, `moreLinkObjs`, `moreLinkLibs`), which the process never keeps. -/
structure Fill where
  keys : Array BuildKey := #[]
  lakefile : Bool := false
  deriving Inhabited

@[inline] def Fill.push (x : Fill) (k : BuildKey) : Fill := {x with keys := x.keys.push k}
@[inline] def Fill.append (x : Fill) (ks : Array BuildKey) : Fill := {x with keys := x.keys ++ ks}
@[inline] def Fill.lake (x : Fill) (b : Bool) : Fill := {x with lakefile := x.lakefile || b}

/-- The build-cache branch that the row of a dependency's `extraDep` reads, which decides the units it reaches, with
whether it is its key's own run's: where `snap` holds no result of that key, taken (not its run's); else the branch
that the key's own run took (`branches`). None for the root package, whose `extraDep` fetches no build cache. -/
def cacheBranch? (branches : PersistentHashMap BuildKey Bool) (snap : BuildStore) (pkg : Package) :
    Option (Bool × Bool) :=
  if pkg.isRoot then none else
  let key := pkey pkg Package.extraDepFacet
  if !held snap key then some (true, false)
  else some ((branches.find? key).getD (held snap (pkey pkg Package.optBuildCacheFacet)), true)

/-- What a keep looks up in the workspace once for all its fills: the module of each module's unit (`resolve`), and
the modules of each name that a header imports (`Workspace.findModules`). A unit or a name that it does not hold is
looked up in the workspace, so a row filled with it is the row filled without it. -/
structure ModIndex where
  units : Std.HashMap BuildKey Module := {}
  byName : Std.HashMap Name (Array Module) := {}

@[inline] def ModIndex.findModules (idx : ModIndex) (ws : Workspace) (n : Name) : Array Module :=
  match idx.byName[n]? with
  | some ms => ms
  | none => ws.findModules n

/-- `Module.fetchImportLibs` (`Build/Module.lean`): an import of the module's own library loads its `dynlib` where its
modules are precompiled, an import of another library its library's `shared` where imports are precompiled or that
library precompiles, each library once. -/
def importLibKeys (mod : Module) (imps : Array Module) (precompileModules precompileImports : Bool) :
    Array BuildKey := Id.run do
  let mut libs : NameSet := {}
  let mut keys : Array BuildKey := #[]
  for imp in imps do
    if libs.contains imp.lib.name then continue
    if mod.lib.name == imp.lib.name then
      if precompileModules then keys := keys.push (mkey imp Module.dynlibFacet)
    else if precompileImports || imp.lib.shouldPrecompile then
      keys := keys.push (lkey imp.lib LeanLib.sharedFacet)
      libs := libs.insert imp.lib.name
  return keys

/-- The keys of a module's native facets (`LeanLibConfig.nativeFacets`). -/
@[inline] def nativeKeys (mod : Module) (shouldExport : Bool) : Array BuildKey :=
  (mod.nativeFacets shouldExport).map fun f => mkey mod f.name

/-! A module's own results, as its rows read them where the store does not hold them: a module's unit's rows are filled
in from the configuration and the module's kept `imports`. -/

/-- A module's `imports` in `snap`: its result, else that of its kept `input`; none where `snap` holds neither. -/
def importsIn? (snap : BuildStore) (mod : Module) : BaseIO (Option (Array Module)) := do
  if let some imps ← resultIn? snap mod.imports then return some imps
  let some input ← resultIn? snap mod.input | return none
  return some (input.imports.foldl (init := OrdModuleSet.empty) fun s imp =>
    match imp.module? with | some m => s.insert m | none => s).toArray

/-- A module's `header` in `snap`: its result, else that of its kept `input`. -/
def headerIn? (snap : BuildStore) (mod : Module) : BaseIO (Option ModuleHeader) := do
  if let some h ← resultIn? snap mod.header then return some h
  return (← resultIn? snap mod.input).map (·.header)

/-- `transImportsIn`'s walk, with the results found so far, the modules whose results it read, the modules whose
results it is deriving (`busy`), and whether a result it needed is not to be had (`gap`: a module that imports itself
through modules being derived, as an import cycle). A module with neither a result nor kept `imports` names no import,
as its rows filled from the configuration alone do (a unit that the kept store no longer holds keeps no edge). -/
partial def transImportsGo (snap : BuildStore) (pre : Bool) (memo : IO.Ref (Std.HashMap BuildKey (Array Module)))
    (read : IO.Ref (Array Module)) (busy : IO.Ref (Std.HashSet BuildKey)) (gap : IO.Ref Bool) (m : Module) :
    BaseIO (Array Module) := do
  if let some r := (← memo.get)[m.key]? then return r
  let kept ← if pre then resultIn? snap m.precompileImports else resultIn? snap m.transImports
  let r ← match kept with
    | some r => pure r
    | none => do
      if (← busy.get).contains m.key then
        gap.set true
        return #[]
      let some imps ← importsIn? snap m | return #[]
      busy.modify (·.insert m.key)
      let mut set := OrdModuleSet.empty
      for imp in imps do
        unless (← memo.get).contains imp.key do read.modify (·.push imp)
        set := set.appendArray (← transImportsGo snap pre memo read busy gap imp)
        if !pre || imp.lib.shouldPrecompile then set := set.insert imp
      busy.modify (·.erase m.key)
      pure set.toArray
  memo.modify (·.insert m.key r)
  return r

/-- A module's `transImports` in `snap` (`recComputeTransImports`), or with `pre` its `precompileImports`
(`recComputePrecompileImports`, where an import counts itself only where its library precompiles): the result, else
the union, over its `imports`, of each import's own and the import; with the modules whose results that read, which the
row fetches through the key it computes, and whether a result it needed is not to be had, where the row counts as
reaching a key of a kind that is never kept, so that an incomplete result never leaves its unit clean. -/
def transImportsIn (snap : BuildStore) (pre : Bool) (mod : Module) :
    BaseIO (Array Module × Array Module × Bool) := do
  let memo ← IO.mkRef ({} : Std.HashMap BuildKey (Array Module))
  let read ← IO.mkRef (#[] : Array Module)
  let busy ← IO.mkRef ({} : Std.HashSet BuildKey)
  let gap ← IO.mkRef false
  let r ← transImportsGo snap pre memo read busy gap mod
  return (r, ← read.get, ← gap.get)

/-- The keys of `transImportsIn`'s read modules, which a row fetches through the key that it computes. -/
@[inline] def readKeys (pre : Bool) (read : Array Module) : Array BuildKey :=
  read.map (mkey · (if pre then Module.precompileImportsFacet else Module.transImportsFacet))

/-- A package's `transDeps` in `snap`: its result, else its dependencies' closure from the configuration. -/
partial def transDepsIn (snap : BuildStore) (pkg : Package) : BaseIO (Array Package) := do
  if let some r ← resultIn? snap pkg.transDeps then return r
  let mut seen : NameSet := {}
  let mut out : Array Package := #[]
  for dep in pkg.depPkgs do
    for p in (← transDepsIn snap dep).push dep do
      unless seen.contains p.keyName do
        seen := seen.insert p.keyName
        out := out.push p
  return out

/-- `recComputeModuleLinkInfo` (`Build/Module.lean`). -/
def fillLinkInfo (snap : BuildStore) (root : Module) (shouldExport : Bool) : BaseIO Fill := do
  let mut x : Fill := {keys := nativeKeys root shouldExport}
  x := x.push (mkey root Module.transImportsFacet)
  let (imports, read, gap) ← transImportsIn snap false root
  x := (x.append (readKeys false read)).lake gap
  for m in imports do
    x := x.append (nativeKeys m shouldExport)
  x := x.lake (!root.lib.moreLinkObjs.isEmpty || !root.lib.moreLinkLibs.isEmpty)
  for m in imports do
    x := x.lake (!m.lib.moreLinkObjs.isEmpty || !m.lib.moreLinkLibs.isEmpty)
  x := x.push (pkey root.pkg Package.transDepsFacet)
  let deps := (← transDepsIn snap root.pkg).push root.pkg
  for dep in deps do
    x := x.append (dep.externLibs.map (·.staticBuildKey))
  return x

/-- The row of the module facet `f` of `mod`, filled in from the configuration and the results in `snap`; `idx` holds
what the keep looked up in the workspace for its fills. -/
def fillModule (ws : Workspace) (snap : BuildStore) (mod : Module) (f : Name) (idx : ModIndex := {}) :
    BaseIO Fill := do
  let mk := mod.key
  let k := BuildKey.facet mk
  if f == Module.inputFacet then
    -- `recFetchInput` fetches nothing
    return {}
  if f == Module.leanFacet || f == Module.headerFacet || f == Module.importsFacet then
    -- The module's `input`
    return {keys := #[k Module.inputFacet]}
  if f == Module.transImportsFacet then
    -- `recComputeTransImports`: `imports`, then each import's `transImports`
    let imps := (← importsIn? snap mod).getD #[]
    return {keys := #[k Module.importsFacet] ++ imps.map (mkey · Module.transImportsFacet)}
  if f == Module.precompileImportsFacet then
    -- `recComputePrecompileImports`: `imports`, then each import's `precompileImports`
    let imps := (← importsIn? snap mod).getD #[]
    return {keys := #[k Module.importsFacet] ++ imps.map (mkey · Module.precompileImportsFacet)}
  if f == Module.importInfoFacet then
    -- `fetchImportInfo`: `header`; the `extraDep` of the library of each module of each import's name in each package
    -- (`findModules`), each library once; the `header` of each such module whose library's `extraDep` ended `.ok`, as
    -- taken where the store holds no result of that `extraDep`; then the `metaExportInfo` of each such module
    let some header ← headerIn? snap mod | return {keys := #[k Module.headerFacet]}
    let mut keys : Array BuildKey := #[k Module.headerFacet]
    let mut libs : Array (Name × Name × Bool) := #[]
    let mut mods : Array (Module × Bool) := #[]
    for imp in header.imports do
      unless mod.name == imp.module do
        for m in idx.findModules ws imp.module do
          let mut ok := false
          match libs.find? (fun (p, l, _) => p == m.pkg.keyName && l == m.lib.name) with
          | some (_, _, o) => ok := o
          | none =>
            ok := !held snap (lkey m.lib LeanLib.extraDepFacet) || (← resultIn? snap m.lib.extraDep).isSome
            libs := libs.push (m.pkg.keyName, m.lib.name, ok)
            keys := keys.push (lkey m.lib LeanLib.extraDepFacet)
          mods := mods.push (m, ok)
    for (m, ok) in mods do
      if ok then keys := keys.push (mkey m Module.headerFacet)
    for (m, _) in mods do
      keys := keys.push (mkey m Module.metaExportInfoFacet)
    return {keys}
  if f == Module.presetupFacet then
    -- `recFetchPreSetup`: the library's `extraDep`, `input`, `importInfo`, then `transImports` where the module
    -- precompiles its imports (`shouldPrecompileImports`), else `precompileImports`; the import libraries of that result
    -- (`fetchImportLibs`); the package's extern libraries' `dynlib` where imports are precompiled; the module's
    -- `dynlibs` and `plugins` (targets of the lakefile)
    -- A library module that is also an executable's root shares its key with the root, whose library is the
    -- executable's view (`LeanExe.root`): the `extraDep` is the one of the view that the build fetched
    let libDep := lkey mod.lib LeanLib.extraDepFacet
    let exeDep? := mod.pkg.leanExes.findSome? fun exe =>
      if exe.config.root == mod.name then some (lkey exe.toLeanLib LeanLib.extraDepFacet) else none
    let extraDep := match exeDep? with
      | some e => if !held snap libDep && held snap e then e else libDep
      | none => libDep
    let mut x : Fill := {keys := #[extraDep, k Module.inputFacet, k Module.importInfoFacet]}
    x := x.push (k (if mod.shouldPrecompileImports then Module.transImportsFacet else Module.precompileImportsFacet))
    let pre := !mod.shouldPrecompileImports
    let (imps, read, gap) ← transImportsIn snap pre mod
    x := (x.append (readKeys pre read)).lake gap
    x := x.append (importLibKeys mod imps mod.shouldPrecompile mod.shouldPrecompileImports)
    if mod.shouldPrecompileImports then
      x := x.append (mod.pkg.externLibs.map (·.dynlibBuildKey))
    return x.lake (!mod.dynlibs.isEmpty || !mod.plugins.isEmpty)
  if f == Module.setupFacet || f == Module.depTraceFacet || f == Module.depHashFacet || f == Module.depsFacet ||
      f == Module.elabArtsFacet then
    -- `presetup`
    return {keys := #[k Module.presetupFacet]}
  if f == Module.irArtsFacet then
    -- `recBuildIRArts`: `elabArts`, then `presetup`
    return {keys := #[k Module.elabArtsFacet, k Module.presetupFacet]}
  if f == Module.importArtsFacet || f == Module.ltarFacet then
    -- `exportInfo`; `recBuildLtar`: `irArts`
    return {keys := #[k (if f == Module.importArtsFacet then Module.exportInfoFacet else Module.irArtsFacet)]}
  if f == Module.importAllArtsFacet then
    return {keys := #[k Module.metaExportInfoFacet]}
  if f == Module.exportInfoFacet then
    -- `computeExportInfo`: `elabArts`, `input`, `importInfo`
    return {keys := #[k Module.elabArtsFacet, k Module.inputFacet, k Module.importInfoFacet]}
  if f == Module.metaExportInfoFacet then
    -- `computeMetaExportInfo`: `irArts`, `exportInfo`, `importInfo`
    return {keys := #[k Module.irArtsFacet, k Module.exportInfoFacet, k Module.importInfoFacet]}
  if f == Module.oleanFacet || f == Module.oleanServerFacet || f == Module.oleanPrivateFacet ||
      f == Module.ileanFacet then
    -- `fetchOLeanCore` and `ileanFacetConfig`: `elabArts`
    return {keys := #[k Module.elabArtsFacet]}
  if f == Module.leanArtsFacet || f == Module.irSigFacet || f == Module.irFacet || f == Module.cFacet ||
      f == Module.bcFacet then
    -- `irArts`
    return {keys := #[k Module.irArtsFacet]}
  if f == Module.coExportFacet || f == Module.coNoExportFacet then
    -- `recBuildLeanCToOExport`, `recBuildLeanCToONoExport`: `c`
    return {keys := #[k Module.cFacet]}
  if f == Module.bcoFacet then
    return {keys := #[k Module.bcFacet]}
  if f == Module.coFacet then
    -- `isWindows`
    return {keys := #[k (if System.Platform.isWindows then Module.coNoExportFacet else Module.coExportFacet)]}
  if f == Module.oExportFacet || f == Module.oFacet then
    -- The module's `backend`
    match mod.backend with
    | .llvm => return {keys := #[k Module.bcoFacet]}
    | _ => return {keys := #[k (if f == Module.oFacet then Module.coFacet else Module.coExportFacet)]}
  if f == Module.oNoExportFacet then
    match mod.backend with
    | .llvm => return {}
    | _ => return {keys := #[k Module.coNoExportFacet]}
  if f == Module.linkInfoExportFacet || f == Module.linkInfoNoExportFacet then
    fillLinkInfo snap mod (f == Module.linkInfoExportFacet)
  else if f == Module.dynlibFacet then
    -- `recBuildDynlib`: its native facets, `imports`, their import libraries, the library's `moreLinkLibs` (targets of
    -- the lakefile), the package's extern libraries' `dynlib`
    let mut x : Fill := {keys := nativeKeys mod true}
    x := x.push (k Module.importsFacet)
    let imps := (← importsIn? snap mod).getD #[]
    x := x.append (importLibKeys mod imps true true)
    x := x.lake (!mod.lib.moreLinkLibs.isEmpty)
    return x.append (mod.pkg.externLibs.map (·.dynlibBuildKey))
  else
    return {lakefile := true}

/-- The row of the library facet `f` of `lib` (`Build/Library.lean`), filled in. -/
def fillLib (snap : BuildStore) (lib : LeanLib) (f : Name) : BaseIO Fill := do
  let k := lkey lib
  let mods := (← resultIn? snap lib.modules).getD #[]
  if f == LeanLib.modulesFacet then
    -- `recCollectLocalModules`: `extraDep` where the library has globs, then the `imports` of each module it collects
    let x : Fill := if lib.config.globs.isEmpty then {} else {keys := #[k LeanLib.extraDepFacet]}
    return x.append (mods.map (mkey · Module.importsFacet))
  if f == LeanLib.elabArtsFacet then
    return {keys := #[k LeanLib.modulesFacet] ++ mods.map (mkey · Module.elabArtsFacet)}
  if f == LeanLib.irArtsFacet then
    return {keys := #[k LeanLib.modulesFacet] ++ mods.map (mkey · Module.irArtsFacet)}
  if f == LeanLib.leanArtsFacet then
    return {keys := #[k LeanLib.irArtsFacet]}
  if f == LeanLib.staticFacet || f == LeanLib.staticExportFacet then
    -- `recBuildStatic`: `modules`, each module's native facets, `moreLinkObjs`
    let ex := f == LeanLib.staticExportFacet
    let x : Fill := {keys := #[k LeanLib.modulesFacet]}
    return (mods.foldl (fun x m => x.append (nativeKeys m ex)) x).lake (!lib.moreLinkObjs.isEmpty)
  if f == LeanLib.sharedFacet then
    -- `recBuildShared`: `modules`, their native facets, `moreLinkObjs`, each module's `transImports`, the `shared` of
    -- each other library that they import, `moreLinkLibs`, the package's extern libraries' `dynlib`
    let mut x : Fill := {keys := #[k LeanLib.modulesFacet]}
    for m in mods do x := x.append (nativeKeys m true)
    x := x.lake (!lib.moreLinkObjs.isEmpty || !lib.moreLinkLibs.isEmpty)
    let mut libs : NameSet := NameSet.empty.insert lib.name
    for m in mods do
      x := x.push (mkey m Module.transImportsFacet)
    -- Each module's `transImports` as its result gives it: a module whose result the store does not hold gives the key
    -- alone, so that a build that runs it fills this row again
    for m in mods do
      let imps := (← resultIn? snap m.transImports).getD #[]
      for imp in imps do
        unless libs.contains imp.lib.name do
          libs := libs.insert imp.lib.name
          x := x.push (lkey imp.lib LeanLib.sharedFacet)
    return x.append (lib.pkg.externLibs.map (·.dynlibBuildKey))
  if f == LeanLib.extraDepFacet then
    -- `recBuildExtraDepTargets`: the package's `extraDep`, `extraDepTargets` and `needs`
    return ({keys := #[pkey lib.pkg Package.extraDepFacet]} : Fill).lake
      (!lib.extraDepTargets.isEmpty || !lib.config.needs.isEmpty)
  if f == LeanLib.defaultFacet then
    return {keys := lib.defaultFacets.map k}
  return {lakefile := true}

/-- The row of the package facet `f` of `pkg` (`Build/Package.lean`), filled in. -/
def fillPkg (branches : PersistentHashMap BuildKey Bool) (snap : BuildStore) (pkg : Package) (f : Name) : Fill :=
  if f == Package.depsFacet || f == Package.optReservoirBarrelFacet || f == Package.optGitHubReleaseFacet then {}
  else if f == Package.transDepsFacet then
    {keys := pkg.depPkgs.map (pkey · Package.transDepsFacet)}
  else if f == Package.defaultModulesFacet then Id.run do
    -- `recCollectDefaultModules`
    let mut x : Fill := {}
    for t in pkg.defaultTargets do
      if let some lib := pkg.findLeanLib? t then x := x.push (lkey lib LeanLib.modulesFacet)
      else if let some exe := pkg.findLeanExe? t then x := x.push (mkey exe.root Module.transImportsFacet)
    return x
  else if f == Package.extraDepFacet then
    -- `recBuildExtraDepTargets`: a dependency's build cache, where `maybeFetchBuildCache` fetched it, a condition of the
    -- run (`getTryCache`, the build directory's existence) (`cacheBranch?`); the package's `extraDepTargets`
    let x : Fill := match cacheBranch? branches snap pkg with
      | some (true, _) => {keys := #[pkey pkg Package.optBuildCacheFacet]}
      | _ => {}
    x.lake (!pkg.extraDepTargets.isEmpty)
  else if f == Package.optBuildCacheFacet then
    {keys := #[pkey pkg (if pkg.preferReleaseBuild then Package.optGitHubReleaseFacet
      else Package.optReservoirBarrelFacet)]}
  else if f == Package.buildCacheFacet then {keys := #[pkey pkg Package.optBuildCacheFacet]}
  else if f == Package.reservoirBarrelFacet then {keys := #[pkey pkg Package.optReservoirBarrelFacet]}
  else if f == Package.gitHubReleaseFacet then {keys := #[pkey pkg Package.optGitHubReleaseFacet]}
  else {lakefile := true}

/-- The targets that a key names. -/
inductive Tgt where
  | mod (m : Module)
  | lib (l : LeanLib)
  | pkg (p : Package)
  | exe (e : LeanExe)
  | other

/-- The target of `key`'s facet in `ws`, and the facet. -/
def resolve (ws : Workspace) : BuildKey → Tgt × Name
  | .facet (.packageModule p m) f =>
    -- A module of a library that is also an executable's root has one key: Lake's builds of the library fetch it
    -- with the library's configuration, so the library's module comes first, then an executable's root alone
    match (ws.findPackageByKey? p).bind (pkgModule? ·.toPackage m) with
    | some mod => (.mod mod, f)
    | none => (.other, f)
  | .facet (.package p) f =>
    match ws.findPackageByKey? p with
    | some pkg => (.pkg pkg.toPackage, f)
    | none => (.other, f)
  | .facet (.packageTarget p t) f =>
    match ws.findPackageByKey? p with
    | some pkg =>
      let kind := f.getRoot
      if kind == LeanLib.facetKind then
        match pkg.toPackage.findLeanLib? t with
        | some lib => (.lib lib, f)
        | none =>
          -- An executable's root module belongs to the executable's library view (`LeanExe.root`), whose keys
          -- (its `extraDep`) are the executable's target with a library facet
          match pkg.toPackage.findLeanExe? t with
          | some exe => (.lib exe.toLeanLib, f)
          | none => (.other, f)
      else if kind == LeanExe.facetKind then
        match pkg.toPackage.findLeanExe? t with
        | some exe => (.exe exe, f)
        | none => (.other, f)
      else (.other, f)
    | none => (.other, f)
  | _ => (.other, .anonymous)

/-- The module of a module's unit key, if `ws` has it. -/
def moduleOf? (ws : Workspace) (u : BuildKey) : Option Module :=
  match resolve ws (.facet u .anonymous) with
  | (.mod mod, _) => some mod
  | _ => none

/-- The row of `key`, filled in from the configuration of `ws` and the results in `snap`: the keys of its function's
fetches, each fetch of a facet that Lake does not memoize followed through to the keys of that facet's own row
(`Build/Index.lean`). `mod?` is the module of a unit whose facets' rows are filled, with its key, and `idx` what the
keep looked up in the workspace for its fills. -/
partial def fillRow (ws : Workspace) (branches : PersistentHashMap BuildKey Bool) (snap : BuildStore) (key : BuildKey)
    (mod? : Option (BuildKey × Module) := none) (idx : ModIndex := {}) : BaseIO Fill := do
  let x ← fillOne key
  if x.keys.all (fun k => (rowOf? k).all (·.memoize)) then return x
  let mut out : Fill := {lakefile := x.lakefile}
  for k in x.keys do
    if (rowOf? k).all (·.memoize) then out := out.push k
    else
      let y ← fillRow ws branches snap k mod? idx
      out := {keys := out.keys ++ y.keys, lakefile := out.lakefile || y.lakefile}
  return out
where
  fillOne (key : BuildKey) : BaseIO Fill := do
    if let .facet t f := key then
      if let some (uk, mod) := mod? then
        if t == uk then return ← fillModule ws snap mod f idx
      if let some mod := idx.units[t]? then return ← fillModule ws snap mod f idx
    match resolve ws key with
    | (.mod mod, f) => fillModule ws snap mod f idx
    | (.lib lib, f) => fillLib snap lib f
    | (.pkg pkg, f) => return fillPkg branches snap pkg f
    | (.exe exe, f) =>
      if f == LeanExe.exeFacet then
        -- `recBuildExe`: `supportInterpreter`
        return {keys := #[mkey exe.root (if exe.supportInterpreter then Module.linkInfoExportFacet
          else Module.linkInfoNoExportFacet)]}
      else if f == LeanExe.defaultFacet then
        return {keys := #[.facet exe.key LeanExe.exeFacet]}
      else return {lakefile := true}
    | (.other, _) => return {lakefile := true}

/-- The facets by whose rows a module's own unit is classed at a build's start: every facet of the module but its link
keys, whether or not a build fetched it. A link key is a unit of its own, classed by its row where the kept store holds
it. -/
def classFacets : Array Name :=
  moduleRows.filterMap fun r => if r.link then none else some r.facet

/-! ## What the process keeps -/

/-- A file's identity: device, inode, size, modification and status-change times, link count, and whether it is a
regular file. -/
public structure SrcId where
  dev : UInt64 := 0
  ino : UInt64 := 0
  size : UInt64 := 0
  mtime : IO.FS.SystemTime := ⟨0, 0⟩
  ctime : IO.FS.SystemTime := ⟨0, 0⟩
  links : UInt64 := 0
  file : Bool := false

def SrcId.ofMetadata (m : IO.FS.Metadata) : SrcId :=
  {dev := m.device, ino := m.inode, size := m.byteSize, mtime := m.modified, ctime := m.statusChanged,
   links := m.numLinks, file := m.type == .file}

/-- The same identity (`sourceStampIdentity`'s fields). -/
def SrcId.same (a b : SrcId) : Bool :=
  a.dev == b.dev && a.ino == b.ino && a.size == b.size && a.mtime == b.mtime && a.ctime == b.ctime

/-- The stamp files' baseline: for each stamp file of the workspace's packages (`source.stamps`, `outputs.stamps`), as
`lexNorm` gives it, the identity that the kept results agree with, as an `lstat` found it: no file, a regular file, or
`unknown` (a failed `lstat` or read, or a file of another kind, which a read follows), which agrees with nothing. -/
public structure StampBaseline where
  ids : Std.HashMap FilePath StampStat := {}
  /-- The files that a write of this build could not advance (`Reuse.stampWritten`), which no later write of it does. -/
  held : Std.HashSet FilePath := {}
  /-- The observation of this build's stamp files before their reads (`Reuse.observeStamps`), which its start adopts. -/
  observed : Array (FilePath × StampStat) := #[]

/-- What a baseline keeps of the `lstat` `s`: a file of another kind than a regular file is `unknown`, since a read
through it reads another file than the one whose identity the `lstat` gives. -/
def trustedStamp : StampStat → StampStat
  | .found md => if md.type == .file then .found md else .unknown
  | s => s

/-- The records of a key: its registered jobs as the monitor held them, and what its jobs wrote for the build's end. -/
public structure KeyRecs where
  jobs : List OpaqueJob := []
  lines : List (String × String × RemoteOutcome) := []
  stats : List (RemoteStats → RemoteStats) := []
  natives : List NativeArtifact := []

/-- The reasons of a unit that make it dirty at each build's start although the watch named none of its files (seeds),
as bits. -/
def bitTarget : UInt8 := 1
def bitLinked : UInt8 := 2
def bitService : UInt8 := 4
/-- A key of the unit that the keep dropped (it failed, was canceled or made output): the unit is checked at the next
build, as the watch names it for the files that the build wrote. -/
def bitDropped : UInt8 := 8
/-- A kept key's row fetches a key of another unit that the kept store does not hold (reason `above`). -/
def bitAbove : UInt8 := 16

unsafe def sameTaskImpl (a b : OpaqueJob) : Bool :=
  ptrAddrUnsafe a.task == ptrAddrUnsafe b.task

/-- Whether two jobs have one task (the same object). -/
@[implemented_by sameTaskImpl] opaque sameTask (a b : OpaqueJob) : Bool

/-- A unit: a module's keys but its link keys, a module's link key, or one key of a library, a package, an executable
or an extern library. -/
public structure KUnit where
  key : BuildKey
  isModule : Bool
  /-- The range of the unit's fetched units in the packed edges, in entries of 4 bytes. -/
  lo : Nat := 0
  hi : Nat := 0
  seeds : UInt8 := 0
  src? : Option (FilePath × SrcId) := none
  linked : Bool := false
  /-- One of its kept keys has outputs with no service record because the build that ran that key did not use the
  service: where a build uses the service, Lake's own check sends them to it (seed `service`). -/
  serviceMark : Bool := false
  /-- Its keys in the kept store. -/
  keys : Nat := 0
  deriving Inhabited

/-- What the process keeps between builds. -/
public structure Kept where
  ws : Workspace
  store : BuildStore
  unitIdx : Std.HashMap BuildKey Nat := {}
  units : Array KUnit := #[]
  edges : ByteArray := .empty
  recs : Std.HashMap BuildKey KeyRecs := {}
  cfg : String
  includes : UInt64
  native : Bool := false
  cc? : Option Hash := none
  /-- The build-cache branch of each dependency's `extraDep` key that a build ran: whether its run fetched
  `optBuildCache`. -/
  cacheBranch : PersistentHashMap BuildKey Bool := {}
  /-- The values at the keeping build's start of the variables of `LAKE_RESIDENT_ENV_IGNORE` that a build can read. -/
  ignored : Array (String × Option String) := #[]
  /-- Each kept key whose outputs its run took with no service record only because that build did not use the
  service. -/
  serviceKeys : Std.HashSet BuildKey := {}
  invocation : String := ""
  candidates : Std.HashMap BuildKey (Array (FilePath × SrcId)) := {}
  config : BuildConfig := {}
  ccInputs : CcIdentitySnapshot := {}

@[inline] def pushU32 (bs : ByteArray) (v : UInt32) : ByteArray :=
  bs.push v.toUInt8 |>.push (v >>> 8).toUInt8 |>.push (v >>> 16).toUInt8 |>.push (v >>> 24).toUInt8

/-- The units that unit `u` fetches. -/
def Kept.down (k : Kept) (u : KUnit) : Array Nat := Id.run do
  let mut out : Array Nat := #[]
  for i in [u.lo:u.hi] do
    out := out.push (u32At k.edges (4 * i)).toNat
  return out

/-- The units above each unit, from the stored edges. -/
def Kept.up (k : Kept) : Array (Array Nat) := Id.run do
  let mut up : Array (Array Nat) := Array.replicate k.units.size #[]
  for i in [0:k.units.size] do
    for v in k.down k.units[i]! do
      if v < up.size then up := up.modify v (·.push i)
  return up

/-- Whether the kept store holds a key of the unit `u`. -/
def Kept.holdsUnit (k : Kept) (u : BuildKey) : Bool :=
  (k.unitIdx[u]?).any fun i => (k.units[i]?).any (·.keys > 0)

/-- The context of the placement over the kept results `k?` and the workspace's paths `idx`. With none, every source
counts as new, so that an event on a source names its library's `modules` key, as an event on a new source does over
kept results. -/
def placeCtx (k? : Option Kept) (idx : PlaceIndex) : PlaceCtx :=
  match k? with
  | some k => {idx, known := fun m => return k.holdsUnit m.key}
  | none => {idx, known := fun _ => return false}

/-- The records of a build, newest first in each hook's mutex. Consing copies no previous records, even after the
mutex's reference has become multi-threaded. The keep groups them only after the hooks are unset. -/
public structure BuildRecs where
  jobs : Std.Mutex (List (BuildKey × OpaqueJob))
  lines : Std.Mutex (List (BuildKey × String × String × RemoteOutcome))
  stats : Std.Mutex (List (BuildKey × (RemoteStats → RemoteStats)))
  natives : Std.Mutex (List (BuildKey × NativeArtifact))
  sources : Std.Mutex (List (BuildKey × SrcId))
  outputs : Std.Mutex (List (BuildKey × Bool × Array (FilePath × IO.FS.Metadata × UInt64)))
  service : Std.Mutex (List BuildKey)
  /-- Each key whose function ran in this build (`storeHook`'s `miss`). -/
  ran : Std.Mutex (List BuildKey)

def BuildRecs.new : BaseIO BuildRecs := return {
  jobs := ← Std.Mutex.new [], lines := ← Std.Mutex.new [], stats := ← Std.Mutex.new [],
  natives := ← Std.Mutex.new [], sources := ← Std.Mutex.new [], outputs := ← Std.Mutex.new [],
  service := ← Std.Mutex.new [], ran := ← Std.Mutex.new []
}

@[inline] def addTo {α : Type} (key : BuildKey) (a : α) : Std.AtomicT (List (BuildKey × α)) BaseIO Unit :=
  modify ((key, a) :: ·)

/-- The outcome of a module in a build, for its build's line. -/
public structure ModuleOutcome where
  module : Name
  outcome : String
  keysRun : Nat
  reason? : Option String
  target : Bool

/-- A build's line: the watch's fields and the outcome of each module that it reached. -/
public structure Summary where
  line : WatchLine
  modules : Array ModuleOutcome := #[]
  /-- Each other unit that is not clean, with its first reason. -/
  units : Array (String × String) := #[]

/-- A build of the process. -/
public structure Build where
  fallback? : Option String
  ws : Workspace
  storeRef : IO.Ref BuildStore
  /-- The store at the build's start: the clean kept keys. -/
  start : BuildStore
  /-- The kept store before the keys of the dirty units left it. -/
  keptStore : BuildStore
  /-- The kept state this build started from, less its store. -/
  prev? : Option Kept
  /-- The units above each unit of `prev?`. -/
  up : Array (Array Nat) := #[]
  /-- The dirty units of `prev?`, by index, and the classes of each (`classNamed` and the seed bits). -/
  dirty : Array Bool := #[]
  classes : Array UInt8 := #[]
  /-- The named units that `prev?` does not hold. -/
  namedNew : Std.HashSet BuildKey := {}
  /-- What the watch named since the last build's start, with the sources that the start's read named. -/
  named : Named := {}
  recs : BuildRecs
  /-- The keys that a walk reached or a miss created, by shard. -/
  reached : Shards 64 (PersistentHashSet BuildKey)
  /-- Held for each walk, and for the drain before it and its drops from the store. -/
  walkLock : Std.Mutex Unit
  /-- The kept keys that an in-build drain took out of the store. -/
  dropped : IO.Ref (PersistentHashSet BuildKey)
  /-- The kept keys that a drain inside the build took out of the store for the units that it named (`dropUnits`), which
  the keep puts back; none once a drain found a fallback (`dropUnreached`). -/
  namedDrops : IO.Ref (PersistentHashSet BuildKey)
  /-- The units of `prev?` that a drain inside the build named, by index. -/
  drainNamed : IO.Ref (Std.HashSet Nat)
  /-- The cache paths of the module units of `prev?` in `keptStore`, once computed (`Kept.cacheOwnersIn`). -/
  moduleOwners : IO.Ref (Option (Std.HashMap String Nat))
  refetched : IO.Ref Nat
  /-- The calls of the build's store hook at a hit and at a miss, where the test setting
  `LAKE_RESIDENT_WATCH_COUNT_STORE_HOOK` is `1`. -/
  hookCalls? : Option (IO.Ref (Nat × Nat)) := none
  cfg : String
  includes : UInt64
  cc? : Option Hash
  ignored : Array (String × Option String) := #[]
  /-- The watch log, with the file of the keep's candidate lines; none where the build writes no watch log. -/
  pending? : Option PendingLog := none
  summary : IO.Ref (Option Summary)
  context : BuildContext
  stop : BackgroundStop
  generation : Nat
  holdKeep? : Option (String × FilePath) := none
  stopPoint : IO.Ref (Option String)
  stopAt : IO.Ref Nat
  stopMono : IO.Ref Nat
  stopRequestAt : IO.Ref Nat
  keepStopped : Bool := false
  candidates : Bool := false
  candidateStats : Option (IO.Ref (PersistentHashMap FilePath (Option IO.FS.Metadata))) := none
  invocation : String
  startAt : Nat
  exitAt : IO.Ref Nat
  stopWaitMs : Nat := 0
  dropMs : Nat := 0

/-- The classes of a unit at a build's start (`classes` line), as bits beside the seed bits. -/
def classNamed : UInt8 := 32

/-- The variables of `LAKE_RESIDENT_ENV_IGNORE` that a build may change without a fallback, since no result depends on
them: `MEASURE_VARIANT` and `MEASURE_ROUND`, which no code of `src/lake` reads, and `LAKE_REMOTE_EXEC_LOG`, which a
build only appends to, and whose lines the reuse writes again. -/
def reportOnlyVars : Array String :=
  #["MEASURE_VARIANT", "MEASURE_ROUND", "LAKE_REMOTE_EXEC_LOG"]

/-- The variables of `LAKE_RESIDENT_ENV_IGNORE` but `reportOnlyVars`, with their values in the build's environment
(the client's): a build in which one differs from the last build's is a fallback (`options`). -/
def ignoredValues : BaseIO (Array (String × Option String)) := do
  let mut out : Array (String × Option String) := #[]
  for name in envIgnoreNames ((← IO.getEnv "LAKE_RESIDENT_ENV_IGNORE").getD "") do
    if reportOnlyVars.contains name || out.any (·.1 == name) then continue
    out := out.push (name, ← IO.getEnv name)
  return out.qsort (·.1 < ·.1)

/-- Whether this build uses the service, for the `service` seed, which marks a kept key whose outputs Lake's own check
would send to the service: Lake's own per-build decision (`remoteDecisionState`; `startRemoteSession` makes it before
the build starts), `ok` where the build is no `--no-build`; where the process holds none, counted as using it. -/
def serviceUses (ws : Workspace) (noBuild : Bool) : BaseIO Bool := do
  if ws.lakeEnv.remoteExec?.isNone then return false
  match ← remoteDecisionState with
  | .ok => return !noBuild
  | .idle => return true
  | _ => return false

/-- The fields of the build's configuration that change a result (`buildConfigFields`, class `result`), as text. -/
def cfgView (cfg : BuildConfig) : String :=
  let v := match cfg.verbosity with
    | .quiet => "q"
    | .normal => "n"
    | .verbose => "v"
  s!"{cfg.oldMode} {cfg.trustHash} {cfg.noBuild} {v} {cfg.outputsFile?.isSome} {cfg.outputsIdx} \
    {cfg.leanOptOverrides.isEmpty} {cfg.macosxDeploymentTarget?}"

/-- A hash of each bootstrap package's include trace (`mkBuildContext`, `Build/Run.lean`). -/
def includeHash (ctx : BuildContext) : UInt64 :=
  ctx.leanIncludeDirs.foldl (init := 7) fun h o =>
    match o with
    | some (_, t) => mixHash h t.hash.val
    | none => mixHash h 0

/-- The units reached from the `seeds` by the units above them (`up`), to a fixed point. -/
def closure (up : Array (Array Nat)) (seeds : Array Bool) : Array Bool := Id.run do
  let mut mark := seeds
  let mut q : Array Nat := #[]
  for i in [0:seeds.size] do
    if seeds[i]! then q := q.push i
  while !q.isEmpty do
    let u := q.back!
    q := q.pop
    for w in up[u]! do
      unless mark[w]! do
        mark := mark.set! w true
        q := q.push w
  return mark

/-- Splits `xs` into chunks of `n`. -/
def chunks (xs : Array α) (n : Nat) : Array (Array α) := Id.run do
  let mut out : Array (Array α) := #[]
  let mut i := 0
  while i < xs.size do
    out := out.push (xs.extract i (i + n))
    i := i + n
  return out

/-- Runs `f` on each chunk of `xs` on Lake's thread pool and gives the results in order. -/
def parallel (xs : Array α) (f : Array α → BaseIO β) (n := 256) : BaseIO (Array β) := do
  let tasks ← (chunks xs n).mapM fun c => BaseIO.asTask (f c)
  tasks.mapM IO.wait

/-- The processors that the process may use, read at its start: the cgroup's CPU quota (`/sys/fs/cgroup/cpu.max`,
rounded up) where it sets one below the machine's processors, else the machine's. -/
def cpuCount : BaseIO Nat := do
  let hw := max 1 (System.Platform.Internal.getHardwareConcurrency ()).toNat
  let .ok text ← (IO.FS.readFile "/sys/fs/cgroup/cpu.max").toBaseIO | return hw
  match (text.replace "\n" "").splitOn " " with
  | [q, p] =>
    match q.toNat?, p.toNat? with
    | some q, some p => return if p > 0 then max 1 (min hw ((q + p - 1) / p)) else hw
    | _, _ => return hw
  | _ => return hw

/-- Runs `f` on `xs` in one chunk for each of `cpus` processors, on Lake's thread pool, and gives the results in
order. -/
def parallelCpus (cpus : Nat) (xs : Array α) (f : Array α → BaseIO β) : BaseIO (Array β) :=
  parallel xs f (n := max 1 ((xs.size + cpus - 1) / cpus))

/-! ## The registration walk -/

/-- Whether `key` was reached in the build. -/
def Build.isReached (b : Build) (key : BuildKey) : BaseIO Bool :=
  (b.reached.get (hash key)).atomically do return (← get).contains key

/-- Whether `key` is reached for the first time in the build; marks it. -/
def Build.reach (b : Build) (key : BuildKey) : BaseIO Bool :=
  (b.reached.get (hash key)).atomically <| modifyGet fun s =>
    if s.contains key then (false, s) else (true, s.insert key)

/-- Writes the kept records of `key` again in the build's context `ctx`, and puts its kept registered jobs into
`registeredJobs`. -/
def Build.replay (b : Build) (key : BuildKey) (ctx : BuildContext) : BaseIO Unit := do
  let some k := b.prev? | return
  if let some r := k.recs[key]? then
    for job in r.jobs.reverse do
      ctx.registeredJobs.push job
    let log? := ctx.workspace.lakeEnv.remoteExec?.bind (·.log?)
    for (kind, target, o) in r.lines do
      if let some log := log? then
        discard <| (appendRemoteLog log kind target (← RemoteLogStart.now) o).toBaseIO
    for f in r.stats do
      writeRemoteStats ctx.remoteStats f
    for a in r.natives do
      registerNativeArtifactIn ctx a
  -- `recBuildElabArts`'s mark of the module in `moduleTimes?`
  if let .facet (.packageModule _ m) f := key then
    if f == Module.elabArtsFacet then
      if let some mt := ctx.moduleTimes? then
        mt.markSeen m

/-- The walk from `root`, a clean key that the build hit for the first time: each key that it reaches through the
filled-in rows, through clean keys only, for the first time in the build, gets its records written again, after those
of the keys that its row fetches, in the row's order, as Lake registers a key's job after its function's fetches
(`withRegisterJob`). -/
def Build.walk (b : Build) (root : BuildKey) (ctx : BuildContext) : BaseIO Unit := do
  let branches := (b.prev?.map (·.cacheBranch)).getD {}
  let live ← b.storeRef.get
  -- Each entry is a key and whether the keys that its row fetches were walked
  let mut stack : Array (BuildKey × Bool) := #[(root, false)]
  while !stack.isEmpty do
    let (key, done) := stack.back!
    stack := stack.pop
    if done then
      b.replay key ctx
      continue
    unless ← b.reach key do continue
    stack := stack.push (key, true)
    let x ← fillRow b.ws branches b.start key
    for f in x.keys.reverse do
      if held b.start f && held live f then
        unless ← b.isReached f do stack := stack.push (f, false)

/-- The package of a key of a module, a library or an executable. -/
def pkgOf? (ws : Workspace) (key : BuildKey) : Option Package :=
  match resolve ws key with
  | (.mod mod, _) => some mod.pkg
  | (.lib lib, _) => some lib.pkg
  | (.exe exe, _) => some exe.pkg
  | _ => none

/-- The metadata of the trace file at `p`, where it reads and parses (`readTraceFile`). -/
def traceData (p : FilePath) : BaseIO (Option BuildMetadata) := do
  let .ok text ← (IO.FS.readFile p).toBaseIO | return none
  return (Json.parse text >>= BuildMetadata.fromJson?).toOption

/-- The file of a native key (a module's object or `dynlib`, a library's `.a` or `.so`, an executable), from its kept
result. -/
def nativeFileOf (ws : Workspace) (store : BuildStore) (key : BuildKey) : BaseIO (Option FilePath) := do
  match resolve ws key with
  | (.mod mod, f) =>
    if f == Module.coExportFacet then resultIn? store mod.coExport
    else if f == Module.coNoExportFacet then resultIn? store mod.coNoExport
    else if f == Module.bcoFacet then resultIn? store mod.bco
    else if f == Module.dynlibFacet then return (← resultIn? store mod.dynlib).map (·.path)
    else return none
  | (.lib lib, f) =>
    if f == LeanLib.staticFacet then resultIn? store lib.static
    else if f == LeanLib.staticExportFacet then resultIn? store lib.staticExport
    else if f == LeanLib.sharedFacet then return (← resultIn? store lib.shared).map (·.path)
    else return none
  | (.exe exe, f) => if f == LeanExe.exeFacet then resultIn? store exe.exe else return none
  | _ => return none

/-- The outputs of a module's `elabArts` that its cache entries hold. -/
def elabOutputs (arts : ModuleOutputArtifacts) : Array Artifact :=
  #[some arts.olean, arts.oleanServer?, arts.oleanPrivate?, some arts.ilean, arts.irSig?, arts.ir?, arts.c?,
    arts.bc?].filterMap id

/-- The unit of each Lake cache entry and mapping of a kept module result in `store` (the kept store, which a build's
`Kept` leaves out), by path; of two units, the later. -/
def Kept.moduleOwners (k : Kept) (store : BuildStore) : BaseIO (Std.HashMap String Nat) := do
  let cache := k.ws.lakeCache
  let mut owners : Std.HashMap String Nat := {}
  for i in [0:k.units.size] do
    let u := k.units[i]!
    if u.keys == 0 then continue
    let some mod := moduleOf? k.ws u.key | continue
    let some job := store.getInfo? mod.elabArts | continue
    if let some arts ← resultIn? store mod.elabArts then
      for a in elabOutputs arts do owners := owners.insert (lexNorm (cache.artifactDir / a.descr.relPath)).toString i
    if ← IO.hasFinished job.task then
      owners := owners.insert (lexNorm (cache.outputsFile mod.pkg.cacheScope job.task.get.state.trace.hash)).toString i
  return owners

/-- `owners` with the unit of each Lake cache entry and mapping of a kept native result in `store`, from its trace as
it reads now; of two units, the later. -/
def Kept.nativeOwners (k : Kept) (store : BuildStore) (owners : Std.HashMap String Nat) :
    BaseIO (Std.HashMap String Nat) := do
  let cache := k.ws.lakeCache
  let put (owners : Std.HashMap String Nat) (p : FilePath) (i : Nat) :=
    let ps := (lexNorm p).toString
    if (owners[ps]?).any (· > i) then owners else owners.insert ps i
  let mut owners := owners
  for i in [0:k.units.size] do
    let u := k.units[i]!
    if u.keys == 0 || u.isModule then continue
    let some file ← nativeFileOf k.ws store u.key | continue
    let some data ← traceData (nativeTraceFile file) | continue
    if let some d := (SavedTrace.ok data).artifactDescr? then
      owners := put owners (cache.artifactDir / d.relPath) i
    if let some pkg := pkgOf? k.ws u.key then
      owners := put owners (cache.outputsFile pkg.cacheScope data.depHash) i
  return owners

/-- The unit of each Lake cache entry and mapping of a kept result in `store`, by path; of two units, the later. -/
def Kept.cacheOwners (k : Kept) (store : BuildStore) : BaseIO (Std.HashMap String Nat) := do
  k.nativeOwners store (← k.moduleOwners store)

/-- `Kept.cacheOwners` of a build's kept store `store`, with the module part computed once into `memo`: the store does
not change during the build, and the keep kept no key whose job had not finished. -/
def Kept.cacheOwnersIn (k : Kept) (store : BuildStore) (memo : IO.Ref (Option (Std.HashMap String Nat))) :
    BaseIO (Std.HashMap String Nat) := do
  let mods ← match ← memo.get with
    | some m => pure m
    | none => do
      let m ← k.moduleOwners store
      memo.set (some m)
      pure m
  k.nativeOwners store mods

/-- The units of `k` that the drained `keys`, `cache` paths and `dirs` name, by index; `owners` gives the unit of each
cache path (`Kept.cacheOwnersIn`). -/
def Kept.namedUnits (k : Kept) (owners : BaseIO (Std.HashMap String Nat)) (keys : Array BuildKey)
    (cache dirs : Array FilePath) : BaseIO (Array Nat) := do
  let mut out : Array Nat := #[]
  for key in keys do
    if let some i := k.unitIdx[key]? then out := out.push i
  unless dirs.isEmpty do
    let ds := dirs.map fun d => (lexNorm d).toString ++ "/"
    for i in [0:k.units.size] do
      let u := k.units[i]!
      unless u.isModule do continue
      let some mod := moduleOf? k.ws u.key | continue
      let files := (#[mod.leanFile] ++ moduleFiles mod).map (lexNorm · |>.toString)
      if files.any fun f => ds.any (f.startsWith ·) then out := out.push i
  unless cache.isEmpty do
    let owners ← owners
    for p in cache do
      if let some i := owners[(lexNorm p).toString]? then out := out.push i
  return out

/-- `current` less each key of `keys` whose job in it is the one that `start` holds, with those keys. A key with another
job stays: the build created it after a drain read it unreached, and the next fetch would create it again. -/
public def eraseStartJobs (start current : BuildStore) (keys : Array BuildKey) : BuildStore × Array BuildKey :=
  keys.foldl (init := (current, #[])) fun (s, erased) key =>
    match s.get? key, start.get? key with
    | some job, some kept =>
      if sameTask job.toOpaque kept.toOpaque then (s.erase key, erased.push key) else (s, erased)
    | _, _ => (s, erased)

/-- Takes the kept keys `drop` out of the build's store (`eraseStartJobs`), in the one update of the store that a fetch
inserts its job into, records the keys that it took out as dropped, and gives them. -/
def Build.dropKeys (b : Build) (drop : Array BuildKey) : BaseIO (Array BuildKey) := do
  if drop.isEmpty then return #[]
  let erased ← b.storeRef.modifyGet fun s =>
    let (s, erased) := eraseStartJobs b.start s drop
    (erased, s)
  b.dropped.modify fun s => erased.foldl (·.insert ·) s
  return erased

/-- Takes out of the build's store the kept keys that it has not reached of the units `units` and of each unit above
them, under the walk's lock: a key that the build reached keeps the job that it got, as a fresh Lake's store keeps a
key's first job; gives the units of `units` that lost a key. -/
def Build.dropUnits (b : Build) (units : Array Nat) : BaseIO (Array Nat) := do
  let some k := b.prev? | return #[]
  if units.isEmpty then return #[]
  let seeds := Id.run do
    let mut s := Array.replicate k.units.size false
    for i in units do
      if i < s.size then s := s.set! i true
    return s
  let mark := closure b.up seeds
  let mut drop : Array BuildKey := #[]
  let mut lost : Array Nat := #[]
  for i in [0:k.units.size] do
    unless mark[i]! do continue
    let u := k.units[i]!
    let keys := if u.isModule then classFacets.map (BuildKey.facet u.key ·) else #[u.key]
    let before := drop.size
    let mut reached := false
    for key in keys do
      if held b.start key then
        if ← b.isReached key then reached := true else drop := drop.push key
    -- A named unit that the build had reached keeps what it reached, and the next build checks it
    if drop.size > before && seeds[i]! && !reached then lost := lost.push i
  let erased ← b.dropKeys drop
  b.namedDrops.modify fun s => erased.foldl (·.insert ·) s
  return lost

/-- Takes every kept key that the build has not reached out of its store: a drain inside the build found a fallback,
which every later drain of the build finds too (`Watch.drain`), and which drops the kept results at the next build's
start. -/
def Build.dropUnreached (b : Build) : BaseIO Unit := do
  let keys := DPHashMap.foldl (fun ks k _ => ks.push k) #[] b.start
  let mut drop : Array BuildKey := #[]
  for key in keys do
    unless ← b.isReached key do drop := drop.push key
  discard <| b.dropKeys drop
  b.namedDrops.set {}

/-- A drain of the watch `w` inside build `b`, which holds the walk's lock: takes out of the build's store the keys that
it has not reached of each unit that the drain names and of each unit above it, or of every unit where the watch holds a
fallback since the build's start, so that a write before the build first reaches a key (a custom target's write of a
source that it then fetches) is taken before that key is served. -/
def Build.drainIn (b : Build) (w : Watch) : BaseIO Unit := do
  let drained ← w.drain (placeCtx b.prev?)
  if drained.fallback then b.dropUnreached
  else if let some k := b.prev? then
    unless drained.keys.isEmpty && drained.cache.isEmpty && drained.dirs.isEmpty do
      let idx ← k.namedUnits (k.cacheOwnersIn b.keptStore b.moduleOwners) drained.keys drained.cache drained.dirs
      -- A unit whose keys the build had all reached keeps them for this build: the next build checks it
      let lost ← b.dropUnits idx
      b.drainNamed.modify fun s => lost.foldl (·.insert ·) s

/-! ## The kept results' owner: the resident process's reuse -/

/-- A keep that a build's stop ended (`Reuse.endBuild`): when it started and when it reached the stop, and how long the
drops of the kept store and of the build's stores took (`Reuse.noteStoreDrop`), by the monotonic clock in
milliseconds. -/
public structure KeepStop where
  startMs : Nat
  stopMs : Nat
  dropMs : Nat

/-- The watch and the kept results of the resident process. -/
public structure Reuse where
  /-- The watch, where it is on and Linux's inotify is available. -/
  watch? : Option Watch
  /-- `on`, `off` (`LAKE_RESIDENT_WATCH=0`) or `unavailable`. -/
  state : String
  kept : IO.Ref (Option Kept)
  build : IO.Ref (Option Build)
  /-- The fallback reason of the next build that a load gave (`first`, `reload`). -/
  pending : IO.Ref (Option String)
  loads : IO.Ref Nat
  /-- The stamp files' baseline, which only a new load clears (`beforeLoad`). -/
  stamps : Std.Mutex StampBaseline
  cpus : Nat
  stop : BackgroundStop
  generation : IO.Ref Nat
  /-- The walk and the check's task, with when it started by the monotonic clock in milliseconds. -/
  background : IO.Ref (Option (Task Unit × Nat))
  stoppedKeep : IO.Ref Bool
  keepStop : IO.Ref (Option KeepStop)
  startAt : IO.Ref Nat
  stopWaitMs : IO.Ref Nat
  dropMs : IO.Ref Nat
  keptRef : IO.Ref BuildStore
  /-- Held by a build's start from its first drain until it sets `build`, and by each drain of the timer or of a status
  query (`Reuse.drain`): such a drain then places an event either before the start takes the named paths, for this
  build's start, or after `build` is set, in this build (`Build.drainIn`). -/
  startLock : Std.Mutex Unit

/-- The reuse of a process whose settings are `settings`: its watch where it is on and available. -/
public def Reuse.new (settings : Settings) : BaseIO Reuse := do
  let (watch?, state) ← if settings.watch then do
      match ← Watch.new settings.watchMaxNamed with
      | some w => pure (some w, "on")
      | none => pure (none, "unavailable")
    else pure (none, "off")
  return {watch?, state, kept := ← IO.mkRef none, build := ← IO.mkRef none, pending := ← IO.mkRef none,
          loads := ← IO.mkRef 0, stamps := ← Std.Mutex.new {}, cpus := ← cpuCount,
          stop := ← BackgroundStop.new, generation := ← IO.mkRef 0, background := ← IO.mkRef none,
          stoppedKeep := ← IO.mkRef false, keepStop := ← IO.mkRef none,
          startAt := ← IO.mkRef 0, stopWaitMs := ← IO.mkRef 0,
          dropMs := ← IO.mkRef 0, keptRef := ← IO.mkRef {}, startLock := ← Std.Mutex.new ()}

/-- Whether the process keeps results between builds. -/
public def Reuse.active (r : Reuse) : Bool := r.watch?.isSome

public def Reuse.requestStop (r : Reuse) : BaseIO Nat := do
  if r.active then r.stop.request else pure 0

/--
Waits until the walk and the check have stopped, and drops the kept store where the check has not ended. Records the
next build's `stopWaitMs`, from its stop request (`requestMs`, by the monotonic clock), or from the start of the work
that it stopped where that came later, to that work's stop, so that a build that queued behind another counts no part
of that build; and its `dropMs`, the drops that it waits for after the stop: those of a stopped keep and of the kept
store.
-/
public def Reuse.stopBackground (r : Reuse) (requestMs : Nat := 0) : BaseIO Unit := do
  let background? ← r.background.swap none
  if let some (task, _) := background? then IO.wait task
  let stoppedMs ← IO.monoMsNow
  let keep? ← r.keepStop.swap none
  let some w := r.watch? | return
  let mut stopWaitMs := 0
  let mut dropMs := 0
  if let some k := keep? then
    stopWaitMs := k.stopMs - max requestMs k.startMs
    dropMs := k.dropMs
  unless (← w.phase.get) == "on" do
    if let some (_, startMs) := background? then stopWaitMs := stopWaitMs + (stoppedMs - max requestMs startMs)
    let dropStart ← IO.monoMsNow
    r.kept.set none
    r.keptRef.set {}
    dropMs := dropMs + ((← IO.monoMsNow) - dropStart)
  r.stopWaitMs.set stopWaitMs
  r.dropMs.set dropMs

/-- Whether the keep of the last build stopped for a build that comes after it. -/
public def Reuse.keepStopped (r : Reuse) : BaseIO Bool :=
  return (← r.keepStop.get).isSome

/-- Adds the drop of the stopped keep's build's stores (`Server.endBuild`), from `startMs` by the monotonic clock to
now, to that keep's drops. -/
public def Reuse.noteStoreDrop (r : Reuse) (startMs : Nat) : BaseIO Unit := do
  let now ← IO.monoMsNow
  r.keepStop.modify (·.map fun k => {k with dropMs := k.dropMs + (now - startMs)})

/-- The watch's last setup time in milliseconds (`watchSetupMs`), where the watch is on and has been set up. -/
public def Reuse.setupMs? (r : Reuse) : BaseIO (Option Nat) := do
  let some w := r.watch? | return none
  w.setupMs?

/-- A new load of the workspace (`ws`): the kept results hold the old workspace's objects, so the next build is a
fallback (`first` at the process's first load, else `reload`), and the watches are those of `ws`. -/
public def Reuse.onLoad (r : Reuse) (ws : Workspace) : BaseIO Unit := do
  let some w := r.watch? | return
  r.kept.set none
  let loads ← r.loads.modifyGet fun n => (n, n + 1)
  r.pending.set (some (if loads == 0 then "first" else "reload"))
  w.setup ws

/-- A load that starts: the kept results, which hold the old workspace's objects, are dropped, so that a load that
fails leaves none, and the next build is a fallback (`reload`, unless `onLoad` gives `first`); the stamp files' baseline
starts again from the next build's observation. -/
public def Reuse.beforeLoad (r : Reuse) : BaseIO Unit := do
  unless r.active do return
  r.kept.set none
  r.stamps.atomically (set ({} : StampBaseline))
  if (← r.pending.get).isNone then r.pending.set (some "reload")

/-- The context of the watch's placement now: over the kept results, else the workspace alone. -/
def Reuse.ctxNow (r : Reuse) : BaseIO (PlaceIndex → PlaceCtx) := do
  let k? ← r.kept.get
  return placeCtx k?

/-- The drain of the process's timer and of a status query, under `startLock`. During a build it is the build's own
drain (`Build.drainIn`), so that an event that it reads before the build's next store hit still takes its units out of
the build's store. -/
public def Reuse.drain (r : Reuse) : BaseIO Unit := do
  let some w := r.watch? | return
  let go : BaseIO Unit := do
    if let some b ← r.build.get then
      b.walkLock.atomically (b.drainIn w)
    else
      discard <| w.drain (← r.ctxNow)
  r.startLock.atomically go

/-- The watch log of this build (`LAKE_RESIDENT_WATCH_LOG` in the client's environment), where it is set and lies in
no covered directory. -/
def watchLogFile? (w : Watch) (err : IO.FS.Stream) : BaseIO (Option FilePath) := do
  let some p ← envPath? "LAKE_RESIDENT_WATCH_LOG" | return none
  let p ← match ← (absolutePath p).toBaseIO with
    | .ok p => pure p
    | .error _ => pure p
  if ← w.covers p then
    discard <| (err.putStrLn s!"warning: LAKE_RESIDENT_WATCH_LOG ({p}) lies in a directory that the watch covers; \
      the process writes no watch log").toBaseIO
    return none
  return some p


/-- The names of the classes of `bits` (`named`, `target`, `linked`, `service`, `above`, `dropped`), in that order. -/
def classNames (bits : UInt8) : Array String :=
  #[(classNamed, "named"), (bitTarget, "target"), (bitLinked, "linked"), (bitService, "service"),
    (bitAbove, "above"), (bitDropped, "dropped")].filterMap fun (b, n) => if bits &&& b != 0 then some n else none

/-- The first reason of the classes `bits`, by precedence: `named`, `target`, `linked`, `service`, else `above`. -/
def firstReason (bits : UInt8) : String :=
  if bits &&& classNamed != 0 then "named"
  else if bits &&& bitTarget != 0 then "target"
  else if bits &&& bitLinked != 0 then "linked"
  else if bits &&& bitService != 0 then "service"
  else "above"

/-- Sets the record hooks of a build (or unsets them, with `none`). -/
def setRecordHooks (r? : Option BuildRecs) : BaseIO Unit := do
  registerHook.set <| r?.map fun r key job => r.jobs.atomically (addTo key job)
  remoteLineHook.set <| r?.map fun r key kind target o => r.lines.atomically (addTo key (kind, target, o))
  remoteStatHook.set <| r?.map fun r key f => r.stats.atomically (addTo key f)
  nativeHook.set <| r?.map fun r key a => r.natives.atomically (addTo key a)
  sourceStatHook.set <| r?.map fun r key md => r.sources.atomically (addTo key (SrcId.ofMetadata md))
  outputStatHook.set <| r?.map fun r key hashes linked => r.outputs.atomically (addTo key (hashes, linked))
  serviceHook.set <| r?.map fun r key => r.service.atomically (modify (key :: ·))

/-- `h`, which counts each of its calls in `calls?` (at a hit, at a miss) where that is set. -/
def countCalls (calls? : Option (IO.Ref (Nat × Nat))) (h : StoreHook) : StoreHook :=
  match calls? with
  | none => h
  | some calls => {
      hit := fun key ctx => do
        calls.modify fun (n, m) => (n + 1, m)
        h.hit key ctx
      miss := fun key => do
        calls.modify fun (n, m) => (n, m + 1)
        h.miss key }

/-- Unsets the hooks of the start of a build, of its store, of its stamp files and of its records, as in a new
process. -/
public def resetKeepHooks : BaseIO Unit := do
  buildStartHook.set none
  storeHook.set none
  stampOpenHook.set none
  stampWriteHook.set none
  setRecordHooks none

/-- The hook at the build store of build `b` (`storeHook`). A hit of a kept key that the build has not reached drains
the watch, takes out of the store the keys that the build has not reached of each unit that the drain names and of each
unit above it, and, where the key is still in the store, walks from it (`Build.walk`). A miss of a key that the store
held at the build's start marks it reached, so that no later drain selects it and no walk replays its kept records over
the job that the build creates (a drain that selected it before leaves that job, `eraseStartJobs`), and counts it where
no drain took it out (`refetchedKeys`). -/
def Reuse.hookFor (r : Reuse) (b : Build) : StoreHook where
  hit key ctx := do
    unless held b.start key do return
    if ← b.isReached key then return
    b.walkLock.atomically do
      if ← b.isReached key then return
      if let some w := r.watch? then b.drainIn w
      if held (← b.storeRef.get) key then b.walk key ctx
  miss key := do
    b.recs.ran.atomically (modify (key :: ·))
    if held b.start key then
      discard <| b.reach key
      unless (← b.dropped.get).contains key do b.refetched.modify (· + 1)

/-! ## The start of a build -/

/-- One `lstat`: the file's metadata, or none where it does not exist or cannot be read. -/
def lstat? (p : FilePath) : BaseIO (Option IO.FS.Metadata) := do
  return (← p.symlinkMetadata.toBaseIO).toOption

def candidateStat (memo : IO.Ref (PersistentHashMap FilePath (Option IO.FS.Metadata))) (p : FilePath) :
    BaseIO (Option IO.FS.Metadata) := do
  if let some md? := (← memo.get).find? p then return md?
  let md? ← lstat? p
  memo.modify fun old => if old.contains p then old else old.insert p md?
  return md?

def Build.stat (b : Build) : FilePath → BaseIO (Option IO.FS.Metadata) :=
  match b.candidateStats with
  | some memo => candidateStat memo
  | none => lstat?

/-- The kept results of `k`'s sources that differ from their `lstat` now (`readSourceStamp?`'s identity, a link count
above 1, or no regular file): the named units with their paths, and whether the read found the source with more than
one link, which makes its class `linked` rather than `named`. -/
def namedSources (k : Kept) : BaseIO (Array (Nat × FilePath × Bool)) := do
  let mut srcs : Array (Nat × FilePath × SrcId) := #[]
  for i in [0:k.units.size] do
    let u := k.units[i]!
    if u.keys > 0 then
      if let some (p, id) := u.src? then srcs := srcs.push (i, p, id)
  let found ← parallel srcs fun c => c.filterMapM fun (i, p, id) => do
    match ← lstat? p with
    | some md =>
      let now := SrcId.ofMetadata md
      if !now.file then return some (i, p, false)
      if !now.same id || now.links > 1 then return some (i, p, now.links > 1) else return none
    | none => return some (i, p, false)
  return found.flatten

/-- The observation of a build's stamp files before `openStamps` schedules their reads (`stampOpenHook`): one `lstat`
of each package's `source.stamps` and `outputs.stamps`, which the build's start adopts (`Reuse.begin`). -/
def Reuse.observeStamps (r : Reuse) (ws : Workspace) : BaseIO Unit := do
  let mut observed : Array (FilePath × StampStat) := #[]
  for pkg in ws.packages do
    for f in pkg.stampFiles do
      observed := observed.push (f, trustedStamp (← StampStat.of f))
  r.stamps.atomically (modify fun s => {s with observed})

/-- This process's write of a stamp file (`stampWriteHook`): the identity after it becomes the baseline only where the
write is this process's alone (`own`), the identity before it is the baseline, and no earlier write of this build failed
to advance it; else no later write of this build advances it, so that the next build's start names the package. -/
def Reuse.stampWritten (r : Reuse) (file : FilePath) (own : Option (StampStat × IO.FS.Metadata)) : BaseIO Unit :=
  r.stamps.atomically <| modify fun s =>
    let f := lexNorm file
    match own with
    | some (before, after) =>
      if !s.held.contains f && (s.ids[f]?).any (·.same (trustedStamp before)) then
        {s with ids := s.ids.insert f (trustedStamp (.found after))}
      else {s with held := s.held.insert f}
    | none => {s with held := s.held.insert f}

/-- The work of `Reuse.begin`, under `startLock`. -/
def Reuse.beginLocked (r : Reuse) (w : Watch) (storeRef : IO.Ref BuildStore) (ctx : BuildContext) : BaseIO Unit := do
  let ws := ctx.workspace
  let watchLog? ← watchLogFile? w (← IO.getStderr)
  let cfg := cfgView ctx.toBuildConfig
  let includes := includeHash ctx
  let ignored ← ignoredValues
  discard <| w.drain (← r.ctxNow)
  let rootReason? ← w.startBuild
  let mut named ← w.takeNamed
  if rootReason?.isSome then w.setup ws
  let mut prev? ← r.kept.modifyGet fun k => (k, none)
  let pending ← r.pending.modifyGet fun p => (p, none)
  let mut fallback? : Option String := none
  if let some p := pending then fallback? := some p
  else if rootReason?.isSome then fallback? := rootReason?
  else if (← w.phase.get) != "on" then fallback? := some (← w.phase.get)
  else if prev?.isNone then fallback? := some "first"
  else if let some f := named.fallback? then fallback? := some f
  if fallback?.isNone then
    if let some k := prev? then
      if ctx.outputsFile?.isSome || k.cfg != cfg || k.includes != includes || k.ignored != ignored then
        fallback? := some "options"
  -- The C compiler's identity (`CcIdentity.lean`), where the kept results hold a native key: a difference from the
  -- keeping build's is a fallback (`options`), since the compiler's files lie outside the watch
  let mut cc? : Option Hash := none
  if let some k := prev? then
    if fallback?.isNone && k.native then
      cc? ← ccIdentity ws.lakeEnv.lean.cc
      if cc?.isNone || cc? != k.cc? then fallback? := some "options"
  -- The stamp files: the observation before this build's reads, against the baseline, which it replaces; where the
  -- build's read of a file failed, the file's baseline is `unknown`
  let observed ← r.stamps.atomically (return (← get).observed)
  let mut stamps : Array (FilePath × StampStat × StampStat) := #[]
  for (f, s) in observed do
    let mut base := s
    if let some t := ctx.stamps.files[f]? then
      if (← IO.wait t).readError then base := .unknown
    stamps := stamps.push (lexNorm f, s, base)
  let stampsChanged ← r.stamps.atomically do
    let old ← get
    set ({ids := stamps.foldl (init := {}) fun m (f, _, base) => m.insert f base} : StampBaseline)
    return stamps.filterMap fun (f, s, _) => if (old.ids[f]?).any (·.same s) then none else some f
  -- The glob fallback, logged at each build: a library whose glob walks a directory below which the watch does not
  -- cover the hidden entries (a source root, or a directory under a hidden one) has its `modules` key named at each
  -- start
  let globFallbacks := globDirsOf ws true
  let logClasses (units : Array Json) : BaseIO Unit := do
    if watchLog?.isNone then return
    let globLines := globFallbacks.map fun (lib, d) =>
      Json.mkObj [("kind", "globFallback"), ("library", toJson lib.name.toString), ("dir", toJson d)]
    appendWatchLog watchLog? (globLines.push (Json.mkObj [("kind", "classes"), ("units", Json.arr units)]))
  let moduleOwners ← IO.mkRef (none : Option (Std.HashMap String Nat))
  let new (fallback? : Option String) (start keptStore : BuildStore) (prev? : Option Kept) (named : Named) :
      BaseIO Build := do
    let candidates := (← w.phase.get) != "on"
    let candidateStats ← if candidates then some <$> IO.mkRef {} else pure none
    let startAt ← r.startAt.get
    return {
      fallback?, ws, storeRef, start, keptStore, prev?, named, recs := ← BuildRecs.new,
      reached := ← Shards.new 64 {}, walkLock := ← Std.Mutex.new (), dropped := ← IO.mkRef {},
      namedDrops := ← IO.mkRef {}, drainNamed := ← IO.mkRef {}, moduleOwners, context := ctx, stop := r.stop,
      stopAt := ← IO.mkRef 0, stopMono := ← IO.mkRef 0, stopRequestAt := ← IO.mkRef 0,
      generation := ← r.generation.get, stopPoint := ← IO.mkRef none, holdKeep? := ← do
        let some text ← IO.getEnv "LAKE_RESIDENT_WATCH_HOLD_KEEP" | pure none
        match text.splitOn ":" with
        | point :: file => pure (some (point, FilePath.mk (":".intercalate file)))
        | _ => pure none
      candidates, candidateStats,
      keepStopped := ← r.stoppedKeep.swap false, invocation := ← remoteInvocationId.get,
      startAt, exitAt := ← IO.mkRef 0,
      stopWaitMs := ← r.stopWaitMs.get, dropMs := ← r.dropMs.get,
      refetched := ← IO.mkRef 0, hookCalls? := ← do
        let some "1" ← IO.getEnv "LAKE_RESIDENT_WATCH_COUNT_STORE_HOOK" | pure none
        some <$> IO.mkRef (0, 0)
      cfg, includes, cc?, ignored, summary := ← IO.mkRef none,
      pending? := ← watchLog?.mapM (PendingLog.new · startAt)
    }
  if fallback?.isSome then
    prev? := none
    r.keptRef.set {}
  let some k := prev? | do
    let b ← new fallback? {} {} none named
    r.build.set (some b)
    logClasses #[]
    setRecordHooks (some b.recs)
    -- No store hook: the empty start store holds no kept key to drain, walk or reach, and `Reuse.summary` reads the
    -- keys that ran from the build's store
    return
  let store := k.store
  let k := {k with store := {}}
  -- The source read: each kept module's source by `lstat` (`by: stat`)
  let srcRead ← namedSources k
  for (_, p, _) in srcRead do
    named ← w.nameByStat named p.toString
  -- Each stamp file that something other than this process wrote since the kept results: every kept module of its
  -- package, whose check reads it
  let modStamps : Array (BuildKey × Array FilePath) := if stampsChanged.isEmpty then #[] else
    k.units.filterMap fun u => do
      guard (u.isModule && u.keys > 0)
      let mod ← moduleOf? k.ws u.key
      return (u.key, mod.pkg.stampFiles.map lexNorm)
  for f in stampsChanged do
    let keys := modStamps.filterMap fun (key, files) => if files.contains f then some key else none
    named ← w.nameByStat named f.toString keys
  for (lib, d) in globFallbacks do
    named ← w.nameByStat named d #[.facet lib.key LeanLib.modulesFacet]
  let n := k.units.size
  let up := k.up
  let namedKeys := named.keys.toList.toArray
  let namedIdx ← k.namedUnits (k.cacheOwnersIn store moduleOwners) namedKeys named.cache named.dirs
  let mut isNamed := Array.replicate n false
  for i in namedIdx do
    if i < n then isNamed := isNamed.set! i true
  let mut srcLinked := Array.replicate n false
  for (i, _, linked) in srcRead do
    if i < n then
      if linked then srcLinked := srcLinked.set! i true else isNamed := isNamed.set! i true
  let namedNew : Std.HashSet BuildKey := namedKeys.foldl (init := {}) fun s key =>
    if k.unitIdx.contains key then s else s.insert key
  -- The seeds: a unit's own reasons, and its service mark where this build uses the service
  let serviceMarks := k.units.any fun u => u.keys > 0 && u.serviceMark
  let uses ← if serviceMarks then serviceUses ws ctx.toBuildConfig.noBuild else pure false
  let links ← w.links
  let bit (i : Nat) (s : UInt8) := k.units[i]!.seeds &&& s != 0
  let service (i : Nat) := bit i bitService || (uses && k.units[i]!.serviceMark)
  -- Each module that reads through a symbolic link that the walk recorded, and each library `modules` key where a
  -- directory that one of its globs walks is such a link, lies under one or holds one (`linked`)
  let linkPre := links.map (· ++ "/")
  let throughLink (p : String) : Bool := links.contains p || linkPre.any (p.startsWith ·)
  let mut linkSeed := srcLinked
  unless links.isEmpty do
    for i in [0:n] do
      let u := k.units[i]!
      if u.keys == 0 then continue
      if let some mod := moduleOf? k.ws u.key then
        if throughLink (lexNorm mod.leanFile).toString then linkSeed := linkSeed.set! i true
      else if let (.lib lib, f) := resolve k.ws u.key then
        if f == LeanLib.modulesFacet then
          if (globWalks lib).any fun (d, _) => throughLink d || links.any (·.startsWith (d ++ "/")) then
            linkSeed := linkSeed.set! i true
  let linkSeedNow := linkSeed
  let isNamedNow := isNamed
  let seeds := Array.ofFn (n := n) fun i =>
    isNamedNow[i.val]! || k.units[i.val]!.seeds != 0 || service i.val || linkSeedNow[i.val]!
  let dirty := closure up seeds
  let target := closure up (Array.ofFn (n := n) fun i => bit i.val bitTarget)
  let mut classes := Array.replicate n (0 : UInt8)
  let mut storeNow := store
  let mut lines : Array Json := #[]
  let logOn := watchLog?.isSome
  for i in [0:n] do
    let u := k.units[i]!
    unless dirty[i]! do continue
    let own : UInt8 := (if isNamed[i]! then classNamed else 0) ||| (if target[i]! then bitTarget else 0) |||
      (if bit i bitLinked || linkSeed[i]! then bitLinked else 0) ||| (if service i then bitService else 0) |||
      (if bit i bitDropped then bitDropped else 0)
    let above : UInt8 := if bit i bitAbove || (k.down u).any (fun j => dirty[j]!) || own == 0 then bitAbove else 0
    classes := classes.set! i (own ||| above)
    if logOn then
      lines := lines.push
        (Json.mkObj [("key", toJson u.key.toString), ("classes", toJson (classNames (own ||| above)))])
    if u.isModule then
      for f in classFacets do
        storeNow := storeNow.erase (.facet u.key f)
    else
      storeNow := storeNow.erase u.key
  if logOn then
    for key in namedNew do
      lines := lines.push (Json.mkObj [("key", toJson key.toString), ("classes", toJson #["named"])])
  storeRef.set storeNow
  logClasses lines
  let b ← new none storeNow store (some k) named
  let b := {b with up, dirty, classes, namedNew}
  r.build.set (some b)
  setRecordHooks (some b.recs)
  storeHook.set (some (countCalls b.hookCalls? (r.hookFor b)))

/--
The start of a build (`buildStartHook`, before the build's job starts): its drain, the watch's roots, its fallback, or
the store that it starts with, and its hooks. It holds `startLock` from its drain until it sets `build`, so that no
other drain reads an event between its take of the named paths and the build that would act on it.
-/
public def Reuse.begin (r : Reuse) (storeRef : IO.Ref BuildStore) (ctx : BuildContext) : BaseIO Unit := do
  buildStartHook.set none
  let some w := r.watch? | return
  r.startLock.atomically (r.beginLocked w storeRef ctx)

/-- Has the next build's start come through `Reuse.begin` (`Server.handling`), and its stamp files through
`Reuse.observeStamps` and `Reuse.stampWritten`. -/
public def Reuse.handling (r : Reuse) (generation : Nat) : BaseIO Unit := do
  r.generation.set generation
  r.startAt.set (← wallMs)
  if r.active then
    buildStartHook.set (some r.begin)
    stampOpenHook.set (some r.observeStamps)
    stampWriteHook.set (some r.stampWritten)

/-! ## A build's line -/

/-- Whether a key of the module unit `u` reaches a key of a kind that is never kept by a chain of the rows' fetches,
filled in against `snap` (the line's `target`), within `limit` rows. `memo` holds the rows that earlier calls of the
same summary filled in: a row depends only on the workspace, `branches`, `snap` and its key. -/
def reachesNeverKept (ws : Workspace) (branches : PersistentHashMap BuildKey Bool) (snap : BuildStore)
    (memo : IO.Ref (Std.HashMap BuildKey Fill)) (u : BuildKey) (limit := 4096) : BaseIO Bool := do
  let mut stack : Array BuildKey := classFacets.map (BuildKey.facet u ·)
  let mut seen : Std.HashSet BuildKey := {}
  while !stack.isEmpty && seen.size < limit do
    let key := stack.back!
    stack := stack.pop
    if seen.contains key then continue
    seen := seen.insert key
    let x ← match (← memo.get)[key]? with
      | some x => pure x
      | none => do
        let x ← fillRow ws branches snap key
        memo.modify (·.insert key x)
        pure x
    if x.lakefile then return true
    for f in x.keys do
      if (neverKept? f).isSome then return true
      unless seen.contains f do stack := stack.push f
  return false

/-- Whether a job ended `.ok`, not canceled, with an action of a replay or lower (`Build/Job/Basic.lean`). -/
def quiet (job : OpaqueJob) : BaseIO Bool := do
  unless ← IO.hasFinished job.task do return false
  match job.task.get with
  | .ok _ s => return !s.canceled && s.action ≤ .replay
  | .error .. => return false

/-- Whether a job made output: it ended with an action above a replay (an unpack, a fetch, a check, a build). -/
def madeOutput (job : OpaqueJob) : BaseIO Bool := do
  unless ← IO.hasFinished job.task do return false
  return job.task.get.state.action > .replay


def Build.keepGoing (b : Build) (point : String) : BaseIO Bool := do
  if (← b.stopPoint.get).isSome then return false
  if let some (held, file) := b.holdKeep? then
    if held == point then
      repeat
        if b.candidates && (← b.stop.stopped b.generation) then break
        if ← file.pathExists then break
        IO.sleep 10
  unless b.candidates do return true
  unless ← b.stop.stopped b.generation do return true
  let first ← b.stopPoint.modifyGet fun old => if old.isNone then (true, some point) else (false, old)
  if first then
    b.stopRequestAt.set (← b.stop.requestAt.get)
    b.stopAt.set (← wallMs)
    b.stopMono.set (← IO.monoMsNow)
  return false
/-- The watch's fields of the build that ran (at its end, before its `exit` frame), with each module's outcome: each
module that the build reached is `reused` (its unit was clean at the build's start and none of its kept keys ran),
`built` (a registered job of its unit made output) or `checked`, with the number of its kept keys whose function ran
and its first reason. -/
public def Reuse.summary (r : Reuse) (full := false) : BaseIO WatchLine := do
  let some b ← r.build.get | do
    let watch ← match r.watch? with
      | some w => w.phase.get
      | none => pure r.state
    return {watch, keepStopped := ← r.stoppedKeep.get}
  if let some s ← b.summary.get then return s.line
  -- The keys whose function ran: a build with no kept results sets no store hook (`Reuse.begin`), and its store, empty
  -- at its start, holds each key whose function gave a job
  let ran ← if b.prev?.isNone then
      pure (DPHashMap.foldl (fun ks key _ => key :: ks) [] (← b.storeRef.get))
    else b.recs.ran.atomically get
  if !full && b.prev?.isNone then
    let mut units : Std.HashSet BuildKey := {}
    for key in ran do
      let unit := unitKey key
      if unit matches .packageModule .. then units := units.insert unit
    return {watch := b.fallback?.getD "on", checkedModules := units.size, keepStopped := b.keepStopped}
  let watch := (b.fallback?.getD "on")
  -- The units whose keys ran, with the count of those that the kept store held; the units whose jobs made output
  let mut ranUnits : Std.HashMap BuildKey Nat := {}
  for key in ran do
    let u := unitKey key
    let n := if held b.keptStore key then 1 else 0
    ranUnits := ranUnits.insert u (ranUnits.getD u 0 + n)
  let mut built : Std.HashSet BuildKey := {}
  for (key, job) in ← b.recs.jobs.atomically get do
    if ← madeOutput job then built := built.insert (unitKey key)
  -- The units of the keys that a walk reached or a miss created
  let mut reachedUnits : Std.HashSet BuildKey := {}
  for m in b.reached.shards.toArray do
    for key in (← m.atomically get).toList do reachedUnits := reachedUnits.insert (unitKey key)
  let drainNamed ← b.drainNamed.get
  let classesOf (u : BuildKey) : UInt8 := match b.prev? with
    | some k => match k.unitIdx[u]? with
      | some i =>
        let c := b.classes.getD i 0
        -- A unit that a drain inside the build named
        if drainNamed.contains i then c ||| classNamed else c
      | none => if b.namedNew.contains u then classNamed else 0
    | none => 0
  -- Whether the kept store held a key of the unit at the build's start
  let keptAtStart (u : BuildKey) : Bool := b.prev?.any (·.holdsUnit u)
  let mut modules : Array ModuleOutcome := #[]
  let mut seen : Std.HashSet BuildKey := {}
  let branches := (b.prev?.map (·.cacheBranch)).getD {}
  let final ← b.storeRef.get
  let fills ← IO.mkRef ({} : Std.HashMap BuildKey Fill)
  let us := (ranUnits.toArray.map (·.1)) ++ reachedUnits.toArray
  for u in us do
    if full then
      unless ← b.keepGoing "modules" do return {watch, keepStopped := b.keepStopped}
    let .packageModule _ m := u | continue
    if seen.contains u then continue
    seen := seen.insert u
    let keysRun := ranUnits.getD u 0
    let mut cls := classesOf u
    -- `reused`: its unit was kept and clean at the build's start, and none of its kept keys ran (a key that the kept
    -- store did not hold, such as a facet fetched for the first time, does not count)
    let outcome :=
      if keptAtStart u && cls == 0 && keysRun == 0 then "reused"
      else if built.contains u then "built"
      else "checked"
    -- A module that the start did not class `named` or `target` (its unit held no kept key, or a drop inside the
    -- build took its keys) is `target` where its rows, filled in against the build's store, reach such a key
    if outcome != "reused" && b.prev?.isSome && cls &&& (classNamed ||| bitTarget) == 0 then
      if ← reachesNeverKept b.ws branches final fills u then cls := cls ||| bitTarget
    let reason? := if outcome == "reused" || b.prev?.isNone then none else some (firstReason cls)
    modules := modules.push {module := m, outcome, keysRun, reason?, target := cls &&& bitTarget != 0}
  modules := modules.qsort (·.module.toString < ·.module.toString)
  let mut units : Array (String × String) := #[]
  if let some k := b.prev? then
    for i in [0:k.units.size] do
      let u := k.units[i]!
      if u.isModule || !(b.dirty.getD i false) then continue
      units := units.push (u.key.toString, firstReason (b.classes.getD i 0))
  for key in b.namedNew do
    unless key matches .packageModule .. do units := units.push (key.toString, "named")
  let line : WatchLine := {
    watch, keepStopped := b.keepStopped, reusedModules := (modules.filter (·.outcome == "reused")).size
    checkedModules := (modules.filter (·.outcome != "reused")).size
    targetModules := (modules.filter (·.target)).size, refetchedKeys := ← b.refetched.get
  }
  b.summary.set (some {line, modules, units})
  return line

/-! ## The link record's reader -/

/-- A checked file whose link count is above Lake's own (`lake`) without the records: a candidate of the keep's read. -/
structure LinkCandidate where
  /-- The key of the unit whose checked file it is, for its candidate line. -/
  key : String := ""
  path : FilePath
  dev : UInt64
  ino : UInt64
  links : UInt64
  lake : UInt64
  /-- Its status-change time, in nanoseconds. -/
  ctime : Nat
  deriving Inhabited

/-- What the keep's read of the records found. -/
structure LinkReading where
  /-- For each candidate, whether its extra links are not all Lake's own, or the file changed after the last link that
  a record gives: it marks its key. -/
  linked : Array Bool := #[]
  /-- The records read. -/
  records : Nat := 0
  counted : Nat := 0
  notCounted : Nat := 0

/-- A name's line of a candidate's file, as the read keeps it. -/
structure NameLine where
  path : String
  pdev : Nat
  pino : Nat
  f : Nat
  /-- The record that holds it. -/
  record : Nat
  deriving Inhabited

/--
Rule 9's conditions on one name's line of a candidate, in order: the first that fails, or none where the name counts.
`id` is the candidate's device and inode, `pathMd` the name's `lstat` (device, inode), `dirMd` its directory's (device,
inode, status-change time), `own` the stamp line of the name's own flush for that directory and `latest` the
directory's latest stamp line.
-/
def nameFailed (id : Nat × Nat) (pathMd : Option (Nat × Nat)) (dirMd : Option (Nat × Nat × Nat)) (nl : NameLine)
    (own latest : Option LinkRecord.Stamp) : Option String := do
  let some (pd, pi) := pathMd | some "pathGone"
  if pd != id.1 || pi != id.2 then return "pathIdentity"
  let some (dd, di, dc) := dirMd | some "dirIdentity"
  if nl.pdev != dd || nl.pino != di then return "dirIdentity"
  let some s := own | some "noOwnStamp"
  if s.d != dd || s.i != di then return "ownStampIdentity"
  let some l := latest | some "noLatestStamp"
  if l.d != dd || l.i != di || l.c != dc then return "latestNotPresent"
  if l.k > nl.f then return "chainAfterName"
  if nl.f > l.f then return "latestBeforeName"
  none

/--
The keep's reader of the link records: where `cands` is not empty, reads every record in the cache's `links/`, its own
tree's included. For each candidate, each path that a line with the candidate's device and inode names, other than the
file's own and other than a cache entry (a name in `artifactDir`), is taken once. It counts where its `lstat` gives
that device and inode, its directory's gives the line's device and inode, the stamp line that the name's own flush
wrote for that directory gives that device and inode, and the directory's latest stamp line gives its present device,
inode and status-change time, with that line's `k` at most the name's `f` and its own `f` at least it. A candidate is
`linked` where its links are more than Lake's own plus that count, or where its status-change time is later than the
latest `c` that any record gives for its device and inode. A line that does not parse, and a record of another `v` or
that cannot be read, count nothing. With `pending?`, each candidate's line of the watch log goes to its pending file as
the read makes it.
-/
def readLinkRecords (cacheDir artifactDir : FilePath) (cands : Array LinkCandidate) (pending? : Option PendingLog)
    (stopped : BaseIO Bool := pure false) : BaseIO LinkReading := do
  if cands.isEmpty then return {}
  let artifactPrefix ← match ← (absolutePath artifactDir).toBaseIO with
    | .ok p => pure (p.toString ++ "/")
    | .error _ => pure (artifactDir.toString ++ "/")
  let mut ids : Std.HashSet (Nat × Nat) := {}
  for c in cands do ids := ids.insert (c.dev.toNat, c.ino.toNat)
  let dir := LinkRecord.recordDir cacheDir
  let entries ← match ← dir.readDir.toBaseIO with
    | .ok es => pure (es.qsort (·.fileName < ·.fileName))
    | .error _ => pure #[]
  let mut out : LinkReading := {}
  let mut byId : Std.HashMap (Nat × Nat) (Array NameLine) := {}
  let mut latestC : Std.HashMap (Nat × Nat) Nat := {}
  let mut ownStamps : Std.HashMap (Nat × String × Nat) LinkRecord.Stamp := {}
  let mut latestStamps : Std.HashMap (Nat × String) LinkRecord.Stamp := {}
  for e in entries do
    unless e.fileName.endsWith ".jsonl" && !e.fileName.endsWith ".dirs.jsonl" do continue
    let .ok bs ← (IO.FS.readBinFile e.path).toBaseIO | continue
    unless bs.validateUTF8 do continue
    let bounds := LinkRecord.lineBounds bs
    if (LinkRecord.headerAt? bs bounds).isNone then continue
    out := {out with records := out.records + 1}
    let record := out.records
    let base := (e.fileName.dropEnd 6).toString
    let mut wanted : Std.HashSet (String × Nat) := {}
    for (lo, hi) in bounds[1:] do
      if ← stopped then return {}
      let some (p, nums?) := LinkRecord.nameOf? bs lo hi | continue
      let some (d, i, pd, pi, c, f) := nums? | continue
      unless ids.contains (d, i) do continue
      latestC := latestC.insert (d, i) (max c (latestC.getD (d, i) 0))
      byId := byId.insert (d, i) ((byId.getD (d, i) #[]).push {path := p, pdev := pd, pino := pi, f, record})
      wanted := wanted.insert (LinkRecord.dirOf p, f)
    if wanted.isEmpty then continue
    let dls ← match ← (IO.FS.readFile (dir / s!"{base}.dirs.jsonl")).toBaseIO with
      | .ok t => pure (LinkRecord.textLines t)
      | .error _ => pure #[]
    if (LinkRecord.headerOf dls).isNone then continue
    let (latest, byFlush) := LinkRecord.readStamps dls
    for (ds, f) in wanted do
      if let some s := byFlush[(ds, f)]? then ownStamps := ownStamps.insert (record, ds, f) s
      if let some s := latest[ds]? then latestStamps := latestStamps.insert (record, ds) s
  let mut dirMds : Std.HashMap String (Option (Nat × Nat × Nat)) := {}
  let mut linked : Array Bool := #[]
  for c in cands do
    let id := (c.dev.toNat, c.ino.toNat)
    let own ← match ← (absolutePath c.path).toBaseIO with
      | .ok p => pure p.toString
      | .error _ => pure c.path.toString
    let mut byPath : Std.HashMap String (Array NameLine) := {}
    let mut order : Array String := #[]
    for nl in byId.getD id #[] do
      if nl.path == own || nl.path.startsWith artifactPrefix then continue
      unless byPath.contains nl.path do order := order.push nl.path
      byPath := byPath.insert nl.path ((byPath.getD nl.path #[]).push nl)
    let mut counted := 0
    let mut nameJsons : Array Json := #[]
    for p in order do
      if ← stopped then return {}
      let nls := byPath.getD p #[]
      let ds := LinkRecord.dirOf p
      let dirMd ← match dirMds[ds]? with
        | some m => pure m
        | none => do
          let m := (← lstat? (FilePath.mk ds)).map fun dm =>
            (dm.device.toNat, dm.inode.toNat, timeNs dm.statusChanged)
          dirMds := dirMds.insert ds m
          pure m
      let pathMd := (← lstat? (FilePath.mk p)).map fun md =>
        (md.device.toNat, md.inode.toNat)
      let mut pathCounted := false
      for nl in nls do
        let ownS := ownStamps[(nl.record, ds, nl.f)]?
        let latestS := latestStamps[(nl.record, ds)]?
        let failed := nameFailed id pathMd dirMd nl ownS latestS
        if failed.isNone then pathCounted := true
        if pending?.isSome then
          let ownJ := match ownS with
            | some s => Json.mkObj [("f", toJson s.f), ("d", toJson s.d), ("i", toJson s.i), ("c", toJson s.c)]
            | none => Json.null
          let latestJ := match latestS with
            | some l => Json.mkObj [("f", toJson l.f), ("k", toJson l.k)]
            | none => Json.null
          nameJsons := nameJsons.push (Json.mkObj [("path", toJson p), ("f", toJson nl.f), ("own", ownJ),
            ("latest", latestJ), ("counted", toJson failed.isNone), ("failed", (failed.map toJson).getD Json.null)])
      if pathCounted then
        counted := counted + 1
        out := {out with counted := out.counted + 1}
      else out := {out with notCounted := out.notCounted + 1}
    if let some p := pending? then
      p.push (Json.mkObj [("kind", "candidate"), ("path", toJson own), ("key", toJson c.key),
        ("names", Json.arr nameJsons)])
    let changed := match latestC[id]? with
      | some lc => c.ctime > lc
      | none => true
    linked := linked.push (c.links.toNat > c.lake.toNat + counted || changed)
  if let some p := pending? then p.flush
  return {out with linked}

/-! ## The keep -/

/-- The checked files of a unit whose link count is above the count that Lake itself makes, without the records (the
candidates of the keep's read of the link records). -/
def candidate (p : FilePath) (md : IO.FS.Metadata) (lake : UInt64) : Array LinkCandidate :=
  if md.numLinks ≤ lake then #[] else
    #[{path := p, dev := md.device, ino := md.inode, links := md.numLinks, lake, ctime := timeNs md.statusChanged}]

/-- The candidates among an output at `file` and its cache entry `entry?`: Lake's own count of the output is 2 where it
is its cache entry (the same device and inode, `isCacheEntry`), else 1 (the artifact cache is off, or holds a copy);
a cache entry that is another file is a checked file of its own, of count 1. -/
def outputLinked (file : FilePath) (entry? : Option FilePath)
    (stat : FilePath → BaseIO (Option IO.FS.Metadata) := lstat?) : BaseIO (Array LinkCandidate) := do
  let md? ← stat file
  let entry := entry?.getD file
  if entry == file then
    return match md? with
      | some md => candidate file md 1
      | none => #[]
  let e? ← stat entry
  match md?, e? with
  | some md, some e =>
    if e.device == md.device && e.inode == md.inode then return candidate file md 2
    return candidate file md 1 ++ candidate entry e 1
  | some md, none => return candidate file md 1
  | none, some e => return candidate entry e 1
  | none, none => return #[]

/-- The link candidates of a module's elaboration and IR artifacts. Lake's own output stats replace the keep's
stats where they counted those files; the remaining stats also identify pre-on candidates for the background check. -/
def moduleLinked (ws : Workspace) (store : BuildStore) (mod : Module)
    (lakeStat? : Option (Bool × Array (FilePath × IO.FS.Metadata × UInt64)))
    (stat : FilePath → BaseIO (Option IO.FS.Metadata) := lstat?) : BaseIO (Array LinkCandidate) := do
  let cache := ws.lakeCache
  let mut out : Array LinkCandidate := #[]
  if let some (_, fs) := lakeStat? then
    for (p, md, lake) in fs do
      out := out ++ candidate p md lake
  let some job := store.getInfo? mod.elabArts | return out
  let some arts ← resultIn? store mod.elabArts | return out
  let outs := elabOutputs arts
  unless lakeStat?.isSome do
    for a in outs do
      out := out ++ (← outputLinked a.path (some (cache.artifactDir / a.descr.relPath)) stat)
  unless lakeStat?.any (·.1) do
    for a in outs do
      let entry := cache.artifactDir / a.descr.relPath
      if a.path == entry then continue
      let hashFile := FilePath.mk (a.path.toString ++ ".hash")
      if let some h ← stat hashFile then
        out := out ++ candidate hashFile h 1
  let mut files := #[mod.traceFile]
  if ← IO.hasFinished job.task then
    files := files.push (cache.outputsFile mod.pkg.cacheScope job.task.get.state.trace.hash)
  if let some ir ← resultIn? store mod.irArts then
    for a in elabOutputs ir do
      if outs.any (·.path == a.path) then continue
      let entry := cache.artifactDir / a.descr.relPath
      out := out ++ (← outputLinked a.path (some entry) stat)
      if a.path != entry then
        let hashFile := FilePath.mk (a.path.toString ++ ".hash")
        if let some md ← stat hashFile then out := out ++ candidate hashFile md 1
    files := files.push mod.irTraceFile
    if let some irJob := store.getInfo? mod.irArts then
      files := files.push (cache.outputsFile mod.pkg.cacheScope irJob.getTrace.hash)
  for p in files do
    if let some md ← stat p then
      out := out ++ candidate p md 1
  return out

/-- The candidates among a native key's checked files: its file and its cache entry, which its trace names (without a
trace that names one, the file alone, of count 1), its trace, its `.hash` and its cache mapping, of the trace's input
hash. -/
def nativeLinked (ws : Workspace) (store : BuildStore) (key : BuildKey)
    (stat : FilePath → BaseIO (Option IO.FS.Metadata) := lstat?) : BaseIO (Array LinkCandidate) := do
  let some file ← nativeFileOf ws store key | return #[]
  let cache := ws.lakeCache
  let traceFile := nativeTraceFile file
  let data? ← traceData traceFile
  let entry? := data?.bind fun d => (SavedTrace.ok d).artifactDescr?.map (cache.artifactDir / ·.relPath)
  let mut out ← outputLinked file entry? stat
  let mut files := #[traceFile, FilePath.mk (file.toString ++ ".hash")]
  if let some d := data? then
    if let some pkg := pkgOf? ws key then files := files.push (cache.outputsFile pkg.cacheScope d.depHash)
  for p in files do
    if let some md ← stat p then
      out := out ++ candidate p md 1
  return out

/-- Whether a key is native: kept results that hold one fall back (`options`) where the C compiler's identity
differs. -/
def isNative : BuildKey → Bool
  | .facet _ f => f == Module.coExportFacet || f == Module.coNoExportFacet || f == Module.bcoFacet ||
    f == Module.dynlibFacet || f == LeanLib.staticFacet || f == LeanLib.staticExportFacet ||
    f == LeanLib.sharedFacet || f == LeanExe.exeFacet
  | _ => false

/-- What the keep computes of one unit that the build ran. -/
structure UnitFill where
  key : BuildKey
  /-- The other units that its rows fetch, directly or through keys that the store does not hold. -/
  down : Array BuildKey := #[]
  seeds : UInt8 := 0
  /-- Its kept keys whose filled-in row fetches a memoized key that the store does not hold, each with that key. -/
  mismatch : Array (BuildKey × BuildKey) := #[]
  /-- The keys of other units that its kept keys' rows fetch, which the kept store must hold (seed `above`). -/
  fetched : Array BuildKey := #[]
  /-- Whether the build's store does not hold one of `fetched`. -/
  above : Bool := false
  links : Array LinkCandidate := #[]
  src? : Option (FilePath × SrcId) := none
  /-- The dependencies' `extraDep` keys whose rows the fill filled (the watch log's `buildCache`). -/
  caches : Array BuildKey := #[]

/-- The index of a keep's fills (`ModIndex`): the module of each of `units` that is a module's unit, and the modules of
each name that the header of one of them imports, each found once, on Lake's thread pool. -/
def moduleIndex (cpus : Nat) (ws : Workspace) (store : BuildStore) (units : Array BuildKey) : BaseIO ModIndex := do
  let found ← parallelCpus cpus units fun c => do
    let mut mods : Array (BuildKey × Module) := #[]
    let mut names : Std.HashSet Name := {}
    for u in c do
      let some mod := moduleOf? ws u | continue
      mods := mods.push (u, mod)
      if let some header ← headerIn? store mod then
        for imp in header.imports do names := names.insert imp.module
    return (mods, names.toArray)
  let mut units : Std.HashMap BuildKey Module := {}
  let mut names : Std.HashSet Name := {}
  for (mods, ns) in found do
    for (u, mod) in mods do units := units.insert u mod
    for n in ns do names := names.insert n
  let lists ← parallelCpus cpus names.toArray fun c => do
    let mut out : Array (Name × Array Module) := #[]
    for n in c do out := out.push (n, ws.findModules n)
    return out
  let mut byName : Std.HashMap Name (Array Module) := {}
  for c in lists do
    for (n, ms) in c do byName := byName.insert n ms
  return {units, byName}

/-- The grouped hook records. Lists keep each key's hook order without a reversal or a second pass over its records:
the input is newest first, and each entry is consed onto its key's list. Sources and outputs keep the newest entry, as
a map whose later writes replace earlier ones gives. These maps are built on the keep's own thread before any fill task
reads them. -/
structure RecsSnap where
  jobs : Std.HashMap BuildKey (List OpaqueJob) := {}
  lines : Std.HashMap BuildKey (List (String × String × RemoteOutcome)) := {}
  stats : Std.HashMap BuildKey (List (RemoteStats → RemoteStats)) := {}
  natives : Std.HashMap BuildKey (List NativeArtifact) := {}
  sources : Std.HashMap BuildKey SrcId := {}
  outputs : Std.HashMap BuildKey (Bool × Array (FilePath × IO.FS.Metadata × UInt64)) := {}
  service : Std.HashSet BuildKey := {}

def groupRecords (xs : List (BuildKey × α)) : Std.HashMap BuildKey (List α) := Id.run do
  let mut out : Std.HashMap BuildKey (List α) := {}
  for (key, a) in xs do
    out := out.insert key (a :: out.getD key [])
  return out

def groupLatest (xs : List (BuildKey × α)) : Std.HashMap BuildKey α := Id.run do
  let mut out : Std.HashMap BuildKey α := {}
  for (key, a) in xs do
    unless out.contains key do out := out.insert key a
  return out

def BuildRecs.snap (r : BuildRecs) : BaseIO RecsSnap := do
  let jobs := groupRecords (← r.jobs.atomically (modifyGet fun xs => (xs, [])))
  let lines := groupRecords (← r.lines.atomically (modifyGet fun xs => (xs, [])))
  let stats := groupRecords (← r.stats.atomically (modifyGet fun xs => (xs, [])))
  let natives := groupRecords (← r.natives.atomically (modifyGet fun xs => (xs, [])))
  let sources := groupLatest (← r.sources.atomically (modifyGet fun xs => (xs, [])))
  let outputs := groupLatest (← r.outputs.atomically (modifyGet fun xs => (xs, [])))
  let mut service : Std.HashSet BuildKey := {}
  for key in ← r.service.atomically (modifyGet fun xs => (xs, [])) do
    service := service.insert key
  return {jobs, lines, stats, natives, sources, outputs, service}

/-- Whether `key` is a package's `extraDep`, whose row reads the build-cache branch (`cacheBranch?`). -/
@[inline] def isPkgExtraDep : BuildKey → Bool
  | .facet (.package _) f => f == Package.extraDepFacet
  | _ => false

/-- The chain from `f`, a key that the store does not hold: the units of the keys that the rows on it fetch, whether
one of those rows fetches a key of a kind that is never kept (`target`), and the packages' `extraDep` keys whose rows it
filled. It goes on through each key that the store does not hold unless that key's unit has a fill of its own
(`filled`). A unit's own keys end the chain (a module's unit that is filled, or a held key), so the result is the same
for every unit that reaches `f`, less that unit itself. -/
def chainFrom (ws : Workspace) (branches : PersistentHashMap BuildKey Bool) (store : BuildStore) (idx : ModIndex)
    (filled : BuildKey → Bool) (f : BuildKey) : BaseIO (Array BuildKey × Bool × Array BuildKey) := do
  let mut units : Std.HashSet BuildKey := {}
  let mut target := false
  let mut caches : Array BuildKey := #[]
  let mut seen : Std.HashSet BuildKey := ({} : Std.HashSet BuildKey).insert f
  let mut chain := #[f]
  while !chain.isEmpty do
    let key := chain.back!
    chain := chain.pop
    if isPkgExtraDep key then caches := caches.push key
    let x ← fillRow ws branches store key none idx
    if x.lakefile then target := true
    for g in x.keys do
      if (neverKept? g).isSome then
        target := true
        continue
      let v := unitKey g
      units := units.insert v
      if !held store g && !seen.contains g && !filled v then
        seen := seen.insert g
        chain := chain.push g
  return (units.toArray, target, caches)

/--
The rows of unit `u`, filled in against `store` as the build left it: the row of each of its keys (a module's own unit:
every facet but its link keys, held or not; any other unit: its key); for each key that a row fetches, a key of a kind
that is never kept gives `target`, any other key an edge to its unit, and where the store does not hold the key, the
chain goes on through its row unless the key's unit has a fill of its own (`filled`); each chain is walked once per
keep and shared between the units that reach it (`chain`, behind a memo). With `again` (*fill again*), only the rows:
the unit's `linked` mark and source identity stand.
-/
def fillUnit (ws : Workspace) (branches : PersistentHashMap BuildKey Bool) (store : BuildStore) (r : RecsSnap)
    (idx : ModIndex) (filled : BuildKey → Bool)
    (chain : BuildKey → BaseIO (Array BuildKey × Bool × Array BuildKey)) (again : Bool) (u : BuildKey)
    (stat : FilePath → BaseIO (Option IO.FS.Metadata)) :
    BaseIO UnitFill := do
  let mod? : Option Module := match idx.units[u]? with
    | some mod => some mod
    | none => moduleOf? ws u
  let keys : Array BuildKey := if mod?.isSome then classFacets.map (BuildKey.facet u ·) else #[u]
  let hint := mod?.map (u, ·)
  let mut seeds : UInt8 := 0
  let mut mismatch : Array (BuildKey × BuildKey) := #[]
  let mut fetched : Array BuildKey := #[]
  let mut above := false
  let mut down : Std.HashSet BuildKey := Std.HashSet.emptyWithCapacity 64
  let mut seen : Std.HashSet BuildKey := {}
  let mut starts : Array BuildKey := #[]
  let mut caches : Array BuildKey := if isPkgExtraDep u then #[u] else #[]
  for key in keys do
    let x ← fillRow ws branches store key hint idx
    if x.lakefile then seeds := seeds ||| bitTarget
    let heldKey := held store key
    for f in x.keys do
      let row? := rowOf? f
      if (neverKeptRow? row?).isSome then
        seeds := seeds ||| bitTarget
        continue
      let v := unitKeyRow f row?
      if v == u then
        if heldKey && !held store f then mismatch := mismatch.push (key, f)
        continue
      let heldF := held store f
      if heldKey then
        fetched := fetched.push f
        if !heldF then
          mismatch := mismatch.push (key, f)
          above := true
      down := down.insert v
      if !heldF && !seen.contains f && !filled v then
        seen := seen.insert f
        starts := starts.push f
  for f in starts do
    let (vs, target, cs) ← chain f
    caches := caches ++ cs
    if target then seeds := seeds ||| bitTarget
    for v in vs do
      if v != u then down := down.insert v
  let mut out : UnitFill := {key := u, down := down.toArray, seeds, mismatch, fetched, above, caches}
  if again then return out
  if let some mod := mod? then
    out := {out with links := (← moduleLinked ws store mod r.outputs[u]? stat)}
    for key in keys do
      if isNative key && held store key then
        out := {out with links := out.links ++ (← nativeLinked ws store key stat)}
  else if isNative u then
    out := {out with links := (← nativeLinked ws store u stat)}
  if let some mod := mod? then
    if let some id := r.sources[u]? then
      out := {out with src? := some (mod.leanFile, id)}
      if id.links > 1 then
        let c : LinkCandidate :=
          {path := mod.leanFile, dev := id.dev, ino := id.ino, links := id.links, lake := 1, ctime := timeNs id.ctime}
        out := {out with links := out.links.push c}
    -- Seed `service`: a module whose kept line has no service record with the usage cutoff on, which a build that uses
    -- the service would send to it (`needServiceRecord`)
    if ws.lakeEnv.remoteExec?.isSome && ws.lakeEnv.usageCutoff then
      if let some ls := r.lines[mkey mod Module.elabArtsFacet]? then
        if ls.any (·.2.2.action?.isNone) then out := {out with seeds := out.seeds ||| bitService}
  return out

/-- The keep's figures, for the watch log. -/
structure KeepStats where
  tableMismatch : Nat := 0
  /-- Each kept key of `tableMismatch` with a key that its filled-in row fetches and the store does not hold. -/
  mismatches : Array Json := #[]
  /-- The build-cache branch of each dependency's `extraDep` that the keep filled. -/
  buildCache : Array (String × String) := #[]
  candidates : Nat := 0
  reading : LinkReading := {}
  linkedUnits : Nat := 0

/-- One chunk of the keep's pass over the build's store (`ClassPass`): its entries, each with its unit and whether it
is of a kind that is never kept; the keys that ran (the build's start did not hold them as the same job); the units of
those of a kind that is kept, with those whose keys the process keeps none of (a key that failed, was canceled or made
output, a promoted or untraced service result). -/
structure ClassPass where
  entries : Array (BuildKey × OpaqueJob)
  info : Array (BuildKey × Bool)
  ran : Array (BuildKey × OpaqueJob)
  units : Std.HashSet BuildKey
  bad : Array BuildKey

def candidateFiles (k : Kept) (u : KUnit) : BaseIO (Array FilePath) := do
  let mut files : Array FilePath := #[]
  if let some mod := moduleOf? k.ws u.key then
    files := #[mod.traceFile, mod.irTraceFile]
    let artifacts : Array (Option ModuleOutputArtifacts) :=
      #[← resultIn? k.store mod.elabArts, ← resultIn? k.store mod.irArts]
    for arts? in artifacts do
      if let some arts := arts? then
        for a in elabOutputs arts do
          files := files.push a.path |>.push (FilePath.mk (a.path.toString ++ ".hash"))
          files := files.push (k.ws.lakeCache.artifactDir / a.descr.relPath)
    let hashes := #[(k.store.getInfo? mod.elabArts).map (·.getTrace.hash),
      (k.store.getInfo? mod.irArts).map (·.getTrace.hash)]
    for hash? in hashes do
      if let some hash := hash? then files := files.push (k.ws.lakeCache.outputsFile mod.pkg.cacheScope hash)
  let keys := if u.isModule then classFacets.map (.facet u.key ·) |>.filter isNative else #[u.key].filter isNative
  for key in keys do
    if let some file ← nativeFileOf k.ws k.store key then
      let trace := nativeTraceFile file
      files := files.push file |>.push trace |>.push (FilePath.mk (file.toString ++ ".hash"))
      if let some metadata ← traceData trace then
        if let some descr := (SavedTrace.ok metadata).artifactDescr? then
          files := files.push (k.ws.lakeCache.artifactDir / descr.relPath)
        if let some pkg := pkgOf? k.ws key then
          files := files.push (k.ws.lakeCache.outputsFile pkg.cacheScope metadata.depHash)
  return files

def Build.candidateIdentities (b : Build) (k : Kept) : BaseIO Kept := do
  unless b.candidates do return k
  let some stats := b.candidateStats | return k
  let stats ← stats.get
  let mut candidates : Std.HashMap BuildKey (Array (FilePath × SrcId)) := {}
  for unit in k.units do
    unless ← b.keepGoing "identities" do return k
    if unit.keys == 0 then continue
    let mut ids : Array (FilePath × SrcId) := #[]
    let mut seen : Std.HashSet FilePath := {}
    for file in ← candidateFiles k unit do
      if seen.contains file then continue
      seen := seen.insert file
      if let some (some md) := stats.find? file then ids := ids.push (file, SrcId.ofMetadata md)
    candidates := candidates.insert unit.key ids
  return {k with candidates}

def compareModules (a b : Array Module) : Bool :=
  a.size == b.size && (a.zip b).all (fun (a, b) => a.name == b.name && a.pkg.keyName == b.pkg.keyName)

def comparePackages (a b : Array Package) : Bool :=
  a.size == b.size && (a.zip b).all (fun (a, b) => a.keyName == b.keyName)

def compareUnit (_ _ : Unit) : Bool := true

def compareImportInfo (a b : ModuleImportInfo) : Bool :=
  #[a.trace, a.transTrace, a.metaTransTrace, a.allTransTrace, a.legacyTransTrace, a.irSigTrace, a.irSigTransTrace].map
    (·.hash) ==
  #[b.trace, b.transTrace, b.metaTransTrace, b.allTransTrace, b.legacyTransTrace, b.irSigTrace, b.irSigTransTrace].map
    (·.hash)

def compareLinkInfo (a b : ModuleLinkInfo) : Bool :=
  a.args == b.args && a.objs == b.objs && reprStr a.libs == reprStr b.libs

unsafe def compareResultImpl (fn : Name) (a b : Opaque) : Bool :=
  if fn == `Lake.Resident.compareModules then compareModules a.cast b.cast
  else if fn == `Lake.Resident.comparePackages then comparePackages a.cast b.cast
  else if fn == `Lake.Resident.compareUnit then compareUnit a.cast b.cast
  else if fn == `Lake.Resident.compareImportInfo then compareImportInfo a.cast b.cast
  else if fn == `Lake.Resident.compareLinkInfo then compareLinkInfo a.cast b.cast
  else false

@[implemented_by compareResultImpl]
opaque compareResult (fn : Name) (a b : Opaque) : Bool

/--
Whether the background check keeps a key, from the rerun of its function in check-only mode (`rerun`) and the kept job's
result (`kept`): the rerun ended `.ok`, with no cancellation, no request to rebuild and no action above a replay; it
fetched no key that the kept store does not hold (`missing`); the kept job ended `.ok`; their traces have the same hash
and modification time; and the key's row (`row?`) compares their results by its function, or compares by trace.
-/
public def keepAfterRerun (row? : Option KeepRow) (missing : Bool) (kept rerun : JobResult Opaque) : Bool :=
  match rerun, kept with
  | .ok value state, .ok previous previousState =>
    !(state.canceled || state.wantsRebuild || state.action > .replay) && !missing &&
      state.trace.hash == previousState.trace.hash && state.trace.mtime == previousState.trace.mtime &&
      match row? with
      | some row =>
        match row.compare with
        | KeepComparison.result fn => compareResult fn previous value
        | KeepComparison.trace => true
      | none => false
  | _, _ => false

def infoOf? (ws : Workspace) (key : BuildKey) : Option BuildInfo :=
  match resolve ws key with
  | (.mod mod, f) => some (mod.facetCore f)
  | (.lib lib, f) => some (lib.facetCore f)
  | (.pkg pkg, f) => some (pkg.facetCore f)
  | (.exe exe, f) => some (exe.facetCore f)
  | _ => none

def runFacet (info : BuildInfo) : FetchM OpaqueJob := do
  match info with
  | .facet _ kind data facet =>
    let some config := (← getWorkspace).findFacetConfig? facet | error "unknown facet"
    if h : config.kind = kind then
      return (← config.fetchFn (cast (by simp [h]) data)).toOpaque
    else error "facet kind mismatch"
  | .target .. => error "check-only mode cannot run a custom target"

-- Each fetch of a rerun is guarded and stacked as `recFetchAcyclic` guards and stacks a build's, kept keys included
partial def checkFetch (k : Kept) (stop : BackgroundStop) (generation : Nat) (missing : IO.Ref Bool) :
    IndexBuildFn RecBuildM := fun info => guardCycle info.key do
  if ← stop.stopped generation then error "background check stopped"
  if let some job := k.store.get? info.key then return job
  match hinfo : info with
  | .facet _ kind data facet =>
    if let some config := k.ws.findFacetConfig? facet then
      if !config.memoize then
        if h : config.kind = kind then
          let stack ← getCallStack
          let job ← EquipT.run (config.fetchFn (cast (by simp [h]) data)) fun i =>
            withCallStack stack (checkFetch k stop generation missing i)
          return cast (by simp [hinfo, BuildInfo.key, BuildData]) job
    missing.set true
    error "background check fetched a key absent from the kept store"
  | .target .. =>
    missing.set true
    error "background check fetched a custom target"

def waitCheckJobs (jobs : JobQueue) : BaseIO Unit := do
  repeat
    let pending ← jobs.swap []
    if pending.isEmpty then return
    for job in pending do discard <| IO.wait job.task

def checkKey (k : Kept) (ctx : BuildContext) (store : IO.Ref BuildStore)
    (stop : BackgroundStop) (generation : Nat) (key : BuildKey) : BaseIO Bool := do
  try
    if ← stop.stopped generation then return false
    let some old := k.store.get? key | return false
    let some info := infoOf? k.ws key | return false
    let missing ← IO.mkRef false
    -- As a build fetches the key as a root (`recFetchAcyclic`): the key on the call stack, and each fetch of its
    -- function made with that stack. A function that names its target from the stack, as the artifact cache's lookup
    -- does (`currentRemoteCacheTarget`), reads it there
    let result ← (runFacet info).toFn (fun i => withCallStack [key] (checkFetch k stop generation missing i)) none
      [key] store ctx {}
    let .ok job _ := result | return false
    let result ← IO.wait job.task
    let kept : JobResult Opaque := match old.task.get with
      | .ok previous s => .ok (Opaque.mk previous) s
      | .error e s => .error e s
    return keepAfterRerun (rowOf? key) (← missing.get) kept result
  finally
    waitCheckJobs ctx.registeredJobs

public def Reuse.check (r : Reuse) (generation : Nat) (log? : Option FilePath) : BaseIO Unit := do
  unless r.active do return
  let some k ← r.kept.get | return
  let invocation := [("invocation", toJson k.invocation)]
  watchMoment log? "check" "start" invocation
  -- `nostop:<file>` keeps the hold through a stop, so that a test can tell an exit from a join on the check
  let hold? := (← envPath? "LAKE_RESIDENT_WATCH_HOLD_CHECK").map fun path =>
    match path.toString.splitOn ":" with
    | "nostop" :: file => (FilePath.mk (":".intercalate file), false)
    | _ => (path, true)
  checkOnly.set true
  restoreCcIdentity k.ccInputs
  let jobs ← mkJobQueue
  let ctx ← mkBuildContext k.ws {k.config with cancelTk? := none, outputsFile? := none} jobs
  -- The check runs no `Workspace.startBuild`, which makes the build's module and native state cells
  let ctx := {ctx with
    stamps := ← openStamps (k.ws.packages.map (·.buildDir))
    moduleBuildState? := some (← Std.Mutex.new none)
    nativeBuildState? := some (← Std.Mutex.new none)}
  -- A kept key that a rerun fetches comes from the store without running, so its native artifacts go in here, as the
  -- keeping build had them: a native link checks for its objects' artifacts (`nativeArtifact?`)
  for (_, recs) in k.recs do
    for a in recs.natives do registerNativeArtifactIn ctx a
  let finish : BaseIO Unit := do
    discard <| IO.wait ctx.digestLog.loaded
    for (_, task) in ctx.stamps.files do discard <| IO.wait task
    checkOnly.set false
  let keys := DPHashMap.foldl (fun out key _ => out.push key) #[] k.store
  let results ← parallelCpus r.cpus keys fun chunk => do
    let ctx := {ctx with registeredJobs := ← mkJobQueue}
    let mut results := #[]
    for key in chunk do
      if ← r.stop.stopped generation then break
      results := results.push (← checkKey k ctx r.keptRef r.stop generation key)
    return results
  if ← r.stop.stopped generation then
    finish
    watchMoment log? "check" "stopped" invocation
    return
  let results := results.flatten
  let mut bad := Array.replicate k.units.size false
  for i in [0:keys.size] do
    unless results[i]! do
      if let some unit := k.unitIdx[unitKey keys[i]!]? then bad := bad.set! unit true
  for (key, files) in k.candidates do
    for (file, id) in files do
      if ← r.stop.stopped generation then break
      let same := (← lstat? file).any fun md => id.same (SrcId.ofMetadata md)
      unless same do
        if let some unit := k.unitIdx[key]? then bad := bad.set! unit true
  if let some (file, stops) := hold? then
    repeat
      if stops && (← r.stop.stopped generation) then break
      if ← file.pathExists then break
      IO.sleep 10
  finish
  if ← r.stop.stopped generation then
    watchMoment log? "check" "stopped" invocation
    return
  let dropped := closure k.up bad
  let mut store := k.store
  let mut droppedUnits : Array String := #[]
  for i in [0:k.units.size] do
    if dropped[i]! && k.units[i]!.keys > 0 then droppedUnits := droppedUnits.push k.units[i]!.key.toString
  for key in keys do
    if (k.unitIdx[unitKey key]?).any (dropped.getD · false) then store := store.erase key
  -- A dropped unit holds no key; it gets no `dropped`, which marks only a unit that a build ran and its keep did not
  -- keep, and its edges and reasons stand until the next keep's drop, so they only add units to check
  let units := k.units.mapIdx fun i u => if dropped[i]! then {u with keys := 0} else u
  let recs := k.recs.filter fun key _ => held store key
  r.kept.set (some {k with store, units, recs, candidates := {}, ccInputs := {}})
  r.keptRef.set store
  let count := DPHashMap.foldl (fun n _ _ => n + 1) 0 store
  watchMoment log? "check" "end" (invocation ++ [("kept", toJson count),
    ("dropped", toJson (keys.size - count)), ("droppedUnits", toJson droppedUnits)])

public def Reuse.startBackground (r : Reuse) (reset release notify : BaseIO Unit) : BaseIO Unit := do
  let some w := r.watch? | return
  if (← w.phase.get) == "on" then return
  let generation ← r.generation.get
  if ← r.stop.stopped generation then return
  let log? ← watchLogFile? w (← IO.getStderr)
  let holdNotify? ← envPath? "LAKE_RESIDENT_WATCH_HOLD_NOTIFY"
  let startMs ← IO.monoMsNow
  let task ← BaseIO.asTask do
    let mkCtx ← r.ctxNow
    let walk ← BaseIO.asTask (prio := .dedicated) (w.runWalk r.stop generation mkCtx log?)
    let published ← IO.wait walk
    if published then
      if let some file := holdNotify? then
        repeat
          if ← r.stop.stopped generation then break
          if ← file.pathExists then break
          IO.sleep 10
      notify
    if published && !(← r.stop.stopped generation) then
      r.check generation log?
      -- A build that stops this task waits only for the stop: it resets the process's state itself
      -- (`Server.handling`), and its own end gives the pages back
      unless ← r.stop.stopped generation do reset
      unless ← r.stop.stopped generation do release
      unless ← r.stop.stopped generation do w.phase.set "on"
  r.background.set (some (task, startMs))

/-- The keep of build `b`: the kept state, and the keep's figures. -/
def Build.keep (b : Build) (cpus : Nat) : BaseIO (Option (Kept × KeepStats)) := do
  unless ← b.keepGoing "snapshot" do return none
  let recsSnap ← b.recs.snap
  -- A drain inside the build takes the kept keys of the units that it names out of the store for the rest of the build
  -- only: their names stay for the next build's start (`Watch.drain`), which classes those units as it does where no
  -- drain inside the build read the event. So the keep puts back each such key that the build did not create again
  let built ← b.storeRef.get
  let final := (← b.namedDrops.get).fold (init := built) fun s key =>
    if held s key then s
    else match b.start.get? key with
      | some job => s.insert key job
      | none => s
  let service := (← serviceModules b.context.moduleBuildState?).foldl (fun (s : NameSet) n => s.insert n) {}
  -- One pass over the build's store, by chunk of its root's branches, on Lake's thread pool
  let roots := match final.root with
    | .branch cs => cs
    | n => #[n]
  let passes ← parallelCpus cpus roots fun ns => do
    let es := ns.foldl (fun es n => n.foldl (fun es k job => es.push (k, job.toOpaque)) es)
      (#[] : Array (BuildKey × OpaqueJob))
    let mut info : Array (BuildKey × Bool) := Array.emptyWithCapacity es.size
    let mut ran : Array (BuildKey × OpaqueJob) := #[]
    let mut units : Std.HashSet BuildKey := {}
    let mut bad : Array BuildKey := #[]
    for (k, job) in es do
      let row? := rowOf? k
      let never := (neverKeptRow? row?).isSome
      let u := unitKeyRow k row?
      info := info.push (u, never)
      if let some j := b.start.get? k then
        if sameTask j.toOpaque job then continue
      ran := ran.push (k, job)
      if never then continue
      unless ← quiet job do bad := bad.push u
      if let .packageModule _ m := u then
        if service.contains m then bad := bad.push u
      units := units.insert u
    return ({entries := es, info, ran, units, bad} : ClassPass)
  unless ← b.keepGoing "classify" do return none
  let entries := (passes.map (·.entries)).flatten
  let entryInfo := (passes.map (·.info)).flatten
  let ran := (passes.map (·.ran)).flatten
  let mut st : KeepStats := {}
  let mut bad : Std.HashSet BuildKey := {}
  let mut ranUnits : Std.HashSet BuildKey := {}
  for p in passes do
    for u in p.bad do bad := bad.insert u
    ranUnits := if ranUnits.isEmpty then p.units else p.units.fold (·.insert ·) ranUnits
  -- A registered job that made output
  for (k, jobs) in recsSnap.jobs do
    if (neverKept? k).isSome then continue
    for job in jobs do
      unless ← quiet job do bad := bad.insert (unitKey k)
  -- The rows. A module's unit has a fill of its own where this keep fills it, or where the build started with one of
  -- its keys in the store and did not run it: a chain ends there. A unit that ran and is not kept (`bad`) has no fill.
  let prev := b.prev?.getD {ws := b.ws, store := {}, cfg := b.cfg, includes := b.includes}
  let startHeld (i : Nat) : Bool := prev.units[i]!.keys > 0 && !(b.dirty[i]?.getD false)
  let ranUnitsNow := ranUnits
  let badNow := bad
  let filled (v : BuildKey) : Bool :=
    (v matches .packageModule ..) &&
      if ranUnitsNow.contains v then !badNow.contains v else (prev.unitIdx[v]?).any startHeld
  -- The build-cache branch of each dependency's `extraDep` that ran: whether its run fetched `optBuildCache`
  let mut branch := prev.cacheBranch
  for (k, _) in ran do
    if let .facet pk@(.package _) f := k then
      if f == Package.extraDepFacet then
        branch := branch.insert k (held final (.facet pk Package.optBuildCacheFacet))
  let branches := branch
  -- Fill again: each unit that the build started with in the store and did not run, one of whose stored edges names a
  -- unit that the build ran
  let mut again : Array BuildKey := #[]
  for i in [0:prev.units.size] do
    let u := prev.units[i]!
    unless startHeld i && !ranUnits.contains u.key do continue
    if (prev.down u).any (fun j => ranUnits.contains prev.units[j]!.key) then
      again := again.push u.key
  let toFill := ranUnits.toArray.filter (!bad.contains ·)
  unless ← b.keepGoing "fill" do return none
  let modIdx ← moduleIndex cpus b.ws final (toFill ++ again)
  let memo ← Std.Mutex.new ({} : PersistentHashMap BuildKey (Array BuildKey × Bool × Array BuildKey))
  let chain (f : BuildKey) : BaseIO (Array BuildKey × Bool × Array BuildKey) := do
    if let some c ← memo.atomically (return (← get).find? f) then return c
    let c ← chainFrom b.ws branches final modIdx filled f
    memo.atomically (modify (·.insert f c))
    return c
  let fillChunk (refill : Bool) (c : Array BuildKey) : BaseIO (Array UnitFill) := do
    let mut out := #[]
    for key in c do
      unless ← b.keepGoing "fill" do break
      out := out.push (← fillUnit b.ws branches final recsSnap modIdx filled chain refill key b.stat)
    return out
  let fills := (← parallelCpus cpus toFill (fillChunk false)).flatten
  let refills := (← parallelCpus cpus again (fillChunk true)).flatten
  -- The build-cache branch that the keep read for each dependency's `extraDep` whose row it filled
  let mut cacheKeys : Std.HashSet BuildKey := {}
  for x in fills ++ refills do
    for k in x.caches do cacheKeys := cacheKeys.insert k
  for (_, (_, _, cs)) in ← memo.atomically get do
    for k in cs do cacheKeys := cacheKeys.insert k
  -- Each dependency's `extraDep` that the kept store holds: its row's branch stands in the kept results, whether or not
  -- this build ran a key that fetches it
  for (k, _) in branches.toList do
    if held final k then cacheKeys := cacheKeys.insert k
  let mut buildCache : Array (String × String) := #[]
  for k in cacheKeys.toArray do
    if let (.pkg pkg, _) := resolve b.ws k then
      if let some (taken, _) := cacheBranch? branches final pkg then
        buildCache := buildCache.push (k.toString, if taken then "taken" else "not taken")
  st := {st with buildCache := buildCache.qsort (·.1 < ·.1)}
  -- Rule 9's read of the records, once, for the candidates of every unit that ran; a unit with a candidate that the
  -- read marks is `linked`
  unless ← b.keepGoing "links" do return none
  let mut cands : Array LinkCandidate := #[]
  let mut owners : Array Nat := #[]
  let mut fi := 0
  for x in fills do
    let key := (match x.key with
      | .packageModule .. => BuildKey.facet x.key Module.elabArtsFacet
      | k => k).toString
    for c in x.links do
      cands := cands.push {c with key}
      owners := owners.push fi
    fi := fi + 1
  discard <| flushLinkRecord b.ws.lakeCache.dir b.ws.root.dir
  -- The build's object reports the build's own flush (`Reuse.endBuild`), which a later build that flushes nothing must
  -- not take as its own
  discard takeLinkFlush
  -- With the watch `on` no stop ends the keep (`keepGoing`), so none ends its read either; a candidate that the read
  -- gives no answer for counts as linked, so that no unit is kept clean without one
  let reading ← readLinkRecords b.ws.lakeCache.dir b.ws.lakeCache.artifactDir cands b.pending?
    (do return b.candidates && (← b.stop.stopped b.generation))
  unless ← b.keepGoing "links" do return none
  let mut linkedFill : Array Bool := fills.map fun _ => false
  for (owner, k) in owners.zipIdx do
    if reading.linked.getD k true then linkedFill := linkedFill.setIfInBounds owner true
  st := {st with candidates := cands.size, reading}
  -- The table's faults, of units filled and filled again: each such key is kept out, and its unit is checked at the
  -- next build (`dropped`), so that no chain stops at a key that the kept store no longer holds
  let mut mismatch : Std.HashSet BuildKey := {}
  let mut mismatchUnits : Array BuildKey := #[]
  let mut mismatchLines : Array Json := #[]
  for x in fills ++ refills do
    unless x.mismatch.isEmpty do mismatchUnits := mismatchUnits.push x.key
    for (key, f) in x.mismatch do
      unless mismatch.contains key do
        mismatchLines := mismatchLines.push (Json.mkObj [("key", toJson key.toString), ("fetches", toJson f.toString)])
      mismatch := mismatch.insert key
  st := {st with tableMismatch := mismatch.size, mismatches := mismatchLines}
  -- The kept store: the store less the keys that the process does not keep
  unless ← b.keepGoing "filter" do return none
  let mut excludedKeys : Array BuildKey := #[]
  for j in [0:entries.size] do
    let some (k, _) := entries[j]? | continue
    let some (u, never) := entryInfo[j]? | continue
    if never || bad.contains u || mismatch.contains k then excludedKeys := excludedKeys.push k
  let mut store := final
  for k in excludedKeys do
    store := store.erase k
  -- The units
  let mut unitIdx := prev.unitIdx
  let mut units := prev.units
  let mut downs : Std.HashMap Nat (Array Nat) := {}
  fi := 0
  let keptAll := bad.isEmpty && mismatch.isEmpty
  for x in fills ++ refills do
    let above := if keptAll then x.above else x.fetched.any (!held store ·)
    let x := if above then {x with seeds := x.seeds ||| bitAbove} else x
    let i := (unitIdx[x.key]?).getD units.size
    if i == units.size then
      unitIdx := unitIdx.insert x.key i
      units := units.push {key := x.key, isModule := (x.key matches .packageModule ..)}
    let mut d : Array Nat := Array.emptyWithCapacity x.down.size
    for v in x.down do
      let j := (unitIdx[v]?).getD units.size
      if j == units.size then
        unitIdx := unitIdx.insert v j
        units := units.push {key := v, isModule := (v matches .packageModule ..)}
      d := d.push j
    downs := downs.insert i d
    if fi < fills.size then
      let lk := linkedFill[fi]!
      units := units.modify i fun u =>
        {u with seeds := x.seeds ||| (if lk then bitLinked else 0), linked := lk, src? := x.src?.orElse fun _ => u.src?}
    else
      -- Fill again: the unit's `linked` mark, its `service` seed and its source's identity stand
      units := units.modify i fun u => {u with seeds := x.seeds ||| (u.seeds &&& (bitLinked ||| bitService))}
    fi := fi + 1
  for u in bad.toArray ++ mismatchUnits do
    let i := (unitIdx[u]?).getD units.size
    if i == units.size then
      unitIdx := unitIdx.insert u i
      units := units.push {key := u, isModule := (u matches .packageModule ..)}
    units := units.modify i fun u => {u with seeds := u.seeds ||| bitDropped}
  -- The kept keys of each unit, and whether a native key is kept
  let excludedSet : Std.HashSet BuildKey := excludedKeys.foldl (·.insert ·) {}
  unless ← b.keepGoing "keys" do return none
  let mut keysOf : Array Nat := Array.replicate units.size 0
  let mut native := false
  for j in [0:entries.size] do
    let some (k, _) := entries[j]? | continue
    if excludedSet.contains k then continue
    if isNative k then native := true
    let u := match entryInfo[j]? with
      | some (u, _) => u
      | none => unitKey k
    if let some i := unitIdx[u]? then
      if i < keysOf.size then keysOf := keysOf.modify i (· + 1)
  -- The packed edges: each unit filled its new ones, each other unit its old ones. Drop: a unit none of whose keys the
  -- kept store holds keeps no edge and no reason but `dropped`
  unless ← b.keepGoing "edges" do return none
  let mut edges := ByteArray.emptyWithCapacity (prev.edges.size + 1024)
  for i in [0:units.size] do
    let lo := edges.size / 4
    let keys := keysOf[i]!
    if keys == 0 then
      units := units.modify i fun u => {u with lo, hi := lo, keys, seeds := u.seeds &&& bitDropped, linked := false}
      continue
    match downs[i]? with
    | some d =>
      for j in d do edges := pushU32 edges j.toUInt32
    | none =>
      if i < prev.units.size then
        for j in prev.down prev.units[i]! do edges := pushU32 edges j.toUInt32
    units := units.modify i fun u => {u with lo, hi := edges.size / 4, keys}
  -- The service requirement of each kept key
  unless ← b.keepGoing "service" do return none
  let mut serviceKeys : Std.HashSet BuildKey := {}
  for k in prev.serviceKeys do
    if held store k && held b.start k then serviceKeys := serviceKeys.insert k
  for k in recsSnap.service do
    if held store k then serviceKeys := serviceKeys.insert k
  let mut serviceUnits : Std.HashSet Nat := {}
  for k in serviceKeys do
    if let some i := unitIdx[unitKey k]? then serviceUnits := serviceUnits.insert i
  for i in [0:units.size] do
    units := units.modify i fun u => {u with serviceMark := serviceUnits.contains i}
  -- The records: a key that ran its new ones, a key served from the store its old ones
  unless ← b.keepGoing "records" do return none
  let mut recs : Std.HashMap BuildKey KeyRecs := {}
  for (k, r) in prev.recs do
    if held store k && held b.start k then recs := recs.insert k r
  let mut keysWithRecs : Std.HashSet BuildKey := {}
  for (k, _) in recsSnap.jobs do keysWithRecs := keysWithRecs.insert k
  for (k, _) in recsSnap.lines do keysWithRecs := keysWithRecs.insert k
  for (k, _) in recsSnap.stats do keysWithRecs := keysWithRecs.insert k
  for (k, _) in recsSnap.natives do keysWithRecs := keysWithRecs.insert k
  for k in keysWithRecs.toArray do
    unless held store k && !held b.start k do continue
    recs := recs.insert k
      {jobs := recsSnap.jobs.getD k [], lines := recsSnap.lines.getD k [], stats := recsSnap.stats.getD k [],
       natives := recsSnap.natives.getD k []}
  -- The C compiler's identity of the keeping build, where a native key is kept
  let cc? ← if native then
      match b.cc? with
      | some h => pure (some h)
      | none => ccIdentity b.ws.lakeEnv.lean.cc
    else pure none
  st := {st with linkedUnits := (units.filter fun u => u.keys > 0 && u.linked).size}
  let ccInputs ← if b.candidates then snapshotCcIdentity else pure {}
  return some ({
    ws := b.ws, store, unitIdx, units, edges, recs, cfg := b.cfg, includes := b.includes, native, cc?
    cacheBranch := branch, ignored := b.ignored, serviceKeys, invocation := b.invocation
    config := b.context.toBuildConfig
    ccInputs}, st)


/-- The build's detailed watch-log object, computed after its exit frame, with its store hook's calls at a hit and at a
miss where they were counted (`hookCalls?`). -/
def buildObject (b : Build) (s : Summary) (st : KeepStats) (carry : LinkRecord.Flush) (exitAt : Nat)
    (hookCalls? : Option (Nat × Nat)) : Json :=
  let named := b.named.order.map fun p =>
    Json.mkObj [("path", toJson p), ("by", Json.str (if (b.named.paths.find? p).getD false then "stat" else "watch"))]
  let fields : List (String × Json) := [
    ("kind", "build"), ("watch", toJson s.line.watch), ("named", Json.arr named),
    ("invocation", toJson b.invocation), ("startAt", toJson b.startAt), ("exitAt", toJson exitAt),
    ("storeAtStart", toJson (DPHashMap.foldl (fun n _ _ => n + 1) 0 b.start)),
    ("stopWaitMs", toJson b.stopWaitMs), ("dropMs", toJson b.dropMs),
    ("namedCount", toJson b.named.count), ("tableMismatch", toJson st.tableMismatch),
    ("mismatches", Json.arr st.mismatches),
    ("modules", Json.arr (s.modules.map fun m => Json.mkObj [("module", toJson m.module.toString),
      ("outcome", toJson m.outcome), ("keysRun", toJson m.keysRun),
      ("reason", (m.reason?.map toJson).getD Json.null)])),
    ("units", Json.arr (s.units.map fun (k, r) => Json.mkObj [("key", toJson k), ("reason", toJson r)])),
    ("buildCache", Json.arr (st.buildCache.map fun (k, br) => Json.mkObj [("key", toJson k), ("branch", toJson br)])),
    ("keep", Json.mkObj [("candidates", toJson st.candidates), ("records", toJson st.reading.records),
      ("counted", toJson st.reading.counted), ("notCounted", toJson st.reading.notCounted),
      ("linked", toJson st.linkedUnits)]),
    ("carryNs", toJson carry.carryNs), ("carryTrigger", toJson carry.trigger?)]
  let calls := hookCalls?.toList.map fun (hit, miss) =>
    ("storeHookCalls", Json.mkObj [("hit", toJson hit), ("miss", toJson miss)])
  Json.mkObj (fields ++ calls ++ s.line.toJsonFields)

/--
The keep, after the build's `exit` frame, on the freeing task: a drain at the build's end, then of the build's store
what the process keeps, with its units, edges and records, and the build's object in the watch log. Gives the ref of the
kept store, which the process counts as what it holds, or none where it keeps nothing.
-/
public def Reuse.endBuild (r : Reuse) : BaseIO (Option (IO.Ref BuildStore)) := do
  resetKeepHooks
  r.keepStop.set none
  let startMs ← IO.monoMsNow
  let some w := r.watch? | do
    appendWatchLog (← envPath? "LAKE_RESIDENT_WATCH_LOG") #[Json.mkObj [("kind", "build"), ("watch", toJson r.state),
      ("named", Json.arr #[]), ("namedCount", toJson (0 : Nat)), ("tableMismatch", toJson (0 : Nat)),
      ("modules", Json.arr #[])]]
    return none
  let some b ← r.build.get | do
    r.stoppedKeep.set false
    return if (← r.kept.get).isSome then some r.keptRef else none
  discard <| w.drain (placeCtx b.prev?)
  let frame ← r.summary
  let go ← b.keepGoing "modules"
  if go then discard <| r.summary (full := true)
  r.build.set none
  let carry ← takeLinkFlush
  let kept? ← if (← b.stopPoint.get).isNone then b.keep r.cpus else pure none
  let publish ← b.keepGoing "publish"
  if let some (kept, stats) := kept? then
    if publish then
      let kept ← b.candidateIdentities kept
      if ← b.keepGoing "publish" then
        if let some p := b.pending? then
          let summary := (← b.summary.get).getD {line := frame}
          p.publish #[buildObject b summary stats carry (← b.exitAt.get) (← b.hookCalls?.mapM (·.get))]
        r.kept.set (some kept)
        r.keptRef.set kept.store
        return some r.keptRef
  r.stoppedKeep.set true
  if let some p := b.pending? then
    p.remove
    let point := (← b.stopPoint.get).getD "publish"
    appendWatchLog (some p.log) #[
      Json.mkObj ([("kind", Json.str "build"), ("stopped", toJson true), ("stopPoint", toJson point),
        ("invocation", toJson b.invocation), ("startAt", toJson b.startAt), ("exitAt", toJson (← b.exitAt.get))] ++
        frame.toJsonFields),
      Json.mkObj [("kind", "keepStopped"), ("point", toJson point),
        ("requestAt", toJson (← b.stopRequestAt.get)), ("at", toJson (← b.stopAt.get))]]
  let dropStart ← IO.monoMsNow
  r.kept.set none
  r.keptRef.set {}
  r.keepStop.set (some {startMs, stopMs := ← b.stopMono.get, dropMs := (← IO.monoMsNow) - dropStart})
  return none

/-! ## The status reply -/

/-- The watch's fields of a status reply: its value (`off`, `unavailable`, `on`, or the reason of the next build's
fallback where one is due), the count of paths named since the last build and at most 100 of them, and with `place`
where the watch places an event on each of those paths. -/
public def Reuse.statusFields (r : Reuse) (place : Array String) : BaseIO (List (String × Json)) := do
  let some w := r.watch? | return [("watch", toJson r.state), ("named", toJson (0 : Nat)),
    ("namedPaths", toJson (#[] : Array String)),
    ("place", toJson (place.map fun p => s!"{p}\tunplaced\tthe watch is {r.state}"))]
  let k? ← r.kept.get
  let placeLines ← match ← w.workspace? with
    | some (_, idx) => do
      let ctx := placeCtx k? idx
      -- The units of the cache paths, which only a placement reads
      let owners ← match k? with
        | some k => if place.isEmpty then pure {} else k.cacheOwners k.store
        | none => pure {}
      let ownerOf (p : FilePath) : Option BuildKey := do
        let i ← owners[(lexNorm p).toString]?
        let k ← k?
        return (← k.units[i]?).key
      place.mapM fun (p : String) => do return placeLine p (← placePath ctx (lexNorm (FilePath.mk p)) 0) ownerOf
    | none => pure (place.map fun p => s!"{p}\tunplaced\tthe process has no workspace")
  r.drain
  let named ← w.state.atomically (return (← get).named)
  let phase ← w.phase.get
  let pending ← r.pending.get
  let watch := if phase != "on" then phase else (pending.orElse fun _ => named.fallback?).getD "on"
  return [("watch", toJson watch), ("named", toJson named.count), ("namedPaths", toJson (named.order.extract 0 100)),
    ("place", toJson placeLines)]

end Lake.Resident
