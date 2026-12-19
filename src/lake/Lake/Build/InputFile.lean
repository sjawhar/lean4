/-
Copyright (c) 2025 Mac Malone. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Authors: Mac Malone
-/
module

prelude
public import Lake.Config.FacetConfig
import Lake.Build.Job
import Lake.Build.Common
import Lake.Build.Infos

/-! # Input File Build
Build function definitions for input files and directories.
-/

open System (FilePath)

namespace Lake

/--
The path an input target of the package in `pkgDir` returns for its configured `path` (`pkgDir / path`), as its trace
holds it: exactly as written, with the workspace's directory left out. An absolute `path` is itself; a relative one is
the package's directory below the workspace's directory, as `pkgDir` writes it, and `path`. Within one workspace
directory, the path a dependent receives is thus a function of the trace, so a dependent that uses it, whether it reads
the file by that path or writes the path out, builds again whenever a fresh build would see another path. A move of the
whole workspace keeps the trace, so a dependent that writes out the absolute path it received keeps the old one, as
without the path in the trace. Nothing is normalized: another spelling of the same file builds again, which a fresh
build might need, as a `..` or a symbolic link in the spelling depends on the file system. Directory separators are
kept as written, so a trace need not match across platforms.
-/
def inputPathKey (pkgDir path : FilePath) : JobM (Array String) := do
  if path.isAbsolute then return #[path.toString]
  let ws := (← getRootPackage).dir.toString
  let dir := pkgDir.toString
  let below := ws.push FilePath.pathSeparator
  let rel := if dir == ws then "" else if dir.startsWith below then (dir.dropPrefix below).toString else dir
  return #[rel, path.toString]

/-! ## Input File -/

/-- The job of the input file, whose trace holds the path it returns (`inputPathKey`) as well as its bytes. Its caption
is the file's path, as a stock input file's (`inputFile`), so a dependent's trace names the file. -/
def InputFile.recFetch (t : InputFile) : FetchM (Job FilePath) :=
  withRegisterJob s!"{t.name}" do
  (← inputFile t.path t.text).mapM (sync := true) fun p => do
    addPureTrace (← inputPathKey t.pkg.dir t.config.path) "path"
    setTraceCaption p.toString
    return p

/-- The facet configuration for the builtin `ExternLib.staticFacet`. -/
public def InputFile.defaultFacetConfig : KFacetConfig InputFile.facetKind defaultFacet :=
  mkFacetJobConfig recFetch

/--
A name-configuration map for the initial set of
input file facets (e.g., `default`).
-/
public def InputFile.initFacetConfigs : DNameMap (KFacetConfig InputFile.facetKind) :=
  DNameMap.empty
  |>.insert defaultFacet defaultFacetConfig

/-! ## Input Directory -/

/-- The job of the input directory, whose trace holds the path of the directory (`inputPathKey`) as well as its files
and their paths below it (`inputDir`), which determine the paths it returns. Its caption is the directory's path, as a
stock input directory's (`inputDir`). -/
def InputDir.recFetch (t : InputDir) : FetchM (Job (Array FilePath)) :=
  withRegisterJob s!"{t.name}" do
  (← inputDir t.path t.text t.filter).mapM (sync := true) fun ps => do
    addPureTrace (← inputPathKey t.pkg.dir t.config.path) "path"
    setTraceCaption t.path.toString
    return ps

/-- The facet configuration for the builtin `ExternLib.staticFacet`. -/
public def InputDir.defaultFacetConfig : KFacetConfig InputDir.facetKind defaultFacet :=
  mkFacetJobConfig recFetch

/--
A name-configuration map for the initial set of
input directory facets (e.g., `default`).
-/
public def InputDir.initFacetConfigs : DNameMap (KFacetConfig InputDir.facetKind) :=
  DNameMap.empty
  |>.insert defaultFacet defaultFacetConfig
