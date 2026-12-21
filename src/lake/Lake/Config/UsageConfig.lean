/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lake.Config.UsageRecords
public import Lake.Config.Workspace
public import Lean.Util.LeanOptions
import Lake.Config.LeanLib
import Lake.Config.ExternLib
import Lake.Config.UsagePlan
import Lake.Util.FilePath
import Lake.Util.Sha256
import Init.Data.Array.QSort
import Lean.Data.Json.Printer

/-! # Config records (`lake usage-config`)

A config record holds what Lake's loaded workspace decides about each library that a module's setup and compile
depend on, as Lake computes it, so that a planner reads the values instead of re-deriving them:

- the packages in workspace order, and each package's libraries in declaration order. Lake gives a module to the first
  package that has a library making it buildable, and within a package to the last such library (`UsagePlan.ownerOf?`,
  `UsagePlan.firstProviderOf?`, `UsagePlan.providersOf`, `UsagePlan.isBuildable`), so the planner applies those functions to the record;
- each library's source directory, roots and globs;
- its precompilation settings, shared libraries and plugins (the inputs of the shared libraries a compile loads);
- its effective Lean options (build type, then package, then library: `LeanLib.leanOptions`), its server options, and
  its compile arguments (`weakLeanArgs` then `leanArgs`);
- the platform, the toolchain, the `-K` options, and the SHA-256 digest of each file the load read: each package's
  configuration file, the manifest, and the package overrides file.

Paths are relative to the workspace directory, with `/` separators. Lake's build adds no option overrides (only
`lake lint` does), so the options are those of `lake build`.
-/

open System (FilePath)
open Lean

namespace Lake.UsagePlan

/-- The kind of a config record. -/
public def configRecordKind : String := "ConfigRecord"

/-- A file the workspace load read: its path, relative to the workspace directory, and the SHA-256 digest of its bytes. -/
public structure ConfigInput where
  path : String
  sha256 : String
  deriving Inhabited, BEq, Repr

/-- A library of a config record. -/
public structure ConfigLibrary where
  name : Name
  /-- The library's source directory (`LeanLib.srcDir`), relative to the workspace directory. -/
  srcDir : String
  roots : Array Name
  globs : Array Glob
  /-- `LeanLib.precompileModules`: the package's setting or the library's. -/
  precompileModules : Bool
  /-- `LeanLib.precompileImports`. -/
  precompileImports : Bool
  /-- `LeanLib.shouldPrecompile`: `precompileModules` or the library's `precompileLibrary`. -/
  shouldPrecompile : Bool
  /-- The targets of `LeanLib.dynlibs` and `LeanLib.plugins`, as build keys. -/
  dynlibs : Array String
  plugins : Array String
  /-- The targets of `LeanLib.moreLinkLibs`, as build keys: its shared library links them. -/
  moreLinkLibs : Array String
  /-- `LeanLib.libName`, the name of its shared library. -/
  libName : String
  /-- `LeanLib.isPlugin`: whether its shared library loads as a plugin. -/
  isPlugin : Bool
  buildType : String
  /-- `LeanLib.leanOptions`: build type, then package, then library, merged right-biased. -/
  leanOptions : LeanOptions
  /-- `LeanLib.serverOptions`. -/
  serverOptions : LeanOptions
  leanArgs : Array String
  weakLeanArgs : Array String
  deriving Inhabited, Repr

/-- A package of a config record: its name, identifier, directory, external libraries and libraries. -/
public structure ConfigPackage where
  name : Name
  id? : Option PkgId
  /-- The package directory, relative to the workspace directory. -/
  dir : String
  externLibs : Array Name
  libraries : Array ConfigLibrary
  deriving Inhabited, Repr

/-- A config record. -/
public structure ConfigRecord where
  platform : String
  /-- The Git hash of the Lean toolchain that loaded the workspace (`Env.leanGithash`). -/
  toolchain : String
  /-- The `-K` options of the load. -/
  lakeOptions : NameMap String
  inputs : Array ConfigInput
  packages : Array ConfigPackage
  deriving Inhabited

/-- The library of the record that owns `mod` (Lake's resolver, `Workspace.findModule?`, on the record), with its package. -/
public def ConfigRecord.findModule? (r : ConfigRecord) (mod : Name) : Option (ConfigPackage × ConfigLibrary) :=
  firstProviderOf? r.packages fun pkg =>
    ownerOf? mod pkg.libraries some (fun lib m => isBuildable lib.roots lib.globs m) fun lib _ => (pkg, lib)

/-- Every provider of `mod` in the record, one per package in order (`Workspace.findModules` on the record). -/
public def ConfigRecord.findModules (r : ConfigRecord) (mod : Name) : Array (ConfigPackage × ConfigLibrary) :=
  providersOf r.packages fun pkg =>
    ownerOf? mod pkg.libraries some (fun lib m => isBuildable lib.roots lib.globs m) fun lib _ => (pkg, lib)

/-! ## JSON -/

/-- A path relative to `root`, with `/` separators and no `.` components (`""` for `root` itself). -/
def relString (root path : FilePath) : String :=
  "/".intercalate ((relPathFrom root path).normalize.components.filter (· != "."))

def globToJson : Glob → Json
  | .one n => Json.mkObj [("kind", Json.str "one"), ("module", nameToJson n)]
  | .submodules n => Json.mkObj [("kind", Json.str "submodules"), ("module", nameToJson n)]
  | .andSubmodules n => Json.mkObj [("kind", Json.str "andSubmodules"), ("module", nameToJson n)]

/-- The JSON object `j`, which must have exactly the keys `keys` (in the object's sorted order). -/
public def exactObject (what : String) (keys : List String) (j : Json) : Except String Json := do
  let some ks := objectKeys? j | throw s!"{what} is an object, not {j.compress}"
  let keys := (keys.toArray.qsort (· < ·)).toList
  unless ks == keys do throw s!"{what} has the keys {keys}, not {ks}"
  return j

def globOfJson? (j : Json) : Except String Glob := do
  let j ← exactObject "a glob" ["kind", "module"] j
  let n ← nameOfJson? (j.getObjValD "module")
  match ← (j.getObjValD "kind").getStr? with
  | "one" => return .one n
  | "submodules" => return .submodules n
  | "andSubmodules" => return .andSubmodules n
  | k => throw s!"a glob of kind {k}"

/-- The array `j`, each element decoded by `f`. -/
public def arrayOf (f : Json → Except String α) (j : Json) : Except String (Array α) := do
  (← j.getArr?).mapM f

def stringsOfJson? (j : Json) : Except String (Array String) := arrayOf Json.getStr? j

def libraryKeys : List String :=
  ["name", "srcDir", "roots", "globs", "precompileModules", "precompileImports", "shouldPrecompile", "dynlibs",
    "plugins", "moreLinkLibs", "libName", "isPlugin", "buildType", "leanOptions", "serverOptions", "leanArgs",
    "weakLeanArgs"]

def ConfigLibrary.toJson (l : ConfigLibrary) : Json :=
  Json.mkObj [("name", nameToJson l.name), ("srcDir", Lean.toJson l.srcDir), ("roots", .arr (l.roots.map nameToJson)),
    ("globs", .arr (l.globs.map globToJson)), ("precompileModules", Lean.toJson l.precompileModules),
    ("precompileImports", Lean.toJson l.precompileImports), ("shouldPrecompile", Lean.toJson l.shouldPrecompile),
    ("dynlibs", Lean.toJson l.dynlibs), ("plugins", Lean.toJson l.plugins),
    ("moreLinkLibs", Lean.toJson l.moreLinkLibs), ("libName", Lean.toJson l.libName),
    ("isPlugin", Lean.toJson l.isPlugin), ("buildType", Lean.toJson l.buildType),
    ("leanOptions", Lean.toJson l.leanOptions), ("serverOptions", Lean.toJson l.serverOptions),
    ("leanArgs", Lean.toJson l.leanArgs), ("weakLeanArgs", Lean.toJson l.weakLeanArgs)]

def ConfigLibrary.ofJson? (j : Json) : Except String ConfigLibrary := do
  let j ← exactObject "a library" libraryKeys j
  let get (k : String) := j.getObjValD k
  return {
    name := ← nameOfJson? (get "name")
    srcDir := ← (get "srcDir").getStr?
    roots := ← arrayOf nameOfJson? (get "roots")
    globs := ← arrayOf globOfJson? (get "globs")
    precompileModules := ← (get "precompileModules").getBool?
    precompileImports := ← (get "precompileImports").getBool?
    shouldPrecompile := ← (get "shouldPrecompile").getBool?
    dynlibs := ← stringsOfJson? (get "dynlibs")
    plugins := ← stringsOfJson? (get "plugins")
    moreLinkLibs := ← stringsOfJson? (get "moreLinkLibs")
    libName := ← (get "libName").getStr?
    isPlugin := ← (get "isPlugin").getBool?
    buildType := ← (get "buildType").getStr?
    leanOptions := ← fromJson? (get "leanOptions")
    serverOptions := ← fromJson? (get "serverOptions")
    leanArgs := ← stringsOfJson? (get "leanArgs")
    weakLeanArgs := ← stringsOfJson? (get "weakLeanArgs")
  }

def ConfigPackage.toJson (p : ConfigPackage) : Json :=
  Json.mkObj [("name", nameToJson p.name), ("id", Lean.toJson p.id?), ("dir", Lean.toJson p.dir),
    ("externLibs", .arr (p.externLibs.map nameToJson)), ("libraries", .arr (p.libraries.map (·.toJson)))]

def ConfigPackage.ofJson? (j : Json) : Except String ConfigPackage := do
  let j ← exactObject "a package" ["name", "id", "dir", "externLibs", "libraries"] j
  return {
    name := ← nameOfJson? (j.getObjValD "name")
    id? := ← fromJson? (j.getObjValD "id")
    dir := ← (j.getObjValD "dir").getStr?
    externLibs := ← arrayOf nameOfJson? (j.getObjValD "externLibs")
    libraries := ← arrayOf ConfigLibrary.ofJson? (j.getObjValD "libraries")
  }

def ConfigInput.ofJson? (j : Json) : Except String ConfigInput := do
  let j ← exactObject "an input" ["path", "sha256"] j
  return {path := ← (j.getObjValD "path").getStr?, sha256 := ← (j.getObjValD "sha256").getStr?}

/-- A config record as JSON (`renderRecord`). -/
public def ConfigRecord.toJson (r : ConfigRecord) : Json :=
  renderRecord configRecordKind [("platform", Lean.toJson r.platform), ("toolchain", Lean.toJson r.toolchain),
    ("lakeOptions", Lean.toJson r.lakeOptions),
    ("inputs", .arr (r.inputs.map fun i => Json.mkObj [("path", Lean.toJson i.path), ("sha256", Lean.toJson i.sha256)])),
    ("packages", .arr (r.packages.map (·.toJson)))]

/-- Parses a config record strictly (`readRecord`): every object of it must have exactly its fields. -/
public def ConfigRecord.ofJson? (j : Json) : Except Refusal ConfigRecord := do
  let j ← readRecord configRecordKind ["inputs", "lakeOptions", "packages", "platform", "toolchain"] j
  return {
    platform := ← recordField configRecordKind "platform" j Json.getStr?
    toolchain := ← recordField configRecordKind "toolchain" j Json.getStr?
    lakeOptions := ← recordField configRecordKind "lakeOptions" j fromJson?
    inputs := ← recordField configRecordKind "inputs" j (arrayOf ConfigInput.ofJson?)
    packages := ← recordField configRecordKind "packages" j (arrayOf ConfigPackage.ofJson?)
  }

/-! ## From a loaded workspace -/

/-- The input record of `file`, if it exists: its path relative to `root` and the digest of its bytes. -/
def inputOf? (root file : FilePath) : IO (Option ConfigInput) := do
  unless (← file.pathExists) do return none
  return some {path := relString root file, sha256 := (sha256Bytes (← IO.FS.readBinFile file)).hex}

/-- The config record of the loaded workspace `ws`, loaded with the `-K` options `lakeOptions`. -/
public def ConfigRecord.ofWorkspace (ws : Workspace) (lakeOptions : NameMap String) : IO ConfigRecord := do
  let files := ws.packages.map (·.configFile) |>.push ws.manifestFile |>.push ws.packageOverridesFile
  let inputs ← files.filterMapM (inputOf? ws.dir)
  let packages := ws.packages.map fun pkg => {
    name := pkg.baseName
    id? := pkg.id?
    dir := relString ws.dir pkg.dir
    externLibs := pkg.externLibs.map (·.name)
    libraries := pkg.leanLibs.map fun lib => {
      name := lib.name
      srcDir := relString ws.dir lib.srcDir
      roots := lib.config.roots
      globs := lib.config.globs
      precompileModules := lib.precompileModules
      precompileImports := lib.precompileImports
      shouldPrecompile := lib.shouldPrecompile
      dynlibs := lib.dynlibs.map (toString ·.key)
      plugins := lib.plugins.map (toString ·.key)
      moreLinkLibs := lib.moreLinkLibs.map (toString ·.key)
      libName := lib.libName
      isPlugin := lib.isPlugin
      buildType := toString lib.buildType
      leanOptions := lib.leanOptions
      serverOptions := lib.serverOptions
      leanArgs := lib.leanArgs
      weakLeanArgs := lib.weakLeanArgs
    }
  }
  return {platform := System.Platform.target, toolchain := ws.lakeEnv.leanGithash, lakeOptions, inputs, packages}

end Lake.UsagePlan
