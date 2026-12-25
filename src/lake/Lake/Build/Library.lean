/-
Copyright (c) 2022 Mac Malone. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Authors: Mac Malone
-/
module

prelude
public import Lake.Config.FacetConfig
import Lake.Build.Common
import Lake.Build.RemoteExec
import Lake.Build.Targets
import Lake.Build.Job.Register
import Lake.Build.Target.Fetch
import Lake.Build.Infos
import Lake.Util.Proc
import Lake.Util.BuildSlots
import Lake.Config.UsagePlan

/-! # Library Facet Builds
Build function definitions for a library's builtin facets.
-/

open System Lean

namespace Lake

/-! ## Build Lean & Static Lib -/

/--
Collect the local modules of a library (`UsagePlan.localModules`).
That is, the modules from `getModuleArray` plus their local transitive imports.

The walk reads the library's sources only after the library's extra dependencies (e.g., `needs`) have finished, as
`Module.recFetchPreSetup` does for each module, so that they can write or change the sources ([1]). It does not
fail when they fail: the builds of the library's modules await them and report the failure. A library without globs
has no modules (`getModuleArray` expands only the globs), so its walk reads no source and does not wait.

[1]: https://github.com/leanprover/lean4/issues/13598
-/
def LeanLib.recCollectLocalModules
  (self : LeanLib) : FetchM (Job (Array Module))
:= ensureJob do
  unless self.config.globs.isEmpty do
    discard <| (← self.extraDep.fetch).wait
  let roots ← self.getModuleArray
  let roots := if roots.size < 2 || (← getLakeEnv).remoteExec?.isNone then roots else
    -- Compare module components, not their rendered paths, so a prefix precedes its descendants.
    (roots.map fun mod => (mod.name.components, mod)).qsort
      (fun a b => a.1.lex b.1 Name.lt) |>.map Prod.snd
  -- The walk awaits each module's `imports` job before it walks the module's imports. Fetched first (here, and for
  -- each module's imports), the sources are read side by side instead of one after another.
  for mod in roots do discard mod.imports.fetch
  -- Importers report failures reached through imports. Directly reached modules
  -- stay in the collection so their build jobs report those failures.
  let (mods, hasErrors) ← UsagePlan.localModules roots
    (fun mod => do (← mod.imports.fetch).waitUnlessCanceled?)
    (fun mod => discard mod.imports.fetch)
    (·.lib.name == self.name)
  if hasErrors then
    -- This is not considered a fatal error because we want the modules
    -- built to provide better error categorization in the monitor.
    logError s!"{self.name}: some modules have bad imports or could not be read"
  return Job.pure mods

/-- The `LibraryFacetConfig` for the builtin `modulesFacet`. -/
def LeanLib.modulesFacetConfig : LibraryFacetConfig modulesFacet :=
  mkFacetJobConfig LeanLib.recCollectLocalModules (buildable := false)

def LeanLib.recBuildElabArts (self : LeanLib) : FetchM (Job Unit) := do
  let mods ← (← self.modules.fetch).await
  return Job.zipWithAll (fun _ _ => ()) Job.nil (← mods.mapM (·.elabArts.fetch))

/-- The `LibraryFacetConfig` for the builtin `elabArtsFacet`. -/
public def LeanLib.elabArtsFacetConfig : LibraryFacetConfig elabArtsFacet :=
  mkFacetJobConfig recBuildElabArts

def LeanLib.recBuildIRArts (self : LeanLib) : FetchM (Job Unit) := do
  let mods ← (← self.modules.fetch).await
  return Job.zipWithAll (fun _ _ => ()) Job.nil (← mods.mapM (·.irArts.fetch))

/-- The `LibraryFacetConfig` for the builtin `irArtsFacet`. -/
public def LeanLib.irArtsFacetConfig : LibraryFacetConfig irArtsFacet :=
  mkFacetJobConfig recBuildIRArts

/-- The `LibraryFacetConfig` for the builtin `leanArtsFacet`. -/
public def LeanLib.leanArtsFacetConfig : LibraryFacetConfig leanArtsFacet :=
  mkFacetJobConfig (memoize := false) (·.irArts.fetch)

/--
Builds the static library of the library's modules' objects (and its `moreLinkObjs`), with the archiver of the Lean
installation (`getLeanAr`), or, for the Lean core build on macOS, `libtool`. The trace holds the objects' traces, the
environment of the native action (`addCcEnvTrace`), the toolchain's native files (`addNativeCompileTrace`, its bundled
archiver among them) and the bytes of the archiver that runs (`addArchiverTrace`).
-/
@[specialize] def LeanLib.recBuildStatic
  (self : LeanLib) (shouldExport : Bool) : FetchM (Job FilePath)
:= do
  let suffix :=
    if (← getIsVerbose) then
      if shouldExport then " (with exports)" else " (without exports)"
    else
      ""
  withRegisterJob s!"{self.name}:static{suffix}" <| withCurrPackage self.pkg do
  let mods ← (← self.modules.fetch).await
  let oJobs ← mods.flatMapM fun mod =>
    mod.nativeFacets shouldExport |>.mapM (·.fetch mod)
  let moreOJobs ← self.moreLinkObjs.mapM (·.fetchIn self.pkg)
  let libFile := if shouldExport then self.staticExportLibFile else self.staticLibFile
  let bootstrap := self.pkg.bootstrap
  (Job.collectArray (oJobs ++ moreOJobs) "objs").mapM fun oFiles => do
    addCcEnvTrace
    addNativeCompileTrace
    let ar ← getLeanAr
    let tools ← addArchiverTrace (if bootstrap && System.Platform.isOSX then "libtool" else ar)
    let reuse ← Internal.nativeReuse tools
    let art ← buildArtifactUnlessUpToDate libFile (ext := "a") (restore := true) (reuse := reuse) do
      fetchNativeFiles oFiles
      if bootstrap then
        -- The Lean core build is not built with the bundled `llvm-ar`,
        -- so it must be special-cased to resolve issues with the system `ar`.
        if System.Platform.isOSX then
          -- macOS BSD `ar` does not support `@file` response files.
          -- Use `libtool -static -filelist` instead, which handles long argument lists natively.
          createParentDirs libFile
          let filelistPath := libFile.addExtension "filelist"
          let h ← IO.FS.Handle.mk filelistPath .write
          oFiles.forM fun f => h.putStr s!"{f}\n"
          withBuildSlot <| proc (lend := true) {cmd := "libtool", args := #["-static", "-o",
            libFile.toString, "-filelist", filelistPath.toString]}
        else if System.Platform.isWindows then
          -- The Lean core build requires a thin static library
          -- with exported symbols as part of its build process on Windows.
          compileStaticLib libFile oFiles ar (thin := shouldExport)
        else
          -- The normal build process currently works fine on Linux.
          compileStaticLib libFile oFiles ar
      else
        compileStaticLib libFile oFiles ar
    return art.path

/-- The `LibraryFacetConfig` for the builtin `staticFacet`. -/
public def LeanLib.staticFacetConfig : LibraryFacetConfig staticFacet :=
  mkFacetJobConfig (LeanLib.recBuildStatic · false)

/-- The `LibraryFacetConfig` for the builtin `staticExportFacet`. -/
public def LeanLib.staticExportFacetConfig : LibraryFacetConfig staticExportFacet :=
  mkFacetJobConfig (LeanLib.recBuildStatic · true)

/-! ## Build Shared Lib -/

/--
Build the library's shared library. In service mode, `buildNativeSharedLib` decides whether the build service links it
(`LinkSharedLibrary`).
-/
def LeanLib.recBuildShared (self : LeanLib) : FetchM (Job Dynlib) := do
  withRegisterJob s!"{self.name}:shared" <| withCurrPackage self.pkg do
  let mods ← (← self.modules.fetch).await
  let objJobs ← mods.flatMapM fun mod =>
    mod.nativeFacets true |>.mapM (·.fetch mod)
  let objJobs ← self.moreLinkObjs.foldlM (init := objJobs)
    (·.push <$> ·.fetchIn self.pkg)
  let libJobs ← id do
    -- Fetch dependency dynlibs
    -- for situations that need them (see `Dynlib.deps`)
    let modImps ← mods.mapM fun mod => do return (← (← mod.transImports.fetch).await)
    let jobs ← (UsagePlan.sharedLibDeps self.name modImps (·.lib.name)).mapM (·.lib.shared.fetch)
    let jobs ← self.moreLinkLibs.foldlM
      (·.push <$> ·.fetchIn self.pkg) jobs
    let jobs ← self.pkg.externLibs.foldlM
      (·.push <$> ·.dynlib.fetch) jobs
    return jobs
  let rel? := (remoteBuildPath self.pkg self.sharedLibFile).map fun _ =>
    remoteLibraryPath self.pkg self.libName
  buildNativeSharedLib .linkSharedLibrary s!"{self.pkg.prettyName}/{self.name}:shared"
    rel? self.libName self.sharedLibFile objJobs libJobs self.weakLinkArgs self.linkArgs self.isPlugin

/-- The `LibraryFacetConfig` for the builtin `sharedFacet`. -/
public def LeanLib.sharedFacetConfig : LibraryFacetConfig sharedFacet :=
  mkFacetJobConfig LeanLib.recBuildShared

/--
The linker arguments that keep every member of the static libraries among `objs`: a shared library linked from
archives alone has no undefined symbol that would pull a member in, so without them it holds none of their code.
-/
def wholeArchiveArgs (objs : Array FilePath) : Array String :=
  if Platform.isOSX then
    objs.flatMap fun o => if o.extension == some "a" then #["-Wl,-force_load", o.toString] else #[o.toString]
  else
    #["-Wl,--whole-archive"] ++ objs.map (·.toString) ++ #["-Wl,--no-whole-archive"]

/--
Build the library's foreign-object shared library: the objects of its `moreLinkObjs` alone, every member of a static
library among them included (`wholeArchiveArgs`), which its whole shared library links in and its modules' shared
libraries leave out (`Module.recBuildDynlib`), with the libraries they may need (`moreLinkLibs`, the package's external
libraries) as dependencies. A compile loads it, before the library's module libraries, instead of the whole library, so
a change to a module of the library outside the compile's import closure changes nothing the compile loads. It is
always linked on this machine: a library's `moreLinkObjs` are no native artifacts a build-service request can carry
(`buildNativeSharedLib`).
-/
def LeanLib.recBuildForeignShared (self : LeanLib) : FetchM (Job Dynlib) := do
  withRegisterJob s!"{self.name}:foreignShared" <| withCurrPackage self.pkg do
  let objJobs ← self.moreLinkObjs.mapM (·.fetchIn self.pkg)
  let libJobs ← self.moreLinkLibs.mapM (·.fetchIn self.pkg)
  let libJobs ← self.pkg.externLibs.foldlM (·.push <$> ·.dynlib.fetch) libJobs
  (Job.collectArray objJobs "linkObjs").bindM (sync := true) fun objs => do
  (Job.collectArray libJobs "linkLibs").mapM fun libs => do
    addPureTrace self.linkArgs "traceArgs"
    addPureTrace self.weakLinkArgs "weakArgs"
    buildLeanSharedLibSync self.foreignLibName self.foreignSharedLibFile #[] libs
      (wholeArchiveArgs objs ++ self.weakLinkArgs ++ self.linkArgs) (plugin := false)

/-- The `LibraryFacetConfig` for the builtin `foreignSharedFacet`. -/
public def LeanLib.foreignSharedFacetConfig : LibraryFacetConfig foreignSharedFacet :=
  mkFacetJobConfig LeanLib.recBuildForeignShared

/-! ## Other -/

/--
Build extra target dependencies of the library (e.g., `extraDepTargets`, `needs`). -/
def LeanLib.recBuildExtraDepTargets (self : LeanLib) : FetchM (Job Unit) := do
  let mut job := Job.nil s!"{self.pkg.baseName}/{self.name}:extraDep"
  job := job.mix (← self.pkg.extraDep.fetch)
  for target in self.extraDepTargets do
    job := job.mix (← self.pkg.fetchTargetJob target)
  for key in self.config.needs do
    job := job.mix (← key.fetchIn self.pkg)
  return job

/-- The `LibraryFacetConfig` for the builtin `extraDepFacet`. -/
public def LeanLib.extraDepFacetConfig : LibraryFacetConfig extraDepFacet :=
  mkFacetJobConfig LeanLib.recBuildExtraDepTargets

/-- Build the default facets for the library. -/
def LeanLib.recBuildDefaultFacets (self : LeanLib) : FetchM (Job Unit) := do
  Job.mixArray <$> self.defaultFacets.mapM fun facet => do
    let job ← (self.facetCore facet).fetch
    return job.toOpaque

/-- The `LibraryFacetConfig` for the builtin `defaultFacet`. -/
public def LeanLib.defaultFacetConfig : LibraryFacetConfig defaultFacet :=
  mkFacetJobConfig LeanLib.recBuildDefaultFacets

/--
A name-configuration map for the initial set of
Lean library facets (e.g., `lean`, `static`, `shared`).
-/
public def LeanLib.initFacetConfigs : DNameMap LeanLibFacetConfig :=
  DNameMap.empty
  |>.insert defaultFacet defaultFacetConfig
  |>.insert modulesFacet modulesFacetConfig
  |>.insert elabArtsFacet elabArtsFacetConfig
  |>.insert irArtsFacet irArtsFacetConfig
  |>.insert leanArtsFacet leanArtsFacetConfig
  |>.insert staticFacet staticFacetConfig
  |>.insert staticExportFacet staticExportFacetConfig
  |>.insert sharedFacet sharedFacetConfig
  |>.insert foreignSharedFacet foreignSharedFacetConfig
  |>.insert extraDepFacet extraDepFacetConfig

@[inherit_doc LeanLib.initFacetConfigs]
public abbrev initLibraryFacetConfigs : DNameMap LibraryFacetConfig :=
  LeanLib.initFacetConfigs
