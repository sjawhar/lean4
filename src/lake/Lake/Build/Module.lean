/-
Copyright (c) 2021 Microsoft Corporation. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Authors: Sebastian Ullrich, Mac Malone, Siddharth Bhat
-/
module

prelude
public import Lake.Config.FacetConfig
public import Lake.Build.Job.Monad
public import Lake.Build.Infos
import Lean.Elab.ParseImportsFast
import Lake.Build.ModuleSetup
import Lake.Util.BuildSlots
import Lake.Util.Proc
import Lake.Build.Job.Register
import Lake.Build.Common
import Lake.Build.InputLock
import Lake.Build.RemoteExec
import Lake.Build.RemoteCache
import Lake.Build.ToolchainTrace
import Lake.Build.Target
import Lake.Build.StampStore
import Std.Time.DateTime.Timestamp
import Init.Omega
import Init.Data.String.Legacy
import Std.Sync.Mutex
import Init.Data.String.Search
import Lean.ConstTrie
import Init.Data.Iterators.Consumers
import Lake.Util.Sha256
public import Lake.Build.Usage.Decide
import Lake.Build.Usage.SelfCheck
import Lean.Util.ToolchainDigest
import Lean.Util.ModuleUsage.Basic

/-! # Module Build Definitions -/

open System Lean

namespace Lake

/--
Whether the module's code generation is deferred to a separate `leanir` step (the `irArts` facet)
rather than performed by `lean` during elaboration.

It is opt-in via `compiler.postponeCompile` and only meaningful under the module system.
-/
@[inline] def ModulePreSetup.postponeCompile (self : ModulePreSetup) : Bool :=
  Compiler.compiler.postponeCompile.get self.leanOptions.toOptions

/-- `importsAtServerLevel` for the module `mod` with its setup `presetup`. -/
@[inline] def Module.importsAtServer (mod : Module) (presetup : ModulePreSetup) : Bool :=
  importsAtServerLevel presetup.isModule presetup.leanOptions (mod.weakLeanArgs ++ mod.leanArgs)

/-- The trace of what an importer loads of the imports of `info`: at the `.server` level or not. -/
@[inline] def ModuleImportInfo.importsTrace (info : ModuleImportInfo) (atServer : Bool) : BuildTrace :=
  if atServer then info.serverTrace else info.trace

/--
Fetches the information importers of the module need, including its IR.

Importers need the IR because the language server imports at the `.server` level, where every
import's IR is loaded (see `Lean.importModulesCore`). When code generation is postponed, only
`metaExportInfo` can report it.
-/
@[inline] def Module.fetchExportInfo
  (self : Module) (snap? : Option BuildStore := none)
: FetchM (Job ModuleMetaExportInfo) :=
  match snap? with
  | some snap => fetchFrom snap self.metaExportInfo
  | none => self.metaExportInfo.fetch

/-! ## Facet Builds
Build function definitions for a module's builtin facets.
-/

/--
A module header in a source stamp: `module` or an empty line, then one line per import, with its
flags (`a`: `import all`, `e`: exported, `m`: `meta`, `-`: not set) and the imported module.
-/
def encodeStampHeader (header : ModuleHeader) : String :=
  header.imports.foldl (init := if header.isModule then "module\n" else "\n") fun s imp =>
    let flag (b : Bool) (c : String) := if b then c else "-"
    s ++ s!"{flag imp.importAll "a"}{flag imp.isExported "e"}{flag imp.isMeta "m"} {imp.module}\n"

/-- The header that `encodeStampHeader` encoded as `lines`. -/
def decodeStampHeader? : List String → Option ModuleHeader
  | kind :: imports => do
    let isModule ← match kind with | "module" => some true | "" => some false | _ => none
    let imports ← imports.toArray.mapM fun line => do
      let [flags, mod] := line.split ' ' |>.toStringList | none
      unless flags.length == 3 do none
      let flag (i : Nat) (c : String) : Option Bool :=
        let x := ((flags.drop i).take 1).toString
        if x == c then some true else if x == "-" then some false else none
      let module := mod.toName
      if module.isAnonymous then none
      return {module, importAll := ← flag 0 "a", isExported := ← flag 1 "e", isMeta := ← flag 2 "m"}
    return {imports, isModule}
  | [] => none

/-- Nanoseconds since the Unix epoch. -/
def systemTimeNanos (t : IO.FS.SystemTime) : Int :=
  t.sec * 1000000000 + t.nsec.toNat

/--
A moment by the monotonic clock (`IO.monoNanosNow`) and by the wall clock, both in nanoseconds (the
wall clock's since the Unix epoch).
-/
structure ClockReading where
  mono : Nat
  wall : Int

/-- The current moment by both clocks. -/
def ClockReading.now : IO ClockReading :=
  return {mono := ← IO.monoNanosNow, wall := (← Std.Time.Timestamp.now).toNanosecondsSinceUnixEpoch.val}

/--
The nanoseconds since `start` by the clock that counted more: the monotonic clock stops while the
machine sleeps, and the wall clock can step.
-/
def ClockReading.elapsed (start : ClockReading) : IO Int := do
  let now ← ClockReading.now
  return max ((now.mono - start.mono : Nat) : Int) (now.wall - start.wall)

/-- The hash and the header that the source stamp `stamp` records for the identity `ident`. -/
def readSourceStamp? (stamp ident : String) : Option (Hash × ModuleHeader) := do
  -- Checked before the split, so that a record of another identity costs no split of its header
  unless (stamp.drop 16).startsWith s!" {ident}\n" do none
  let first :: header := stamp.split '\n' |>.toStringList | none
  unless stamp.endsWith "\n" && first.length == 17 + ident.length && first.endsWith s!" {ident}" do none
  return (← Hash.ofHex? (first.take 16).toString, ← decodeStampHeader? header.dropLast)

/--
Whether every component of a module name is a string of ASCII characters that `Name.escapePart`
leaves as it is; then `encodeStampHeader` writes the name as its components joined by dots
(`Name.toString`) and `decodeStampHeader?` reads back the same components (`String.toName`).
-/
def plainStampName : Name → Bool
  | .str p s => (p.isAnonymous || plainStampName p) && s.utf8ByteSize == s.length &&
    Name.escapePart s == some s
  | _ => false

/--
The source stamp of a source with the identity `ident` whose contents have the hash `hash` and the
header `header`; none if the header does not decode back from the stamp's encoding of it
(`encodeStampHeader`), which is decoded to check it unless every import's name is plain
(`plainStampName`).
-/
def sourceStamp? (hash : Hash) (ident : String) (header : ModuleHeader) : Option String := do
  let encoded := encodeStampHeader header
  unless header.imports.all (plainStampName ·.module) do
    let decoded ← decodeStampHeader? (encoded.split '\n' |>.toStringList).dropLast
    guard (decoded.isModule == header.isModule && decoded.imports == header.imports)
  return s!"{hash} {ident}\n{encoded}"

/--
Whether a stamp file whose metadata is `file` (taken when it was written) may record the identity
of a source whose metadata `mdata` was read at `start`: the source is on the file's device, and its
modification and status change times are at least 2 s before `start` by the clock of the file's
filesystem (the file's modification time, less the time since `start`). An edit in the same clock
tick could keep every part of the identity.
-/
def maySourceStamp (mdata : IO.FS.Metadata) (start : ClockReading) (file : IO.FS.Metadata) :
    BaseIO Bool := do
  let .ok elapsed ← start.elapsed.toBaseIO | return false
  let before := systemTimeNanos file.modified - elapsed
  let racy (t : IO.FS.SystemTime) := systemTimeNanos t + 2000000000 > before
  return file.device == mdata.device && !racy mdata.modified && !racy mdata.statusChanged

/--
The hash and the parsed header of the source of `mod`, whose metadata `mdata` was read at `start`.

Unless `--rehash` is set, a source stamp (in `Module.sourceStampFile`) that records the source's
current identity gives both, and the source is not read. Otherwise the source is read, hashed and
parsed, and unless the build is `--no-build` (which writes nothing to the build directory), the
stamp of the current identity is set for a later write of the stamp queue (`setStamp`,
`maySourceStamp`).
-/
def Module.fetchSourceInfo (mod : Module) (mdata : IO.FS.Metadata) (start : ClockReading)
    (ident : String) : JobM (Hash × ModuleHeader) := do
  let key := mod.name.toString
  if (← getTrustHash) then
    if let some stamp ← (← getStamps).find? mod.sourceStampFile key then
      if let some info := readSourceStamp? stamp ident then
        return info
  let path := mod.leanFile
  let contents ← IO.FS.readFile path
  let hash := Hash.ofText contents
  let header ← Lean.parseImports' contents path.toString
  unless (← getNoBuild) do
    if let some stamp := sourceStamp? hash ident header then
      setStamp mod.sourceStampFile key stamp (maySourceStamp mdata start)
  return (hash, header)

/-- Parse the header of a Lean file from its source. -/
def Module.recFetchInput (mod : Module) : FetchM (Job ModuleInput) := Job.async do
  let path := mod.leanFile
  -- The metadata, then the contents: a stamp never pairs an identity with older contents, and
  -- `buildLean` compares the modification time after `lean` exits
  let start ← ClockReading.now
  let mdata ← path.metadata
  let ident := sourceStampIdentity mdata
  let (hash, header) ← mod.fetchSourceInfo mdata start ident
  let trace := {caption := path.toString, mtime := mdata.modified, hash}
  setTrace trace
  let imports ← header.imports.mapM fun imp => do
    return ⟨imp, (← findModule? imp.module)⟩
  return {path, header, imports, trace}

/-- The `ModuleFacetConfig` for the builtin `inputFacet`. -/
public def Module.inputFacetConfig : ModuleFacetConfig inputFacet :=
  mkFacetJobConfig recFetchInput (buildable := false)

/-- The `ModuleFacetConfig` for the builtin `leanFacet`. -/
public def Module.leanFacetConfig : ModuleFacetConfig leanFacet :=
  mkFacetJobConfig fun mod =>
    return (← mod.input.fetch).map (sync := true) (·.path)

/-- The `ModuleFacetConfig` for the builtin `headerFacet`. -/
public def Module.headerFacetConfig : ModuleFacetConfig headerFacet :=
   mkFacetJobConfig (buildable := false) fun mod =>
    return (← mod.input.fetch).map (sync := true) (·.header)

/-- Compute an `Array` of a module's direct local imports from its header. -/
def Module.recParseImports (mod : Module) : FetchM (Job (Array Module)) := do
  (← mod.input.fetch).mapM (sync := true) fun input => do
    let mods := input.imports.foldl (init := OrdModuleSet.empty) fun set imp =>
      match imp.module? with | some mod => set.insert mod | none => set
    return mods.toArray

/-- The `ModuleFacetConfig` for the builtin `importsFacet`. -/
public def Module.importsFacetConfig : ModuleFacetConfig importsFacet :=
  mkFacetJobConfig recParseImports (buildable := false)

structure ModuleImportData where
  module : Module
  transImports : Job (Array Module)
  includeSelf : Bool

@[inline] def collectImportsAux
  (fileName : String) (imports : Array Module)
  (f : Module → FetchM (Bool × Job (Array Module)))
: FetchM (Job (Array Module)) := do
  let imps ← imports.mapM fun imp => do
    let (includeSelf, transImports) ← f imp
    return {module := imp, transImports, includeSelf : ModuleImportData}
  -- One fold once every import is done (see `Job.zipWithAll`).
  let tasks := imps.toList.map (·.transImports.task)
  return Job.ofTask <| Task.mapList (sync := true) (tasks := tasks) fun rs =>
    let r := (imps.toList.zip rs).foldl (init := (.ok .empty {} : JobResult OrdModuleSet)) fun r (imp, ri) =>
      match ri with
      | .ok transImps _ =>
        match r with
        | .ok impSet s => .ok (importClosureStep impSet imp.module imp.includeSelf transImps) s
        | .error e s => .error e s
      | .error _ si =>
        -- A canceled import (`--fail-fast`) cancels the importer and is not a bad import, unless it
        -- also failed: a result whose log holds an error is a failure (see `JobResult.isCanceled`).
        -- The threshold is error level, not the monitor's `failLv`.
        if si.canceled && !(si.log.maxLv ≥ .error) then
          match r with
          | .ok _ s => .error s.log.endPos
            {s.logEntry (.trace "canceled after earlier build failure") with canceled := true}
          | .error e s => .error e {s with canceled := true}
        else
          let entry := LogEntry.error s!"{fileName}: bad import '{imp.module.name}'"
          match r with
          | .ok _ s => .error 0 (s.logEntry entry)
          | .error e s => .error e (s.logEntry entry)
    match r with
    | .ok impSet s => .ok impSet.toArray s
    | .error e s => .error e s

def computeTransImportsAux
  (fileName : String) (imports : Array Module)
: FetchM (Job (Array Module)) := do
  collectImportsAux fileName imports fun imp =>
    (true, ·) <$> imp.transImports.fetch

/-- Recursively compute a module's transitive imports. -/
def Module.recComputeTransImports (mod : Module) : FetchM (Job (Array Module)) := ensureJob do
  inline <| computeTransImportsAux mod.relLeanFile.toString (← (← mod.imports.fetch).await)

/-- The `ModuleFacetConfig` for the builtin `transImportsFacet`. -/
public def Module.transImportsFacetConfig : ModuleFacetConfig transImportsFacet :=
  mkFacetJobConfig recComputeTransImports (buildable := false)

def computePrecompileImportsAux
  (fileName : String) (imports : Array Module)
: FetchM (Job (Array Module)) := do
  collectImportsAux fileName imports fun imp =>
    -- `imp.shouldPrecompile` implies `imp.lib.shouldPrecompile`
    (imp.lib.shouldPrecompile, ·) <$> imp.precompileImports.fetch

/-- Recursively compute a module's precompiled imports. -/
def Module.recComputePrecompileImports (mod : Module) : FetchM (Job (Array Module)) := ensureJob do
  inline <| computePrecompileImportsAux mod.relLeanFile.toString (← (← mod.imports.fetch).await)

/-- The `ModuleFacetConfig` for the builtin `precompileImportsFacet`. -/
public def Module.precompileImportsFacetConfig : ModuleFacetConfig precompileImportsFacet :=
  mkFacetJobConfig recComputePrecompileImports (buildable := false)

/--
Computes the transitive dynamic libraries of a module's imports (`importLibs`).
Modules from the same library are loaded individually, while modules
from other libraries are loaded as part of the whole library.
-/
def Module.fetchImportLibs
  (self : Module) (imps : Array Module)
  (precompileModules : Bool) (precompileImports : Bool)
: FetchM (Array (Job Dynlib)) := do
  let libs := importLibs (some self.lib.name) imps (·.lib.name) (·.lib.shouldPrecompile)
    precompileModules precompileImports
  libs.mapM fun
    | .module imp => imp.dynlib.fetch
    | .library imp => imp.lib.shared.fetch

/--
Fetches the library dynlibs of a list of non-local imports (`importLibs`).
Modules are loaded as part of their whole library.
-/
def fetchImportLibs
  (mods : Array Module) : FetchM (Job (Array Dynlib))
:= do
  let libs := importLibs none mods (·.lib.name) (·.lib.shouldPrecompile) false false
  let jobs ← libs.mapM fun
    | .module imp | .library imp => imp.lib.shared.fetch
  return Job.collectArray jobs "import dynlibs"

def getNeutralLoadPath (sysroot? : Option FilePath) : FetchM (Dynlib → Option (String × Bool)) := do
  let packages := (← getWorkspace).packages
  let localSysroot := (← getLeanInstall).sysroot
  let localReal ← (IO.FS.realPath localSysroot).catchExceptions fun _ => pure localSysroot
  let sysroot := sysroot?.getD localReal
  let lakeLib := (← getLakeInstall).sharedDynlib.path
  return fun lib => Id.run do
    let p := lib.path
    if let some rel := pathBelow? localSysroot p <|> pathBelow? localReal p then
      return some (s!"{sysroot}/{rel}", false)
    if p == lakeLib then return some (s!"{sysroot}/lib/lean/libLake_shared.so", false)
    for pkg in packages do
      if (remoteBuildPath pkg p).isSome then
        if lib.plugin && p.fileName == some s!"{lib.name}.so" then
          return some (s!"native/{remotePackageName pkg}/module/{lib.name}.so", true)
        return some (remoteLibraryPath pkg lib.name, true)
    return none

/--
Topologically sorts the library dependency tree (`loadOrder`): by name, or by `key?`.
Libraries come *after* their dependencies.
-/
def mkLoadOrder (libs : Array Dynlib) (key? : Option (Dynlib → String) := none) :
    FetchM (Array Dynlib) := do
  let ordered := match key? with
    | none => loadOrder libs (·.name) (·.deps) (·.runtimeOnlyDeps)
    | some key => Id.run do
      let sort (ls : Array Dynlib) := (ls.map fun lib => (key lib, lib)).qsort (fun a b => a.1 < b.1) |>.map Prod.snd
      return loadOrder (sort libs) (·.path.toString)
        (fun l => sort (l.deps ++ l.runtimeOnlyDeps)) (fun _ => #[])
  match ordered with
  | .ok order => pure order
  | .error cycle => error s!"library dependency cycle:\n{formatCycle cycle}"

structure ModuleDeps where
  dynlibs : Array Dynlib := #[]
  plugins : Array Dynlib := #[]
  deriving Inhabited, Repr

/--
A module's shared libraries and plugins (`computeModuleDeps`), from its import libraries in load order (`impLibs`,
`loadOrder`), its package's external libraries, and its declared shared libraries and plugins: the import libraries
that are plugins (`isPlugin`) go with the plugins, the others with the shared libraries. When anything loads, Lake's
own shared library (`lakeShared?`, given on macOS) goes first among the plugins.
-/
def moduleLoadLists (impLibs externLibs dynlibs plugins : Array Dynlib) (lakeShared? : Option Dynlib) :
    Array Dynlib × Array Dynlib := Id.run do
  let mut dynlibs := externLibs ++ dynlibs
  let mut plugins := plugins
  for impLib in impLibs do
    if impLib.plugin then
      plugins := plugins.push impLib
    else
      dynlibs := dynlibs.push impLib
  if let some lakeShared := lakeShared? then
    if !(plugins.isEmpty && dynlibs.isEmpty) then
      plugins := plugins.insertIdx 0 lakeShared
  return (dynlibs, plugins)

def computeModuleDeps
  (impLibs : Array Dynlib) (externLibs : Array Dynlib)
  (dynlibs : Array Dynlib) (plugins : Array Dynlib)
: FetchM ModuleDeps := do
  /-
  Requirements:
  * Lean wants the external library symbols before module symbols.
  * Unix requires the file extension of the dynlib.
  * For some reason, building from the Lean server requires full paths.
    Everything else loads fine with just the augmented library path.
  * Linux needs the augmented path to resolve nested dependencies in dynlibs.
  -/
  let neutralKey? ← if impLibs.isEmpty then pure none else
    (← getLakeEnv).remoteExec?.mapM fun cfg => do
      let path ← getNeutralLoadPath cfg.sysroot?
      return fun lib => (path lib).map Prod.fst |>.getD lib.path.toString
  let impLibs ← mkLoadOrder impLibs neutralKey?
  /-
  On Linux, a dynlib that uses Lake symbols is linked against `libLake_shared.so` (`--as-needed`), which the loader
  finds through the toolchain's `lib/lean` on the compile's `LD_LIBRARY_PATH` (`compileEnv`): `bin/lean`'s `DT_RUNPATH`
  does not apply to a loaded library's own dependencies. macOS can resolve the dylib but needs it loaded as a plugin to
  run its initializers, see https://github.com/leanprover/lean4/issues/7388.
  -/
  let lakeShared? ← if Platform.isOSX then some <$> (·.sharedDynlib) <$> getLakeInstall else pure none
  let (dynlibs, plugins) := moduleLoadLists impLibs externLibs dynlibs plugins lakeShared?
  return {dynlibs, plugins}

/--
The build's slot walk (`walkSlots`), from the build store `snap`: a module's imports are its header's,
resolved (`Module.input`), and its slot comes from its export information (`Module.fetchExportInfo`). A setup hands
of a module-system file's public slot only the parts `handedSlot` names (`HandedSlot.rows?`).
-/
@[inline] def exportSlotWalk (snap : BuildStore) : SlotWalk FetchM Module ModuleImport ImportArtifacts where
  name := (·.name)
  imports mod := do return (← (← fetchFrom snap mod.input).await).imports
  target := (·.module?)
  importAll := (·.importAll)
  isExported := (·.isExported)
  isMeta := (·.isMeta)
  slot mod all := do
    let info ← (← mod.fetchExportInfo snap).await
    return if all then info.allArts else info.arts
  kind arts := slotKind arts.toArrays
  hand h arts :=
    match h.rows? arts.olean?.toArray arts.oleanServer?.toArray arts.irSig?.toArray arts.irParts with
    | some rows => .ofArrays rows
    | none => arts

/-- The direct imports of the module `self` that the slot walk starts from (`DirectImport.ofMention?`). -/
def directImportsOf (self : Name) (imports : Array ModuleImport) : Array (DirectImport Module) :=
  imports.filterMap fun imp => DirectImport.ofMention? self imp.toImport imp.module?

/--
The artifacts of every module that the module `self`, whose header's resolved imports are `directImports`, loads at
`level`, as a setup for `hand` hands them (`walkSlots`).
-/
def fetchTransImportArts
  (self : Name) (directImports : Array ModuleImport) (level : ImporterLevel) (hand : ImportArtsFor)
: FetchM (NameMap ImportArtifacts) := do
  walkSlots (exportSlotWalk (← getBuildStoreSnapshot)) level hand (directImportsOf self directImports)

/-- What a module's import data gives the setups of its importers outside the module system, constant for the build
(`BuildContext.moduleCells`): its artifacts at the private level (`ModuleMetaExportInfo.allArts`) and its imports that
are workspace modules. -/
structure ModuleCell where
  allArts : ImportArtifacts
  children : Array Module
  deriving TypeName

/-- The build's module cells (`BuildContext.moduleCells`) as they are now. -/
def moduleCellsSnapshot : FetchM (PHashMap Name Dynamic) := do
  let ctx ← getBuildContext
  (ctx.moduleCells.atomically get : BaseIO _)

/-- The build's cell of `mod` (`ModuleCell`): the one `fresh` (made by this walk) or `cells` (the build's) holds, else
one made now from the jobs `exportSlotWalk` awaits for `mod`, added to `fresh`. -/
def cellFor (snap : BuildStore) (cells : PHashMap Name Dynamic) (fresh : Std.HashMap Name ModuleCell) (mod : Module) :
    FetchM (ModuleCell × Std.HashMap Name ModuleCell) := do
  if let some c := fresh[mod.name]? then return (c, fresh)
  if let some c := (cells.find? mod.name).bind (·.get? ModuleCell) then return (c, fresh)
  let info ← (← mod.fetchExportInfo snap).await
  let input ← (← fetchFrom snap mod.input).await
  let c : ModuleCell := {allArts := info.allArts, children := input.imports.filterMap (·.module?)}
  return (c, fresh.insert mod.name c)

/-- The cell of `mod` (`cellFor`), made at most once in a walk, which keeps the cells it made. -/
def cellIn (snap : BuildStore) (cells : PHashMap Name Dynamic) (mod : Module) :
    StateT (Std.HashMap Name ModuleCell) FetchM ModuleCell := do
  let (c, fresh) ← cellFor snap cells (← get) mod
  set fresh
  return c

/--
The slot walk (`walkSlots`) of an importer that is not a module-system file, over cells (`cellIn`): a
module's imports are its cell's children, and its slot is its cell's `allArts`. Such an importer reaches every import
at the private level, so the walk reads no flag of a mention but `isMeta`, which is `false` here: the walk never takes
a module again for a `meta import`, which would not change its slot.
-/
@[inline] def cellSlotWalk (snap : BuildStore) (cells : PHashMap Name Dynamic) :
    SlotWalk (StateT (Std.HashMap Name ModuleCell) FetchM) Module Module ImportArtifacts where
  name := (·.name)
  imports mod := do return (← cellIn snap cells mod).children
  target := some
  importAll _ := true
  isExported _ := true
  isMeta _ := false
  slot mod _ := do return (← cellIn snap cells mod).allArts
  kind arts := slotKind arts.toArrays
  -- an importer outside the module system is handed every part (`HandedSlot.whole`)
  hand _ arts := arts

/--
`fetchTransImportArts` of an importer that is not a module-system file (`mkModuleSetup`): the same walk over the
build's cells of the modules it reaches (`cellSlotWalk`, `BuildContext.moduleCells`), each made once per build from the
jobs `exportSlotWalk` awaits, where `fetchTransImportArts` awaits every module's jobs again for each importer. The cells
it made are added in one update.
-/
def fetchCellImportArts (self : Name) (directImports : Array ModuleImport) : FetchM (NameMap ImportArtifacts) := do
  let snap ← getBuildStoreSnapshot
  let cells ← moduleCellsSnapshot
  let walk := walkSlots (cellSlotWalk snap cells) .legacy .build (directImportsOf self directImports)
  let (s, fresh) ← walk.run {}
  unless fresh.isEmpty do
    let ctx ← getBuildContext
    (ctx.moduleCells.atomically <| modify fun m =>
      fresh.fold (fun m k v => m.insert k (Dynamic.mk v)) m : BaseIO Unit)
  return s

def ModuleImportInfo.nil (modName : Name) : ModuleImportInfo where
  directArts := {}
  trace := .nil s!"imports"
  transTrace := .nil s!"{modName} transitive imports (public)"
  metaTransTrace := .nil s!"{modName} transitive imports (meta)"
  allTransTrace := .nil s!"{modName} transitive imports (all)"
  legacyTransTrace := .nil s!"{modName} transitive imports (legacy)"
  irSigTrace := .nil s!"imports (leanir)"
  irSigTransTrace := .nil s!"{modName} transitive imports (leanir)"
  serverTrace := .nil s!"imports (server)"
  serverTransTrace := .nil s!"{modName} transitive imports (server)"
  serverAllTransTrace := .nil s!"{modName} transitive imports (server, all)"
  irTransTrace := .nil s!"{modName} transitive imports (IR)"
  irSigAllTransTrace := .nil s!"{modName} transitive imports (leanir, all)"

def ModuleMetaExportInfo.disambiguationHash
  (self : ModuleMetaExportInfo) (nonModule : Bool) (imp : Import)
: Hash :=
  if nonModule then
    self.legacyTransTrace.hash.mix self.allArtsTrace.hash
  else if imp.importAll then
    let h := self.allTransTrace.hash.mix self.allArtsTrace.hash
    -- `meta import all`: as `ModuleImportInfo.addImport` keys it
    if imp.isMeta then h.mix self.metaTransTrace.hash else h
  else if imp.isMeta then
    self.metaTransTrace.hash.mix self.metaArtsTrace.hash
  else
    self.transTrace.hash.mix self.artsTrace.hash

def ModuleImportInfo.addImport
  (info : ModuleImportInfo) (level : ImporterLevel)
  (imp : Import) (expInfo : ModuleMetaExportInfo)
: ModuleImportInfo :=
  let nonModule := !level.isModule
  let info := {info with
    directArts := addDirectSlot level imp info.directArts fun all =>
      if all then expInfo.allArts else expInfo.arts
    trace :=
      -- the private artifacts of the direct slots that take them (`directSlotAll`)
      if directSlotAll level imp then
        if nonModule then
          info.trace.mix expInfo.legacyTransTrace |>.mix expInfo.allArtsTrace.withoutInputs
        else
          let t := info.trace.mix expInfo.allTransTrace |>.mix expInfo.allArtsTrace.withoutInputs
          -- `meta import all`: the loader also reads the IR of each module below (`needsIRTrans`), as under `meta`
          if imp.isMeta then t.mix expInfo.metaTransTrace else t
      else if imp.isMeta then
        info.trace.mix expInfo.metaTransTrace |>.mix expInfo.metaArtsTrace.withoutInputs
      else
        info.trace.mix expInfo.transTrace |>.mix expInfo.artsTrace.withoutInputs
  }
  let info := {info with
    legacyTransTrace := info.legacyTransTrace
    |>.mix expInfo.legacyTransTrace
    |>.mix expInfo.allArtsTrace.withoutInputs
    |>.withoutInputs
  }
  let info := {info with
    allTransTrace :=
      if imp.importAll then
        let t := info.allTransTrace
          |>.mix expInfo.allTransTrace
          |>.mix expInfo.allArtsTrace.withoutInputs
        (if imp.isMeta then t.mix expInfo.metaTransTrace else t).withoutInputs
      else if imp.isMeta then
        info.allTransTrace
        |>.mix expInfo.metaTransTrace
        |>.mix expInfo.metaArtsTrace.withoutInputs
        |>.withoutInputs
      else
        info.allTransTrace
        |>.mix expInfo.transTrace
        |>.mix expInfo.artsTrace.withoutInputs
        |>.withoutInputs
  }
  let info := {info with
    metaTransTrace := info.metaTransTrace
    |>.mix expInfo.metaTransTrace
    |>.mix expInfo.metaArtsTrace.withoutInputs
    |>.withoutInputs
  }
  let info := {info with
    irSigTrace :=
      if directSlotAll level imp then
        info.irSigTrace
        |>.mix expInfo.allTransTrace
        |>.mix expInfo.allArtsTrace.withoutInputs
        -- the `.ir.sig` of each module below it whose `.olean` `leanir` loads (`ImportArtsFor.leanir`)
        |>.mix expInfo.irSigAllTransTrace
      else
        info.irSigTrace
        |>.mix expInfo.irSigTransTrace
        |>.mix expInfo.irSigArtsTrace.withoutInputs
    irSigAllTransTrace :=
      let t := info.irSigAllTransTrace
        |>.mix expInfo.irSigTransTrace
        |>.mix expInfo.irSigArtsTrace.withoutInputs
      (if imp.importAll then t.mix expInfo.irSigAllTransTrace else t).withoutInputs
  }
  /-
  At the `.server` level (`importModulesCore` with `globalLevel := .server`), the IR of every module the import walk
  reaches is loaded, and its `.olean` and `.olean.server` through `public` imports and `import all`; `meta` changes
  neither.
  -/
  let info := {info with
    serverTrace :=
      if imp.importAll then
        info.serverTrace.mix expInfo.serverAllTransTrace |>.mix expInfo.allArtsTrace.withoutInputs
      else
        info.serverTrace.mix expInfo.serverTransTrace |>.mix expInfo.serverArtsTrace.withoutInputs
    serverTransTrace :=
      if imp.isExported then
        info.serverTransTrace
        |>.mix expInfo.serverTransTrace
        |>.mix expInfo.serverArtsTrace.withoutInputs
        |>.withoutInputs
      else
        info.serverTransTrace
        |>.mix expInfo.irTransTrace
        |>.mix expInfo.irArtsTrace.withoutInputs
        |>.withoutInputs
    serverAllTransTrace :=
      if imp.importAll then
        info.serverAllTransTrace
        |>.mix expInfo.serverAllTransTrace
        |>.mix expInfo.allArtsTrace.withoutInputs
        |>.withoutInputs
      else
        info.serverAllTransTrace
        |>.mix expInfo.serverTransTrace
        |>.mix expInfo.serverArtsTrace.withoutInputs
        |>.withoutInputs
    irTransTrace := info.irTransTrace
      |>.mix expInfo.irTransTrace
      |>.mix expInfo.irArtsTrace.withoutInputs
      |>.withoutInputs
  }
  if imp.isExported then
    {info with
      transTrace :=
        if imp.isMeta then
          info.transTrace
          |>.mix expInfo.metaTransTrace
          |>.mix expInfo.metaArtsTrace.withoutInputs
          |>.withoutInputs
        else
          info.transTrace
          |>.mix expInfo.transTrace
          |>.mix expInfo.artsTrace.withoutInputs
          |>.withoutInputs
      irSigTransTrace := info.irSigTransTrace
      |>.mix expInfo.irSigTransTrace
      |>.mix expInfo.irSigArtsTrace.withoutInputs
      |>.withoutInputs
    }
  else
    info

def Package.discriminant (self : Package) :=
  if self.version == {} then
    self.prettyName
  else
    s!"{self.prettyName}@{self.version}"

/--
Adds `imps`, single-package imports with the jobs of their export information, to the result of `s`
in order. It is the same job as one `s.zipWith (sync := true) (·.addImport level imp ·) job` per
import, but it adds them in one task once all the jobs are done, which keeps the fold linear in the
number of imports (see `Job.zipWithAll`).
-/
def ModuleImportInfo.addImports
  (level : ImporterLevel) (s : Job ModuleImportInfo) (imps : Array (Import × Job ModuleMetaExportInfo))
: Job ModuleImportInfo :=
  if imps.isEmpty then s else
  let rs := Task.mapList (sync := true) id (imps.toList.map (·.2.task))
  Job.ofTask <| s.task.bind (sync := true) fun r =>
  rs.map (sync := true) fun rs =>
    (imps.toList.zip rs).foldl (init := r) fun r ((imp, _), ri) =>
      Job.zipResults (·.addImport level imp ·) r ri

set_option linter.unusedVariables.funArgs false in
def fetchImportInfo
  (fileName : String) (pkgName modName : Name) (header : ModuleHeader)
  (allowNonModules : Bool := false)
: FetchM (Job ModuleImportInfo) := do
  let level := importerLevel header.isModule
  let nonModule := !level.isModule
  -- The fold below reaches an import's own imports only after it awaits that import's header. Fetched here first,
  -- the headers of all the imports are read side by side instead of one after another. A header is fetched only
  -- once its library's extra dependencies (`needs`, `extraDepTargets`) have finished, as `Module.recFetchPreSetup`
  -- awaits them before it reads the source, and not at all when they failed, as then that does not read it either.
  let mut libs : Array (Name × Name × Job Unit) := #[]
  let mut mods : Array Module := #[]
  for imp in header.imports do
    let provs ← findModules imp.module
    unless directProvider modName imp provs matches .self do
      for mod in provs do
        mods := mods.push mod
        unless libs.any fun (p, l, _) => p == mod.pkg.keyName && l == mod.lib.name do
          libs := libs.push (mod.pkg.keyName, mod.lib.name, ← mod.lib.extraDep.fetch)
  let mut ready : Array (Name × Name) := #[]
  for (p, l, job) in libs do
    if (← job.wait?).isSome then ready := ready.push (p, l)
  for mod in mods do
    if ready.contains (mod.pkg.keyName, mod.lib.name) then
      discard mod.header.fetch
  let info := ModuleImportInfo.nil modName
  let impArtsJob : Job ModuleImportInfo := .pure info
  -- `s` holds the imports before `pending`, the single-package imports since, which
  -- `ModuleImportInfo.addImports` adds in one task.
  let init : Job ModuleImportInfo × Array (Import × Job ModuleMetaExportInfo) := (impArtsJob, #[])
  let (s, pending) ← header.imports.foldlM (init := init) fun (s, pending) imp => do
    let provs ← findModules imp.module
    let provider := directProvider modName imp provs
    if provider matches .self then
      logError s!"{fileName}: module imports itself"
      return (.error, #[])
    if nonModule && !allowNonModules then
      if let some mod := provs.find? (·.requiresModuleSystem) then
        if pkgName == mod.pkg.keyName then
          logWarning s!"{fileName}: missing `module` header as required \
            by the `requiresModuleSystem` option"
        else
          logWarning s!"{fileName}: imports `{imp.module}` from package \
            `{mod.pkg.prettyName}`, which is designed for use with the module \
            system; consider adding `module` to the start of this file"
    let .some mods hpos := provider
      | return (← addToolchainImport s imp, pending)
    let n := mods.size
    if n = 1 then -- common fast path
      let mod := mods[0]
      -- Remark: We've decided to disable this check for now
      -- if imp.importAll && !mod.allowImportAll && pkgName != mod.pkg.keyName then
      --   logError s!"{fileName}: cannot `import all` \
      --     the module `{imp.module}` from the package `{mod.pkg.discriminant}`"
      --   return .error
      let importJob ← mod.fetchExportInfo
      return (s, pending.push (imp, importJob))
    else
      -- Remark: We've decided to disable this check for now
      -- let isImportable (mod) :=
      --   mod.allowImportAll || pkgName == mod.pkg.keyName
      -- let allImportable :=
      --   if imp.importAll then
      --     mods.all isImportable
      --   else true
      -- unless allImportable do
      --   let msg := s!"{fileName}: cannot `import all` the module `{imp.module}` \
      --     from the following packages:"
      --   let msg := mods.foldl (init := msg) fun msg mod =>
      --     if isImportable mod then
      --       msg
      --     else
      --       s!"{msg}\n  {mod.pkg.discriminant}"
      --   logError msg
      --   return .error
      let s := ModuleImportInfo.addImports level s pending
      let mods : Vector Module n := .mk mods rfl
      let expInfosJob ← Job.collectVector <$> mods.mapM (·.fetchExportInfo)
      let s ← s.bindM (sync := true) fun impInfo => do
        expInfosJob.mapM (sync := true) fun expInfos => do
          let hashes := expInfos.toArray.map (·.disambiguationHash nonModule imp)
          unless providersAgree hashes do
            let msg := s!"{fileName}: could not disambiguate the module `{imp.module}`; \
              multiple packages provide distinct definitions:"
            let msg := n.fold (init := msg) fun i h s =>
              let hash := expInfos[i].disambiguationHash nonModule imp
              s!"{s}\n  {mods[i].pkg.discriminant} (hash: {hash})"
            error msg
          -- the setup takes the first provider (`Workspace.findModule?`)
          return impInfo.addImport level imp (expInfos[0]'hpos)
      return (s, #[])
  return ModuleImportInfo.addImports level s pending

/-- The `ModuleFacetConfig` for the builtin `importInfoFacet`. -/
public def Module.importInfoFacetConfig : ModuleFacetConfig importInfoFacet :=
  mkFacetJobConfig fun mod => do
    let header ← (← mod.header.fetch).await
    fetchImportInfo mod.relLeanFile.toString mod.pkg.keyName mod.name header
      (allowNonModules := mod.allowNonModules)

def noServerOLeanError :=
  "No server olean generated. Ensure the module system is enabled."

def noPrivateOLeanError :=
  "No private olean generated. Ensure the module system is enabled."

def noIRError :=
  "No `.ir` generated. Ensure the module system is enabled."

def noIRSigError :=
  "No `.ir.sig` generated. Ensure the module system is enabled."

def noCError :=
  "No `.c` generated. This may be a bug in Lean or Lake."

/-- The name by which `Module.buildLean` knows a file it hands a compile: absolute (against Lake's working directory
`cwd`) and normalized. -/
def handedName (cwd p : FilePath) : String := (normalizePath (cwd / p)).getD (cwd / p).toString

/--
Records in the build's `BuildContext.importIds` the hash of each of `arts`, which become import artifacts, with the
object Lake stored with it (`Artifact.id?` and `state?`) where that is still the object at its path; otherwise the
first compile handed the file reads its bytes (`Module.buildLean`). A file that two artifacts of the build give
different hashes gets none.
-/
def recordImportIds (arts : Array Artifact) : JobM Unit := do
  let cwd ← IO.currentDir
  let ctx ← getBuildContext
  let ids ← arts.mapM fun a => do
    let known? ← match a.id?, a.state? with
      | some id, some st => pure (if (← fileObj? a.path) == some (id, st) then some (id, st) else none)
      | _, _ => pure none
    return (handedName cwd a.path, a.hash, known?)
  let record (m : Std.HashMap String (Option (Hash × Option FileObj))) (x : String × Hash × Option FileObj) :=
    let (k, h, known?) := x
    match m.get? k with
    | none => m.insert k (some (h, known?))
    | some (some (h', known'?)) =>
      if h' != h then m.insert k none
      else if known'?.isNone && known?.isSome then m.insert k (some (h, known?))
      else m
    | some none => m
  (ctx.importIds.atomically (modify fun m => ids.foldl record m) : BaseIO Unit)

/-- The export info of the module `modName` from its source's trace, its `.olean` and its import info. -/
def mkExportInfo (modName : Name) (srcTrace : BuildTrace) (olean : Artifact) (importInfo : ModuleImportInfo) :
    ModuleExportInfo where
  srcTrace
  arts := .ofArrays <| (SlotFiles.legacy olean.path).slot (all := false)
  artsTrace := BuildTrace.nil s!"{modName}:importArts" |>.mix olean.trace
  transTrace := importInfo.transTrace

/-- Computes the import artifacts and transitive import trace of a module's imports. -/
def Module.computeExportInfo (mod : Module) : FetchM (Job ModuleExportInfo) := do
  (← mod.elabArts.fetch).mapM (sync := true) fun arts => do
    let input ← (← mod.input.fetch).await
    let importInfo ← (← mod.importInfo.fetch).await
    -- Test hook, which only waits: with `LAKE_TEST_HOLD_RECORD`, a module whose `<dir>/<module>.hold` exists is held
    -- after its outputs are hashed and before their identities are recorded for its importers (Lake writes
    -- `<dir>/<module>.started` and waits for `<dir>/<module>.go`)
    if let some dir := (← IO.getEnv "LAKE_TEST_HOLD_RECORD").map FilePath.mk then
      if ← (dir / s!"{mod.name}.hold").pathExists then
        IO.FS.writeFile (dir / s!"{mod.name}.started") ""
        repeat
          if ← (dir / s!"{mod.name}.go").pathExists then break
          IO.sleep 20
    recordImportIds #[arts.olean]
    return mkExportInfo mod.name input.trace arts.olean importInfo

/-- The `ModuleFacetConfig` for the builtin `exportInfoFacet`. -/
public def Module.exportInfoFacetConfig : ModuleFacetConfig exportInfoFacet :=
  mkFacetJobConfig computeExportInfo (buildable := false)

/-- The export info with IR of the module `modName` from its export info `info`, its outputs with IR `arts` (`irArts`)
and its import info. -/
def mkMetaExportInfo (modName : Name) (info : ModuleExportInfo) (arts : ModuleOutputArtifacts)
    (importInfo : ModuleImportInfo) : Except String ModuleMetaExportInfo := do
  let metaArtsTrace := BuildTrace.nil s!"{modName}:importArts (meta)"
  let irSigArtsTrace := BuildTrace.nil s!"{modName}:importArts (leanir)"
  let allArtsTrace := BuildTrace.nil s!"{modName}:importAllArts"
  let serverArtsTrace := BuildTrace.nil s!"{modName}:importArts (server)"
  let irArtsTrace := BuildTrace.nil s!"{modName}:importArts (IR)"
  if arts.isModule then
    let some oleanServer := arts.oleanServer?
      | throw noServerOLeanError
    let some oleanPrivate := arts.oleanPrivate?
      | throw noPrivateOLeanError
    let some irSig := arts.irSig?
      | throw noIRSigError
    let some ir := arts.ir?
      | throw noIRError
    let files := SlotFiles.module arts.olean.path oleanServer.path oleanPrivate.path irSig.path ir.path
    return {info with
      -- Every part but `.olean.private`, as the server reads them. A command-line build loads `.olean.server` only with
      -- `.olean.private` (`import all`, or an importer outside the module system) or at the `.server` level
      -- (`Elab.inServer`), and IR only through `meta`, `import all` or the `.server` level
      -- (`ImportArtifacts.oleanParts`, `importModulesCore`). Each importer's trace has what it loads of them
      -- (`metaArtsTrace`, `allArtsTrace`, `serverArtsTrace`, `irArtsTrace`), and a build's setup hands only those parts
      -- (`ImportArtsFor`), as `artsTrace` keys only the `.olean`
      arts := .ofArrays <| files.slot (all := false)
      metaArtsTrace := metaArtsTrace.mix arts.olean.trace |>.mix irSig.trace |>.mix ir.trace
      irSigArtsTrace := irSigArtsTrace.mix arts.olean.trace |>.mix irSig.trace
      allArts := .ofArrays <| files.slot (all := true)
      allArtsTrace := allArtsTrace.mix
        arts.olean.trace |>.mix oleanServer.trace |>.mix oleanPrivate.trace
        |>.mix irSig.trace |>.mix ir.trace
      serverArtsTrace := serverArtsTrace.mix
        arts.olean.trace |>.mix oleanServer.trace |>.mix irSig.trace |>.mix ir.trace
      irArtsTrace := irArtsTrace.mix irSig.trace |>.mix ir.trace
      transTrace := importInfo.transTrace
      metaTransTrace := importInfo.metaTransTrace
      allTransTrace := importInfo.allTransTrace
      legacyTransTrace := importInfo.legacyTransTrace
      irSigTransTrace := importInfo.irSigTransTrace
      serverTransTrace := importInfo.serverTransTrace
      serverAllTransTrace := importInfo.serverAllTransTrace
      irTransTrace := importInfo.irTransTrace
      irSigAllTransTrace := importInfo.irSigAllTransTrace
    }
  else
    return {info with
      metaArtsTrace := metaArtsTrace.mix arts.olean.trace
      irSigArtsTrace := irSigArtsTrace.mix arts.olean.trace
      allArts := .ofArrays <| (SlotFiles.legacy arts.olean.path).slot (all := true)
      allArtsTrace:= allArtsTrace.mix arts.olean.trace
      serverArtsTrace := serverArtsTrace.mix arts.olean.trace
      irArtsTrace := irArtsTrace.mix arts.olean.trace
      transTrace := importInfo.transTrace
      metaTransTrace := importInfo.metaTransTrace
      allTransTrace := importInfo.allTransTrace
      legacyTransTrace := importInfo.legacyTransTrace
      irSigTransTrace := importInfo.irSigTransTrace
      serverTransTrace := importInfo.serverTransTrace
      serverAllTransTrace := importInfo.serverAllTransTrace
      irTransTrace := importInfo.irTransTrace
      irSigAllTransTrace := importInfo.irSigAllTransTrace
    }

/-- Like `computeExportInfo`, but includes IR produced by a postponed code generation. -/
def Module.computeMetaExportInfo (mod : Module) : FetchM (Job ModuleMetaExportInfo) := do
  let irJob ← mod.irArts.fetch
  let expInfoJob ← mod.exportInfo.fetch
  irJob.bindM (sync := true) fun arts =>
  expInfoJob.mapM (sync := true) fun info => do
    let importInfo ← (← mod.importInfo.fetch).await
    recordImportIds <| #[arts.olean] ++ arts.oleanServer?.toArray ++ arts.oleanPrivate?.toArray ++
      arts.irSig?.toArray ++ arts.ir?.toArray
    match mkMetaExportInfo mod.name info arts importInfo with
    | .ok info => return info
    | .error e => error e

/-- The `ModuleFacetConfig` for the builtin `metaExportInfoFacet`. -/
public def Module.metaExportInfoFacetConfig : ModuleFacetConfig metaExportInfoFacet :=
  mkFacetJobConfig computeMetaExportInfo (buildable := false)

/-- The `ModuleFacetConfig` for the builtin `importArtsFacet`. -/
public def Module.importArtsFacetConfig : ModuleFacetConfig importArtsFacet :=
  mkFacetJobConfig fun mod =>
    return (← mod.exportInfo.fetch).mapOk (sync := true) fun i s =>
      .ok i.arts {s with trace := i.artsTrace}

/-- The `ModuleFacetConfig` for the builtin `importAllArtsFacet`. -/
public def Module.importAllArtsFacetConfig : ModuleFacetConfig importAllArtsFacet :=
  mkFacetJobConfig fun mod =>
    return (← mod.metaExportInfo.fetch).mapOk (sync := true) fun i s =>
      .ok i.arts {s with trace := i.allArtsTrace}

/-- The job of the module's imports whose shared libraries it loads (`Module.fetchLibJobs`): its transitive imports
when it precompiles its imports, else its precompiled imports. -/
def Module.fetchPrecompileImports (mod : Module) : FetchM (Job (Array Module)) :=
  if mod.shouldPrecompileImports then mod.transImports.fetch else mod.precompileImports.fetch

/-- The jobs of the shared libraries that a module loads (`Module.fetchLibJobs`), in groups, each with its trace's
caption. -/
structure ModuleLibJobs where
  importLibs : String × Array (Job Dynlib)
  externLibs : String × Array (Job Dynlib)
  dynlibs : String × Array (Job Dynlib)
  plugins : String × Array (Job Dynlib)

/-- The jobs of the shared libraries that the module loads, given the imports whose libraries it loads (`imps`,
`Module.fetchPrecompileImports`). -/
def Module.fetchLibJobs (mod : Module) (imps : Array Module) : FetchM ModuleLibJobs :=
  return {
    importLibs := ("import dynlibs", ← mod.fetchImportLibs imps mod.shouldPrecompile mod.shouldPrecompileImports)
    externLibs := ("package external libraries",
      ← if mod.shouldPrecompileImports then mod.pkg.externLibs.mapM (·.dynlib.fetch) else pure #[])
    dynlibs := ("module dynlibs", ← mod.dynlibs.mapM (·.fetchIn mod.pkg))
    plugins := ("module plugins", ← mod.plugins.mapM (·.fetchIn mod.pkg))
  }

/--
The module's library trace (`recFetchPreSetup`): the hash of the bytes of each shared library and plugin its compile
loads (`ModulePreSetup.libFiles`), in load order, the dependencies of its imports' libraries included, so that the
trace holds exactly what the compile can execute.
-/
def loadedLibsTrace (libFiles : Array (FilePath × Option Hash)) : BuildTrace :=
  libFiles.foldl (init := .nil "libs") fun t (p, h?) =>
    let name := p.fileName.getD p.toString
    t.mix <| match h? with
      | some h => .ofHash h name
      | none => pureTrace "absent" name

/-- The `input_dir`s among the library's `needs`, by their declarations: a compile's listing of one is keyed by the
names it held (`ModulePreSetup.neededListings`). -/
def LeanLib.neededInputDirs (self : LeanLib) : FetchM (Array FilePath) := do
  let ws ← getWorkspace
  let mut out := #[]
  for key in self.config.needs do
    let target? := match key with
      | .packageTarget p t | .facet (.packageTarget p t) _ => some (p, t)
      | _ => none
    let some (p, t) := target? | continue
    let pkg := if p.isAnonymous then some self.pkg else ws.findPackageByName? p
    let some pkg := pkg | continue
    let some decl := pkg.findTargetDecl? t | continue
    if let some cfg := decl.config? InputDir.configKind then out := out.push (pkg.dir / cfg.path)
  return out

/-- The sorted names of every entry of `dir`, or `none` if it does not exist, as a compile's read record lists them. -/
def listingNames (dir : FilePath) : IO (Option (Array String)) := do
  match ← dir.readDir.toBaseIO with
  | .ok entries => return some ((entries.map (·.fileName)).qsort (· < ·))
  | .error _ => return none

/--
The files among the library's `needs` that compile-time code may read, each as its path and whether Lake hashes it as
text: each `input_file`, and each file of each `input_dir` that its filter takes (listed as the target lists them), by
their declarations (not by a trace's caption, which names no typed path). Any other target is not among them.
-/
def LeanLib.neededInputFiles (self : LeanLib) : FetchM (Array (FilePath × Bool)) := do
  let ws ← getWorkspace
  let mut out := #[]
  for key in self.config.needs do
    let target? := match key with
      | .packageTarget p t | .facet (.packageTarget p t) _ => some (p, t)
      | _ => none
    let some (p, t) := target? | continue
    let pkg := if p.isAnonymous then some self.pkg else ws.findPackageByName? p
    let some pkg := pkg | continue
    let some decl := pkg.findTargetDecl? t | continue
    if let some cfg := decl.config? InputFile.configKind then
      out := out.push (pkg.dir / cfg.path, cfg.text)
    else if let some cfg := decl.config? InputDir.configKind then
      let files ← (← inputDir (pkg.dir / cfg.path) cfg.text cfg.filter.matches).await
      out := out ++ files.map (·, cfg.text)
  return out

/--
The hashes this process took of the files it hands compiles (`handedFileHash`), each with the object it read the bytes
from at rest (`withFileObj`). A persistent map: every module job updates it, and a value shared between threads is
never updated in place, so an array-backed map would be copied whole on every update.
-/
builtin_initialize handedHashes : IO.Ref (Lean.PersistentHashMap String (FileObj × Hash)) ← IO.mkRef {}

/--
The hash of the bytes of `p`, a file Lake hands a compile (`ModulePreSetup.neededFiles`, `ModulePreSetup.libFiles`), or
`none` if it cannot be read: taken again only where `p` is no longer the object, at rest, that the last hash of this
process was read from (`handedHashes`), as git's index refreshes a file, so the modules of a library hash its `needs`
files and a shared dynlib once per build.
-/
def handedFileHash (p : FilePath) : BaseIO (Option Hash) := do
  if let some obj ← fileObj? p then
    if let some (o, h) := (← handedHashes.get).find? p.toString then
      if o == obj then return some h
  let (h?, obj?) ← withFileObj p (computeBinFileHash p).toBaseIO
  let .ok h := h? | return none
  if let some o := obj? then handedHashes.modify (·.insert p.toString (o, h))
  return some h

/--
The first file the compile is handed besides its setup and imports (`ModulePreSetup.neededFiles`, and `libFiles` with
`libs`) whose bytes now are not the ones the key took (present where it was absent, or the reverse, included), if any.
-/
def ModulePreSetup.handedChanged? (self : ModulePreSetup) (libs := true) : BaseIO (Option FilePath) := do
  for (p, h?) in self.neededFiles ++ (if libs then self.libFiles else #[]) do
    if (← (computeBinFileHash p).toBaseIO).toOption != h? then return some p
  return none

/--
The read record `reads` of a compile on the build service, not known where a file its request handed held other bytes
than the key took before the request (`before?`) or after the response (`ModulePreSetup.handedChanged?`; the dynlibs
and plugins too with `libs`: a promotion's retraced key holds those it hands, which the promotion of an import can have
built again).
-/
def Module.withHandedUnchanged (mod : Module) (presetup : ModulePreSetup) (before? : Option FilePath)
    (reads : ModuleReads) (libs := true) : JobM ModuleReads := do
  let some p := before? <|> (← presetup.handedChanged? libs) | return reads
  logVerbose s!"{mod.name}: its request handed '{p}', which is not the file its key holds (it changed after Lake took \
    the module's key), so its outputs get no cache entry and the next build compiles it again"
  return {reads with known := false}

/--
The file name `lean` gets for the source of `mod` (`Module.buildLean`, which runs it in the package's directory): `./`
and the source's path relative to the package's directory. Elaboration receives it (`Core.Context.fileName`), so the
module's trace (`Module.srcPath`) and its compile identity (`source_name`) hold it. `FilePath.join`, because Lake's
scoped `/` removes a leading `.`.
-/
def Module.sourceName (mod : Module) (srcFile : FilePath) : FilePath :=
  FilePath.join "." (relPathFrom mod.pkg.dir srcFile)

/--
The directories a read record's checks are rooted under (`ReadCheck.rooted`, `ModuleReads.trace?`): the workspace's,
which is the local store's (`Lake.Usage.Store.readRoots`), and the toolchain's.
-/
def usageReadRoots : FetchM ReadRoots :=
  return {workspace := (← getWorkspace).root.dir, toolchain := ← getLeanSysroot}

/--
The variables a module's compile gets besides `LEAN_PATH` and `PATH` (`compileLeanModule`): those `LAKE_LEAN_ENV` names,
the usage recorders' test switches and the runtime's variables (`usageTestEnv`, `leanRuntimeEnv`), and on Linux the
toolchain's library directory first on `LD_LIBRARY_PATH`, where the dynamic loader finds Lake's shared library for a
plugin linked against it (`computeModuleDeps`). The compile identity drops that one entry
(`Lake.Usage.identityEnv`).
-/
def compileEnv : JobM (Array (String × String)) := do
  let env := (← getLakeEnv).leanEnv ++ (← usageTestEnv) ++ (← leanRuntimeEnv)
  unless Platform.isLinux do return env
  let lib := ((← getLeanSysroot) / "lib" / "lean").toString
  if env.any (·.1 == "LD_LIBRARY_PATH") then
    return env.map fun (n, v) => if n == "LD_LIBRARY_PATH" then (n, s!"{lib}:{v}") else (n, v)
  return env.push ("LD_LIBRARY_PATH", lib)

/-- A value unique to this Lake process, which the key of a module holds when the runtime cannot be measured
(`ModulePreSetup.runtimeKeyTrace`). -/
builtin_initialize unmeasuredRuntimeNonce : String ← do
  match ← (IO.getRandomBytes 16).toBaseIO with
  | .ok bytes => return bytes.foldl (init := "") fun s b => s ++ String.ofList (Nat.toDigits 16 b.toNat)
  | .error _ => return s!"{← IO.monoNanosNow}p{← IO.Process.getPID}"

/--
The Lean runtime that runs the build's compiles: `lean --runtime-digest`, run in the environment a compile gets
(`compileEnv`), `none` where it cannot be measured (`measureRuntime`). The first measurement in the build, per `lean`
and environment, is the build's pin (`UsageContext.runtimes`), which every later call returns and every check of the
build measures again (`Lake.commitCheckpoint`): a runtime replaced during the build fails the check, so nothing keyed by
the old one commits. Both the compile identity (`usageToolchain`) and the module's key (`Module.recFetchPreSetup`,
`ModulePreSetup.withRuntime`) take it, so they bind the same runtime (C3, plan task 4.21).
-/
def localRuntimeDigest : JobM (Option Sha256) := do
  let lean ← getLean
  let env := (← compileEnv).push ("PATH", leanCompilePath lean)
  let key := s!"{lean}\n{env}"
  let runtimes := (← getBuildContext).usage.runtimes
  if let some p := (← runtimes.atomically (m := BaseIO) get)[key]? then return p.digest?.bind Sha256.ofHex?
  let digest? ← measureRuntime lean env
  let pin : RuntimePin := {lean, env, digest?}
  -- The first measurement of the build pins it: one that loses a race takes the winner's
  let p ← runtimes.atomically (m := BaseIO) <| modifyGet fun m => match m[key]? with
    | some p => (p, m)
    | none => (pin, m.insert key pin)
  return p.digest?.bind Sha256.ofHex?

/--
Queues the Lake cache mapping of `mod`'s outputs (`publishAfterAdmission`), unless the Lean runtime cannot be measured
(`localRuntimeDigest`): the key then binds no runtime, and nothing is published under it (plan task 4.21).
-/
def Module.publishMapping (mod : Module) (publish : IO Unit) : JobM Unit := do
  if (← localRuntimeDigest).isNone then return
  publishAfterAdmission s!"the cache mapping of {mod.name}" publish

/--
The toolchain facts of the build's COMPILE.json files (`UsageContext.toolchain`), made once: the compiler digest from
the toolchain's `lib/lean/compiler-digest`, the core contribution digest from its manifest
(`Lake.Usage.coreContribDigest`), the githash, and the runtime that runs the compiles (`localRuntimeDigest`), `none`
when it matches no mapping or cannot run.
-/
def usageToolchain : JobM (Except String UsageToolchain) := do
  let ctx ← getBuildContext
  let root ← getLeanSysroot
  let githash := (← getLeanInstall).githash
  let runtimeDigest ← localRuntimeDigest
  (ctx.usage.toolchain.atomically do
    if let some t ← get then return t
    let t ← id do
      let digest ← match ← Lean.Toolchain.readCompilerDigest root with
        | .ok d => pure d
        | .error e => return .error e
      let some compilerDigest := Sha256.ofHex? digest
        | return .error s!"{root / Lean.Toolchain.digestFile} holds no SHA-256"
      let coreContribDigest ← match ← Lean.Toolchain.readManifest root with
        | .ok m => pure (Lake.Usage.coreContribDigest m.paths m.exact?)
        | .error e => return .error e
      -- The runtime that the module's key binds too (`localRuntimeDigest`)
      return .ok {root, compilerDigest, coreContribDigest, githash, runtimeDigest}
    set (some t)
    return t : IO _)

/--
The binding of `leanir`, which runs a module's postponed code generation (`Module.recBuildIRArts`), to what decides its
outputs besides the compiler and the module's own and imported parts: the files of `leanir` outside the compiler's
identity (`ToolchainTraces.leanir`: `bin/leanir`, the `LeanIR` modules' parts and library, and the toolchain's shared
libraries it loads), and the host runtime that those libraries load, as `lean --runtime-digest` measures it
(`localRuntimeDigest`; where it cannot be measured, a value no other Lake process has, so that nothing reuses or
publishes under the key: `ModulePreSetup.runtimeKeyTrace`). The trace of every module holds the runtime
(`Module.recFetchPreSetup`); the trace of the code generation itself holds this binding, and the trace of every module
whose code generation is postponed holds `leanir`'s files too, so that its Lake cache entry and its archive (the `-o`
entry), which hold the generated code, are under a key that binds `leanir`. A module whose code generation is not
postponed never runs `leanir`, and its trace holds none of its files.
-/
def leanirTrace : JobM BuildTrace := do
  let runtime := ModulePreSetup.runtimeKeyTrace ((← localRuntimeDigest).map (·.hex)) unmeasuredRuntimeNonce
  return (← getBuildContext).toolchainTraces.leanir.mix runtime

/--
Recursively build a module's dependencies, including:
* Transitive local imports
* Shared libraries (e.g., `extern_lib` targets or precompiled modules)
* `extraDepTargets` of its library
-/
def Module.recFetchPreSetup (mod : Module) : FetchM (Job ModulePreSetup) := ensureJob do
  /-
  Remark: Await extra target dependencies (e.g., cloud releases, `needs`) before any
  other module processing. This both enables the dependencies to effect these elements
  and prevents them from racing with the processing here ([1]).

  An `await` is used here rather than `bindM` because keeping import graph processing on
  a single thread is simpler and the build would need to block on this regardless.

  [1]: https://github.com/leanprover/lean4/issues/13598
  -/
  let extraDepJob ← mod.lib.extraDep.fetch
  discard extraDepJob.await

  let inputJob ← mod.input.fetch
  /-
  Remark: We must build direct imports before we fetch the transitive
  precompiled imports so that errors in the import block of transitive imports
  will not kill this job before the direct imports are built.
  -/
  let impInfoJob ← mod.importInfo.fetch

  /-
  Remark: It should be possible to avoid transitive imports here when the module
  itself is precompiled, but they are currently kept to preserve the "bad import" errors.
  -/
  let precompileImports ← (← mod.fetchPrecompileImports).await
  -- The seal walk reads only headers (the closure's `input` jobs), so it runs before the jobs bound below
  let libJobs ← mod.fetchLibJobs precompileImports
  let collect (group : String × Array (Job Dynlib)) := Job.collectArray group.2 group.1
  let impLibsJob := collect libJobs.importLibs
  let externLibsJob := collect libJobs.externLibs
  let dynlibsJob := collect libJobs.dynlibs
  let pluginsJob := collect libJobs.plugins

  inputJob.bindM (sync := true) fun input => do
  impInfoJob.bindM (sync := true) fun info => do
  newTrace
  impLibsJob.bindM (sync := true) fun impLibs => do
  externLibsJob.bindM (sync := true) fun externLibs => do
  dynlibsJob.bindM (sync := true) fun dynlibs => do
  pluginsJob.mapM fun plugins => do
    discard takeTrace
    let extra := (← getLeanOptOverrides).find? mod.pkg.baseName |>.getD {}
    let leanOptions := setupOptions {module := mod.leanOptions, overrides := extra}
    let atServer := importsAtServerLevel input.header.isModule leanOptions (mod.weakLeanArgs ++ mod.leanArgs)
    let trace := BuildTrace.nil "deps"
    let depTrace := trace.mix extraDepJob.getTrace |>.mix (info.importsTrace atServer)
    setTraceCaption s!"{mod.name.toString}"
    let {dynlibs, plugins} ← computeModuleDeps impLibs externLibs dynlibs plugins
    let service := (← getLakeEnv).remoteExec?.isSome
    let libFiles ← (dynlibs.map (·.path) ++ plugins.map (·.path)).mapM fun p => do
      if service then
        if let some a ← nativeArtifact? p then
          if a.record?.isSome then
            if let some descr := a.descr? then return (p, some descr.hash)
      return (p, ← handedFileHash p)
    let libTraces := match mod.platformIndependent with
      | none => #[loadedLibsTrace libFiles]
      | some false => #[loadedLibsTrace libFiles, platformTrace]
      | some true => #[BuildTrace.nil "libs"]
    -- Every input of the module's trace except `depTrace` (the imports' `info.importsTrace` and `extraDepJob`'s trace,
    -- which `localTrace` mixes in separately). These are all the compile is given (`Module.buildLean`): its arguments,
    -- weak ones included (a weak option is read through `getOptions` like any other), the path of its source as it is
    -- handed to `lean`
    -- (`Core.Context.fileName`), relative to the package's directory, where `lean` runs, and the variables of
    -- `LAKE_LEAN_ENV`, its environment besides `LEAN_PATH`; the raw bytes of each file of the library's `needs`, or
    -- that it is absent, as Lake hands them (`ModulePreSetup.neededFiles`), so that a compile that reads one is keyed
    -- by exactly those bytes (`Lake.ModuleReads`); and whether its last compile observed only what its key determines.
    -- A module never built in this tree (no trace) and with no record has the record of a compile that observed only
    -- that, the key under which a cache entry of such a compile is found; a built one with no record is unknown
    let fresh := !(← mod.traceFile.pathExists) && !(← mod.readsFile.pathExists)
    let reads ← ModuleReads.load mod.readsFile fresh
    let readsTrace? ← reads.trace? (← usageReadRoots)
    let neededFiles ← (← mod.lib.neededInputFiles).mapM fun (p, _) => return (p, ← handedFileHash p)
    let neededRaw := neededFiles.map fun (p, h?) =>
      let rel := mkRelPathString (relPathFrom mod.pkg.dir p)
      pureTrace s!"{rel} {(h?.map toString).getD "absent"}" s!"raw: {rel}"
    -- The names of every entry of each `input_dir` the library needs, as of now, relative to the package's directory
    let neededListings ← (← mod.lib.neededInputDirs).mapM fun d => return (d, ← listingNames d)
    -- The usage recorders' test switches the key holds and the runtime's variables that reach the compile
    -- (`usageKeyedTestEnv`, `leanRuntimeEnv`), when one is set
    let testEnv := (← usageKeyedTestEnv) ++ (← leanRuntimeEnv)
    let testEnvTrace :=
      if testEnv.isEmpty then #[] else #[pureTrace (testEnv.map fun (n, v) => s!"{n}={v}") "Lake.Env.usageTestEnv"]
    let listingTraces := neededListings.map fun (d, names?) =>
      let rel := mkRelPathString (relPathFrom mod.pkg.dir d)
      let names := match names? with
        | some ns => "\n".intercalate ns.toList
        | none => "<absent>"
      pureTrace s!"{rel}\n{names}" s!"listing: {rel}"
    let baseInputs := libTraces ++ #[
      ← getLeanTrace, input.trace, traceOptions leanOptions "options",
      pureTrace input.header.isModule "isModule", pureTrace mod.name "Module.name",
      pureTrace mod.pkg.id? "Package.id?", pureTrace mod.leanArgs "Module.leanArgs",
      pureTrace mod.weakLeanArgs "Module.weakLeanArgs",
      pureTrace (mkRelPathString (mod.sourceName input.path)) "Module.srcPath",
      pureTrace ((← getLakeEnv).leanEnv.map fun (n, v) => s!"{n}={v}") "Lake.Env.leanEnv"] ++ neededRaw ++
      listingTraces ++ testEnvTrace
    -- A module whose code generation is postponed runs `leanir`, whose outputs its archive holds: its key binds it
    let postponed := input.header.isModule && Compiler.compiler.postponeCompile.get leanOptions.toOptions
    let baseInputs ← if postponed then do pure (baseInputs.push (← leanirTrace)) else pure baseInputs
    addTrace depTrace
    baseInputs.forM addTrace
    let traceNoRuntime ← getTrace
    let localNoRuntime := baseInputs.foldl (·.mix ·) ((BuildTrace.nil "local").mix extraDepJob.getTrace)
    -- The runtime the module's compile identity uses (C3): the key binds it too, for compiled and kept modules alike;
    -- where it cannot be measured, the key matches nothing and the module publishes nothing (plan task 4.21)
    let runtime? := (← localRuntimeDigest).map (·.hex)
    if runtime?.isNone then
      logVerbose s!"{mod.name}: the Lean runtime cannot be measured (`lean --runtime-digest`), so its key matches no \
        saved trace or cache entry and the build publishes nothing under it: the module compiles"
    let presetup : ModulePreSetup := {
      trace := traceNoRuntime
      localTrace := localNoRuntime
      srcFile := input.path
      srcMTime := input.trace.mtime
      srcHash := input.trace.hash
      srcStamp? := ← Lean.Toolchain.stampOf input.path
      isModule := input.header.isModule
      directImports := input.imports
      irSigTrace := info.irSigTrace
      dynlibs, plugins, leanOptions, reads, traceNoRuntime, localNoRuntime, readsTrace?, neededListings, neededFiles,
      libFiles, runtimeNonce := unmeasuredRuntimeNonce
    }
    -- The module's key for that runtime (`ModulePreSetup.withRuntime`, the interface a later choice of runtime calls)
    let presetup := presetup.withRuntime runtime?
    setTrace presetup.trace
    return presetup
where
  traceOptions (opts : LeanOptions) (caption := "opts") : BuildTrace :=
    opts.values.foldl (init := .nil caption) fun t n v =>
      let opt := s!"-D{n}={v.asCliFlagValue}"
      t.mix <| .ofHash (pureHash opt) opt

/-- The `ModuleFacetConfig` for the builtin `presetupFacet`. -/
public def Module.presetupFacetConfig : ModuleFacetConfig presetupFacet :=
  mkFacetJobConfig (buildable := false) recFetchPreSetup

/-- The `ModuleFacetConfig` for the builtin `depTraceFacet`. -/
public def Module.depTraceFacetConfig : ModuleFacetConfig depTraceFacet :=
  mkFacetJobConfig (buildable := false) fun mod =>
    return (← mod.presetup.fetch).map (·.trace)

/-- The `ModuleFacetConfig` for the builtin `depHashFacet`. -/
public def Module.depHashFacetConfig : ModuleFacetConfig depHashFacet :=
  mkFacetJobConfig (buildable := false) fun mod =>
    return (← mod.presetup.fetch).map (·.trace.hash)

/-- The `ModuleFacetConfig` for the builtin `depsFacet`. -/
public def Module.depsFacetConfig : ModuleFacetConfig depsFacet :=
  mkFacetJobConfig fun mod => (·.toOpaque) <$> mod.presetup.fetch

def admitBuildToolchain (ctx : BuildContext) (root : FilePath) :
    Except (FilePath × String) Lake.Usage.Admission :=
  match ctx.usage.start with
  | some start => Lake.Usage.Admission.ofStart start
  | none => .error (root / Lean.Toolchain.manifestFile, "the toolchain has no compilerDigest")

/--
The entries of the toolchain modules that a compile loads beside the workspace modules of `importArts`: each module
that the compile's own imports (`directImports`) or a workspace module of `importArts` imports and that no package
provides, then the toolchain modules those import, transitively, each with origin `toolchain`, its parts relative to
the toolchain's `lib/lean`, and its record if the toolchain has one (`Lake.Usage.Memo.toolchainModule?`, which takes a
module's imports from its record (D17), else from its `.olean` header if the toolchain's manifest binds that file).
The imports of a module that `importArts` names are its own. `none` when one of them has no `.olean`, an unreadable
record, or, without a record, an `.olean` the manifest does not bind: the walk cannot trust its imports.
-/
def toolchainImportArts (directImports : Array ModuleImport) (importArts : NameMap ImportArtifacts) :
    FetchM (Option (NameMap ImportArtifacts)) := do
  let memo := (← getBuildContext).usage.store.memo
  let root ← getLeanSysroot
  let libDir := root / "lib" / "lean"
  let exact? ← match admitBuildToolchain (← getBuildContext) root with
    | .ok admitted => pure admitted.exact?
    | .error _ => pure (((← memo.toolchainExact root).toOption).getD fun _ => none)
  let mut todo : Array Name := directImports.filterMap fun i => if i.module?.isNone then some i.module else none
  for (n, _) in importArts do
    if let some m ← findModule? n then
      let input ← (← m.input.fetch).await
      todo := todo ++ input.imports.filterMap fun i => if i.module?.isNone then some i.module else none
  let mut out : NameMap ImportArtifacts := {}
  repeat
    let some n := todo.back? | break
    todo := todo.pop
    if out.contains n || importArts.contains n then continue
    let some tm ← memo.toolchainModule? libDir exact? n | return none
    out := out.insert n {toArrays := tm.arts, contrib? := tm.contrib?, origin? := some .toolchain}
    todo := todo ++ tm.imports.map (·.module)
  return some out

/--
The setup of a compile of `mod`: a build's `lean` (`hand := .build`) or `leanir` (`.leanir`), or `lake lean`'s, which
keeps no output (`.server`). A build's `lean` at the `.server` level (`atServer`, `importsAtServerLevel`) is handed what
its trace keys at that level (`ModuleImportInfo.serverTrace`).

A build's `lean` and `leanir` get every module they load, the toolchain's included (`toolchainImportArts`), each entry
with its origin, and `importArtsComplete`: no module of a compile whose outputs a build can reuse comes through the
search path, where a library directory of the build could shadow a toolchain module. `leanir` also gets the module
itself, which it imports. A toolchain whose files the walk cannot trust (`toolchainImportArts` gives `none`) gives a
setup without the flag, whose compile no route reuses (`Lean.ModuleUsage.Trace.searchFree`); so does `lake lean`'s,
which keeps nothing.
-/
def mkModuleSetup (mod : Module) (presetup : ModulePreSetup) (hand : ImportArtsFor := .build)
    (atServer := mod.importsAtServer presetup) :
    FetchM ModuleSetup := do
  let level := importerLevel presetup.isModule atServer
  -- Outside the module system, the walk over the build's cells (made once per build, which the cutoff's checks also
  -- read) hands what `fetchTransImportArts` would at every `hand` (`tests/lake/tests/moduleSetup/Test.lean`)
  let importArts ← if !presetup.isModule then
      fetchCellImportArts mod.name presetup.directImports
    else
      fetchTransImportArts mod.name presetup.directImports level hand
  -- The options stay as given at every import level. A `module` file whose options or arguments set `Elab.inServer`
  -- imports at `.server` (`Lean.Elab.processHeaderCore`), and its build is `atServer` (`importsAtServerLevel`, which
  -- reads them as `lean` does): the setup hands, and the trace keys, what the loader reads there
  -- (`ModuleImportInfo.serverTrace`). Any other build imports at `.exported` (a `module` file) or `.private` (any
  -- other file), whose parts `importArts` and the trace cover. `leanir` imports at `.exported` whatever its options,
  -- and a compile that keeps no output (`.server`) may import at any level.
  -- Each workspace module's contribution record beside its outputs, which the decision reads (`Lake.Usage.contribSource`)
  let mut withContribs := importArts
  for (n, arts) in importArts do
    if let some m ← findModule? n then
      withContribs := withContribs.insert n {arts with contrib? := some m.qcontribFile}
  let mut importArts := withContribs
  let mut complete := false
  if hand != .server then
    if hand == .leanir then
      importArts := importArts.insert mod.name <| .ofArrays #[if presetup.isModule then
        #[mod.oleanFile, mod.oleanServerFile, mod.oleanPrivateFile] else #[mod.oleanFile]]
    if let some toolchain ← toolchainImportArts presetup.directImports importArts then
      let workspace := importArts.foldl (init := {}) fun m n arts => m.insert n {arts with origin? := some .workspace}
      importArts := toolchain.foldl (init := workspace) fun m n arts => m.insert n arts
      complete := true
  let s : StaticSetup := {name := mod.name, level, package? := mod.pkg.id?, options := presetup.leanOptions}
  return {s.toSetup importArts (presetup.dynlibs.map (·.path)) (presetup.plugins.map (·.path)) with
    importArtsComplete := complete}

/-- Recursively compute the contents of a `setup.json` for the module. -/
def Module.recFetchSetup (mod : Module) : FetchM (Job ModuleSetup) := ensureJob do
  withRegisterJob s!"{mod.name}:setup" do
  (← mod.presetup.fetch).mapM fun presetup => do
    mkModuleSetup mod presetup

/-- The `ModuleFacetConfig` for the builtin `setupFacet`. -/
public def Module.setupFacetConfig : ModuleFacetConfig setupFacet :=
  mkFacetJobConfig (buildable := false) recFetchSetup

/--
Removes `file` and its `.hash` file. Lake trusts `.hash` files, so one left behind would describe
whatever later replaces `file` (e.g., outputs unpacked from an archive) with the old contents' hash.
-/
def removeOutputFile (file : FilePath) : IO PUnit := do
  removeFileIfExists file
  clearFileHash file

/--
The commit sidecar of the module's `.ltar` (PC14 r11): the commit of the trace the archive was packed from (or
`restored`, for an archive a restore put in the build directory), that trace's input hash, and the archive's content
digest (the hash of its bytes, which its `.hash` records). leantar keeps no commit in an archive, whose bytes stay
content-stable, so the commit is beside it. The build directory's archive authorizes a reuse only through it
(`Module.ltarCommit?`).
-/
def Module.ltarCommitFile (mod : Module) : FilePath :=
  mod.ltarFile.toString ++ ".commit"

/-- Removes the module's `.ltar`, its `.hash` file and its commit sidecar (`Module.ltarCommitFile`). -/
def Module.removeLtar (mod : Module) : IO PUnit := do
  removeOutputFile mod.ltarFile
  removeFileIfExists mod.ltarCommitFile

/-- Writes the commit sidecar of the module's `.ltar` (`Module.ltarCommitFile`): `commit` for input `inputHash`, binding
the archive whose bytes have the hash `digest`. -/
def Module.writeLtarCommit (mod : Module) (commit : TraceCommit) (inputHash digest : Hash) : IO PUnit :=
  writeFileAtomic mod.ltarCommitFile <| Json.compress <| Json.mkObj
    [("commit", commit.toJson), ("inputHash", toJson inputHash), ("digest", toJson digest)]

/--
The commit that the module's `.ltar`, whose bytes have the hash `digest`, carries for input `inputHash` (its sidecar,
`Module.ltarCommitFile`): none unless the sidecar names that input hash and that digest and its commit counts
(`traceCommitted`). So a missing sidecar, a sidecar moved from another archive with the same input hash, and a sidecar
whose build has no record authorize nothing, and a sidecar without its archive has no digest to match.
-/
def Module.ltarCommit? (mod : Module) (inputHash digest : Hash) : BaseIO (Option TraceCommit) := do
  let .ok text ← (IO.FS.readFile mod.ltarCommitFile).toBaseIO | return none
  let .ok j := Json.parse text | return none
  let some commit := TraceCommit.ofJson? (j.getObjValD "commit") | return none
  let .ok (ih : Hash) := j.getObjValAs? Hash "inputHash" | return none
  let .ok (d : Hash) := j.getObjValAs? Hash "digest" | return none
  unless ih == inputHash && d == digest do return none
  unless ← traceCommitted (some commit) do return none
  return some commit

/-- Remove all existing artifacts produced by a Lean build of the module, and their `.hash` files. -/
public def Module.clearOutputArtifacts (mod : Module) (retain : Array FilePath := #[]) : IO PUnit := do
  try
    removeStamp mod.outputsStampFile mod.name.toString
    mod.removeLtar
    for file in #[mod.oleanFile, mod.oleanServerFile, mod.oleanPrivateFile, mod.ileanFile,
        mod.irSigFile, mod.irFile, mod.cFile, mod.bcFile] do
      unless retain.contains file do removeOutputFile file
    removeOutputFile mod.readsFile
    removeOutputFile mod.qtraceFile
    removeOutputFile mod.qcontribFile
    removeFileIfExists mod.qtimesFile
  catch e =>
    error s!"failed to remove output artifacts: {e}"

/-- Remove all existing artifacts produced by a `leanir` build of the module, and their `.hash` files. -/
public def Module.clearIROutputArtifacts (mod : Module) : IO PUnit := do
  try
    mod.removeLtar
    removeOutputFile mod.irSigFile
    removeOutputFile mod.irFile
    removeOutputFile mod.cFile
  catch e =>
    error s!"failed to remove IR output artifacts: {e}"

/-- Remove any cached file hashes of the module build outputs (in `.hash` files). -/
public def Module.clearOutputHashes (mod : Module) : IO PUnit := do
  try
    clearFileHash mod.ltarFile
    clearFileHash mod.oleanFile
    clearFileHash mod.oleanServerFile
    clearFileHash mod.oleanPrivateFile
    clearFileHash mod.ileanFile
    clearFileHash mod.irSigFile
    clearFileHash mod.irFile
    clearFileHash mod.cFile
    clearFileHash mod.bcFile
    -- The read record (`Lake.ModuleReads`, which a promotion rewrites with its marker), the contribution record and the
    -- question trace are outputs too
    clearFileHash mod.readsFile
    clearFileHash mod.qcontribFile
    clearFileHash mod.qtraceFile
  catch e =>
    error s!"failed to remove output hashes: {e}"

/-- Remove any cached file hashes of the module IR build outputs (in `.hash` files). -/
public def Module.clearIROutputHashes (mod : Module) : IO PUnit := do
  try
    clearFileHash mod.ltarFile
    clearFileHash mod.irSigFile
    clearFileHash mod.irFile
    clearFileHash mod.cFile
  catch e =>
    error s!"failed to remove IR output hashes: {e}"

/-- Cache the file hashes of the module build outputs in `.hash` files. -/
public def Module.cacheOutputHashes (mod : Module) : IO PUnit := do
  -- Hashes on not conditional on module metadata (e.g., `isModule`).
  -- Lake will determine which files to use (and which to delete) as part of the build proccess.
  try
    cacheFileHashIfExists mod.ltarFile
    cacheFileHashIfExists mod.oleanFile
    cacheFileHashIfExists mod.oleanServerFile
    cacheFileHashIfExists mod.oleanPrivateFile
    cacheFileHashIfExists mod.ileanFile
    cacheFileHashIfExists mod.irSigFile
    cacheFileHashIfExists mod.irFile
    cacheFileHashIfExists mod.cFile
    cacheFileHashIfExists mod.bcFile
  catch e =>
    error s!"failed to save output hashes: {e}"

def ModuleOutputDescrs.resolve
  (descrs : ModuleOutputDescrs) (service? : Option CacheServiceName) (scope? : Option CacheServiceScope)
  (sha256? : Option Sha256Map := none) (remote? : Option RemoteExec.Record := none)
: JobM ModuleOutputArtifacts := do
  let arts : ModuleOutputArtifacts := {
    isModule := descrs.isModule
    olean := ← resolve "olean" descrs.olean
    oleanServer? := ← descrs.oleanServer?.mapM (resolve "olean.server")
    oleanPrivate? := ← descrs.oleanPrivate?.mapM (resolve "olean.private")
    irSig? := ← descrs.irSig?.mapM (resolve "ir.sig")
    ir? := ← descrs.ir?.mapM (resolve "ir")
    ilean := ← resolve "ilean" descrs.ilean
    c? := ← descrs.c?.mapM (resolve "c")
    ltar? := ← resolveLocal descrs.ltar?
    reads? := ← resolveLocal descrs.reads?
    qcontrib? := ← resolveLocal descrs.qcontrib?
    remote?
    contribSha256? := descrs.contribSha256?
    qtraceSha256? := descrs.qtraceSha256?
    qtrace? := ← resolveLocal descrs.qtrace?
    heldEntry? := descrs.heldEntry?
  }
  if Lean.Internal.hasLLVMBackend () then
    let some descr := descrs.bc?
      | error "LLVM backend enabled but module outputs lack bitcode"
    return {arts with bc? := some (← resolve "bc" descr)}
  else
    return arts
where
  resolve ext (descr : ArtifactDescr) : JobM Artifact := do
    let held? := if descr.ext == ext then remote?.bind (·.outputs.get? ext) else none
    let art ← resolveArtifact descr service? scope? (exe := held?.any (·.executable))
      (sha256? := sha256?) (held? := held?)
    if let some out := held? then
      unless art.held?.isSome do
        let bytes ← (serviceOutputBytes? art.path out).toBaseIO
        let mode ← Lean.ModuleUsage.fileMode art.path
        unless ((bytes.toOption.join.map (·.2)) == some descr.hash) &&
            mode.any (fun mode => (mode &&& 0o111 != 0) == out.executable) do
          return {art with held? := some out, id? := none, state? := none}
    return art
  resolveLocal descr? := descr?.mapM fun descr => resolveArtifact descr service? scope? (sha256? := sha256?)

def resolveModuleOutputArtifacts (out : CacheOutput) : JobM ModuleOutputArtifacts := do
  match fromJson? out.data with
  | .ok (descrs : ModuleOutputDescrs) =>
    descrs.resolve out.service? out.scope? out.sha256? out.remote?
  | .error e => error s!"ill-formed module outputs:\n{out.data.render.pretty 80 2}\n{e}"

instance : ResolveOutputs ModuleOutputArtifacts := ⟨resolveModuleOutputArtifacts⟩

inductive ModuleOutputs
/-- Only the archive. -/
| ltar (art : Artifact)
| arts (arts : ModuleOutputArtifacts)

instance : Coe ModuleOutputArtifacts ModuleOutputs := ⟨.arts⟩

/--
Resolves a module's cached outputs: the archive alone (a string, as `lake build -o` records it), or the outputs'
descriptions.
-/
def resolveModuleOutputs (out : CacheOutput) : JobM ModuleOutputs := do
  let archive? := match out.data with
    | .str descr => some descr
    | _ => none
  if let some descr := archive? then
    match ArtifactDescr.ofFilePath? descr with
    | .ok descr =>
      return .ltar (← resolveArtifact descr out.service? out.scope? (sha256? := out.sha256?))
    | .error e =>
      error s!"ill-formed module archive output:\n{out.data.render.pretty 80 2}\n{e}"
  else
    match fromJson? out.data with
    | .ok (descrs : ModuleOutputDescrs) =>
      if let some descr := descrs.ltar? then
        try
          descrs.resolve out.service? out.scope? out.sha256? out.remote?
        catch e =>
          dropLogFrom e
          return .ltar (← resolveArtifact descr out.service? out.scope? (sha256? := out.sha256?))
      else
        descrs.resolve out.service? out.scope? out.sha256? out.remote?
    | .error e => error s!"ill-formed module outputs:\n{out.data.render.pretty 80 2}\n{e}"

instance : ResolveOutputs ModuleOutputs := ⟨resolveModuleOutputs⟩

/--
Whether the module's `.ltar` exists, has the bytes its `.hash` records, and its commit sidecar binds it for the input
of the module's trace with a commit that counts (`Module.ltarCommit?`, PC14 r11).
-/
def Module.localLtarBound (mod : Module) : JobM Bool := do
  unless (← mod.ltarFile.pathExists) do return false
  let some hash ← Hash.load? (mod.ltarFile.toString ++ ".hash") | return false
  unless (← computeFileHash mod.ltarFile) == hash do return false
  let .ok data ← readTraceFile mod.traceFile | return false
  return (← mod.ltarCommit? data.depHash hash).isSome

/-- Save module build artifacts to the local Lake cache. -/
def Module.cacheOutputArtifacts
  (mod : Module)  (isModule : Bool) (useLocalFile : Bool) (postponesCompile : Bool)
: JobM ModuleOutputArtifacts := do
  return {
    isModule
    olean := ← cache mod.oleanFile "olean"
    oleanServer? := ← cacheIf? isModule mod.oleanServerFile "olean.server"
    oleanPrivate? := ← cacheIf? isModule mod.oleanPrivateFile "olean.private"
    irSig? := ← cacheIf? (isModule && !postponesCompile) mod.irSigFile "ir.sig"
    ir? := ← cacheIf? (isModule && !postponesCompile) mod.irFile "ir"
    ilean := ← cache mod.ileanFile "ilean"
    c? := ← cacheIf? (!(isModule && postponesCompile)) mod.cFile "c"
    bc? := ← cacheIf? (Lean.Internal.hasLLVMBackend ()) mod.bcFile "bc"
    -- The build directory's archive goes to the cache, and into a mapping, only when its commit sidecar binds it
    ltar? := ← cacheIf? (← mod.localLtarBound) mod.ltarFile "ltar"
    reads? := ← cacheIf? (← mod.readsFile.pathExists) mod.readsFile "reads.json"
    qcontrib? := ← cacheIf? (← mod.qcontribFile.pathExists) mod.qcontribFile "qcontrib"
    qtrace? := ← cacheIf? (← mod.qtraceFile.pathExists) mod.qtraceFile "qtrace"
  }
where
  @[inline] cache file ext := do
    -- `text` is always `false` because Lean produces LF-only `.ir` and `.c`
    cacheArtifact file ext (useLocalFile := useLocalFile)
  @[inline] cacheIf? c art ext := do
    if c then return some (← cache art ext) else return none

/--
Saves module build artifacts to the local Lake cache like `cacheOutputArtifacts`, checking each
against the hash recorded for it (see `recacheArtifact?`): its descriptor in `descrs`, the saved
trace's record of the module's outputs, or, for the module's `.ltar` (which a build trace does not
describe), the `.hash` written when it was packed. An archive without a recorded hash or a counting commit bound to
`inputHash` is removed so it can be packed again when needed. The outputs keep the contribution and question trace
digests and the held usage entry named by `descrs`.
-/
def Module.recacheOutputArtifacts?
  (mod : Module) (isModule useLocalFile postponesCompile : Bool) (descrs : ModuleOutputDescrs) (inputHash : Hash)
: JobM (Option ModuleOutputArtifacts) := do
  let olean? ← recache mod.oleanFile "olean" descrs.olean.hash
  let oleanServer? ← recacheIf isModule mod.oleanServerFile "olean.server" descrs.oleanServer?
  let oleanPrivate? ← recacheIf isModule mod.oleanPrivateFile "olean.private" descrs.oleanPrivate?
  let irSig? ← recacheIf (isModule && !postponesCompile) mod.irSigFile "ir.sig" descrs.irSig?
  let ir? ← recacheIf (isModule && !postponesCompile) mod.irFile "ir" descrs.ir?
  let ilean? ← recache mod.ileanFile "ilean" descrs.ilean.hash
  let c? ← recacheIf (!(isModule && postponesCompile)) mod.cFile "c" descrs.c?
  let bc? ← recacheIf (Lean.Internal.hasLLVMBackend ()) mod.bcFile "bc" descrs.bc?
  let ltar? : Option (Option Artifact) ← id do
    unless (← mod.ltarFile.pathExists) do return some none
    match (← Hash.load? (mod.ltarFile.toString ++ ".hash")) with
    | some hash =>
      if (← mod.ltarCommit? inputHash hash).isSome then
        return (some ·) <$> (← recache mod.ltarFile "ltar" hash)
      logVerbose s!"{mod.ltarFile}: no commit that counts binds it for this input (PC14 r11); discarding it"
      mod.removeLtar
      return some none
    | none =>
      mod.removeLtar
      return some none
  let reads? ← recacheIf descrs.reads?.isSome mod.readsFile "reads.json" descrs.reads?
  let qcontrib? ← recacheIf descrs.qcontrib?.isSome mod.qcontribFile "qcontrib" descrs.qcontrib?
  let qtrace? ← recacheIf descrs.qtrace?.isSome mod.qtraceFile "qtrace" descrs.qtrace?
  let arts? : Option ModuleOutputArtifacts := do
    return {
      isModule
      olean := ← olean?
      oleanServer? := ← oleanServer?
      oleanPrivate? := ← oleanPrivate?
      irSig? := ← irSig?
      ir? := ← ir?
      ilean := ← ilean?
      c? := ← c?
      bc? := ← bc?
      ltar? := ← ltar?
      reads? := ← reads?
      qcontrib? := ← qcontrib?
      contribSha256? := descrs.contribSha256?
      qtraceSha256? := descrs.qtraceSha256?
      qtrace? := ← qtrace?
      heldEntry? := descrs.heldEntry?
    }
  return arts?
where
  @[inline] recache file ext (expected : Hash) : JobM (Option Artifact) :=
    recacheArtifact? (some mod.name.toString) file expected ext (useLocalFile := useLocalFile)
  recacheIf c file ext (descr? : Option ArtifactDescr) : JobM (Option (Option Artifact)) := do
    if c then
      match descr? with
      | some descr => return (some ·) <$> (← recache file ext descr.hash)
      | none => return none
    else
      return some none

/-- Why outputs cannot be reused whose stored question trace has the header `head?` (C2): it does not decode, is
another module's, or has no `searchFree` (`Lake.Usage.searchFreeRefusal?`). -/
def traceHeadRefusal? (mod : Module) (head? : Except String Lean.ModuleUsage.TraceHead) : Option String :=
  match head? with
  | .error e => some s!"the question trace stored with them does not decode: {e}"
  | .ok head =>
    if head.module != mod.name then some s!"the question trace stored with them is of {head.module}"
    else (Lake.Usage.searchFreeRefusal? "the question trace stored with them" head.searchFree head.searchLoads).map
      (·.detail)

/--
Why outputs of `mod` cannot be reused whose stored question trace is `qtraceSha?` (`ModuleOutputDescrs.qtraceSha256?`,
`traceHeadRefusal?`): none is named, or neither the usage store nor `traveling?` holds a trace with that SHA-256.
`traveling?` is the trace that came with the outputs (`ModuleOutputDescrs.qtrace?`, or the one an archive unpacked):
the store takes it only if it has the named SHA-256, so that a restore from a remote cache, or from a cache another
store wrote, has the trace that the outputs' mapping names, and no other.
-/
def Module.storedTraceRefusal? (mod : Module) (qtraceSha? : Option String) (traveling? : Option FilePath := none) :
    JobM (Option String) := do
  let some sha := qtraceSha? >>= Sha256.ofHex? | return some "no question trace is stored with them"
  let store := (← getBuildContext).usage.store
  match ← store.readBlob sha with
  | .ok bytes => return traceHeadRefusal? mod (Lean.ModuleUsage.Trace.decodeHead? bytes)
  | .error e =>
    let some file := traveling? | return some s!"the question trace stored with them: {e}"
    let bytes ← match ← (IO.FS.readBinFile file).toBaseIO with
      | .ok bytes => pure bytes
      | .error _ => return some s!"the question trace stored with them: {e}"
    let got := sha256Bytes bytes
    unless got == sha do
      return some s!"the question trace that came with them has SHA-256 {got.hex}, not the {sha.hex} they name"
    -- An unmeasured runtime publishes nothing, the store's blobs included (plan task 4.21)
    if (← localRuntimeDigest).isSome then
      if let .error err ← (store.putBytes bytes).toBaseIO then
        return some s!"the question trace that came with them cannot be stored: {err}"
    return traceHeadRefusal? mod (Lean.ModuleUsage.Trace.decodeHead? bytes)

/-- Why the outputs in the module's build directory cannot be reused by its saved trace: the question trace beside them
(`Module.qtraceFile`) cannot be read, or `traceHeadRefusal?`. -/
def Module.savedTraceRefusal? (mod : Module) : JobM (Option String) := do
  match ← (Lake.Usage.decodeFileHead mod.qtraceFile Lean.ModuleUsage.Trace.decodeHead?).toBaseIO with
  | .ok head? => return traceHeadRefusal? mod head?
  | .error e => return some s!"the question trace stored with them cannot be read: {e}"

/-- Puts the module's question trace from its build directory into the usage store, where a restore of its outputs
from Lake's cache reads it (`ModuleOutputDescrs.qtraceSha256?`); its SHA-256, `none` when it has none or the store
cannot take it. -/
def Module.storeQTrace (mod : Module) : JobM (Option String) := do
  -- An unmeasured runtime publishes nothing, the store's blobs included (plan task 4.21)
  if (← localRuntimeDigest).isNone then return none
  unless ← mod.qtraceFile.pathExists do return none
  return (← ((← getBuildContext).usage.store.putFile mod.qtraceFile).toBaseIO).toOption.map (·.hex)

/--
Puts back the module's contribution record with outputs restored from Lake's cache, which recorded its SHA-256
(`ModuleOutputDescrs.contribSha256?`): the record that travels with them (`ModuleOutputDescrs.qcontrib?`), else, where
their mapping does not carry it, the store's blob of that SHA-256, where the compile that made the outputs put it
(`Module.recordEntry`). A record without those bytes is removed: the module's importers' decisions then give `binding`,
as they would for a record of other bytes. Returns `cached` with the record that is now the module's, if it travels.

It puts back the module's question trace the same way: the trace that travels with them (`ModuleOutputDescrs.qtrace?`)
if it has the SHA-256 the outputs recorded (`ModuleOutputDescrs.qtraceSha256?`), which the store then takes too, else
the store's blob of that SHA-256 (`Module.storeQTrace`). Without one the trace beside the outputs is removed, so that
no trace of other outputs speaks for these and the next build's saved-trace route reuses nothing (`usableTrace`).

No record of another compile stays beside the restored outputs, whether or not the build directory held this input's
outputs before: a read record the outputs do not carry (`ModuleOutputDescrs.reads?`) is removed, so that the module's
read record is not known and the next build restores nothing by it; a contribution record they neither carry nor
record is removed, so that importers' decisions give `binding`; and the command times (`.qtimes`, read only by
measurements, which no cache carries) are removed, since the restored outputs ran no command in this build.
-/
def Module.restoreContrib (mod : Module) (cached : ModuleOutputArtifacts) : JobM ModuleOutputArtifacts := do
  let store := (← getBuildContext).usage.store
  let qtrace? ← match cached.qtraceSha256? >>= Sha256.ofHex? with
    | none =>
      removeOutputFile mod.qtraceFile
      pure none
    | some sha =>
      let holds : JobM Bool := do return (← (sha256File mod.qtraceFile).toBaseIO).toOption == some sha
      unless ← holds do
        if let some art := cached.qtrace? then
          if art.path != mod.qtraceFile then
            -- A writable copy, as the store's restore writes one: the cache's file is read-only, and a later compile or
            -- restore replaces the trace beside the outputs
            removeOutputFile mod.qtraceFile
            if let .ok bytes ← (IO.FS.readBinFile art.path).toBaseIO then
              createParentDirs mod.qtraceFile
              IO.FS.writeBinFile mod.qtraceFile bytes
      if ← holds then
        if (← localRuntimeDigest).isSome then
          discard <| (store.putFile mod.qtraceFile).toBaseIO
        pure cached.qtrace?
      else
        removeOutputFile mod.qtraceFile
        if let .error _ ← (store.restore sha mod.qtraceFile).toBaseIO then
          removeOutputFile mod.qtraceFile
        pure none
  let cached := {cached with qtrace?}
  removeFileIfExists mod.qtimesFile
  if cached.reads?.isNone then removeOutputFile mod.readsFile
  let qcontrib? ← match cached.qcontrib? with
    | some art => restoreArtifact? mod.qcontribFile art
    | none => pure none
  let some sha := cached.contribSha256? >>= Sha256.ofHex? | do
    if qcontrib?.isNone then removeOutputFile mod.qcontribFile
    return {cached with qcontrib?}
  let holds : JobM Bool := do return (← (sha256File mod.qcontribFile).toBaseIO).toOption == some sha
  if ← holds then return {cached with qcontrib?}
  removeOutputFile mod.qcontribFile
  if let .ok _ ← ((← getBuildContext).usage.store.restore sha mod.qcontribFile).toBaseIO then
    if ← holds then return {cached with qcontrib? := none}
    removeFileIfExists mod.qcontribFile
  return {cached with qcontrib? := none}

/--
Restores all outputs, or only the files that must be in the build directory when `onlyNeeded` is set.
For a full restore `ltarCommit?` binds the restored archive to the commit and input hash supplied by the caller.
-/
def Module.restoreAllArtifacts? (mod : Module) (cached : ModuleOutputArtifacts) (onlyNeeded := false)
    (ltarCommit? : Option (TraceCommit × Hash) := none) : JobM (Option ModuleOutputArtifacts) := do
  let arts? : Option ModuleOutputArtifacts ← OptionT.run do
    let cached ← mod.restoreContrib cached
    return {cached with
      olean := ← restore mod.oleanFile cached.olean
      oleanServer? := ← restoreSome mod.oleanServerFile cached.oleanServer?
      oleanPrivate? := ← restoreSome mod.oleanPrivateFile cached.oleanPrivate?
      ilean := ← restore mod.ileanFile cached.ilean (always := true)
      irSig? := ← restoreSome mod.irSigFile cached.irSig?
      ir? := ← restoreSome mod.irFile cached.ir?
      c? := ← restoreSome mod.cFile cached.c?
      bc? := ← restoreSome mod.bcFile cached.bc?
      ltar? := ← if onlyNeeded then pure cached.ltar? else match cached.ltar? with
        | some art => restoreArtifact? mod.ltarFile art
        | none => pure none
      reads? := ← restoreSome mod.readsFile cached.reads? (always := true)
    }
  unless onlyNeeded do
    if let (some ltar, some (commit, inputHash)) := (arts?.bind (·.ltar?), ltarCommit?) then
      mod.writeLtarCommit commit inputHash ltar.descr.hash
  return arts?
where
  executable (art : Artifact) := cached.remote?.any (·.executable art.ext)
  restore file (art : Artifact) (always := false) : OptionT JobM Artifact := OptionT.mk do
    if let some out := art.held? then
      if ← file.pathExists then
        unless ← saveMaterializedArtifact none out file art.descr (writeHash := false) do
          if ← getNoBuild then return none
          removeOutputFile file
      return some (art.useLocalFile file)
    if onlyNeeded && !always then return some art
    restoreArtifact? file art (exe := executable art)
  restoreSome file (art? : Option Artifact) (always := false) : OptionT JobM (Option Artifact) :=
    art?.mapM fun art => restore file art always

def Module.restoreAllArtifacts (mod : Module) (cached : ModuleOutputArtifacts) : JobM ModuleOutputArtifacts := do
  let some arts ← mod.restoreAllArtifacts? cached
    | error s!"{mod.name}: a cache entry disappeared during restore"
  return arts

def Module.requiredOutputFiles (mod : Module) (isModule skipIR : Bool) : Array (String × FilePath) := Id.run do
  let mut files := #[("olean", mod.oleanFile), ("ilean", mod.ileanFile)]
  if Lean.Internal.hasLLVMBackend () then files := files.push ("bc", mod.bcFile)
  if isModule then
    files := files ++ #[("olean.server", mod.oleanServerFile), ("olean.private", mod.oleanPrivateFile)]
  unless isModule && skipIR do
    files := files.push ("c", mod.cFile)
    if isModule then files := files ++ #[("ir.sig", mod.irSigFile), ("ir", mod.irFile)]
  return files

public def Module.checkArtifactsExist
  (self : Module) (isModule : Bool) (skipIR := isModule && self.postponeCompile)
: BaseIO Bool :=
  (self.requiredOutputFiles isModule skipIR).allM (·.2.pathExists)

public protected def Module.checkExists
  (self : Module) (isModule : Bool) (skipIR := isModule && self.postponeCompile)
: BaseIO Bool := do
  self.ltarFile.pathExists <||> self.checkArtifactsExist isModule skipIR

@[deprecated Module.checkExists +typeChanged (since := "2025-03-04")]
public instance : CheckExists Module := ⟨Module.checkExists (isModule := false)⟩

public protected def Module.getMTime
  (self : Module) (isModule : Bool) (skipIR := isModule && self.postponeCompile)
: IO MTime := do
  try
    let mut mtime :=
      (← getMTime self.oleanFile)
      |> max (← getMTime self.ileanFile)
    if Lean.Internal.hasLLVMBackend () then
      mtime := max mtime (← getMTime self.bcFile)
    if isModule then
      mtime := mtime
      |> max (← getMTime self.oleanServerFile)
      |> max (← getMTime self.oleanPrivateFile)
    -- When code generation is postponed, `irArts` produces the IR and `.c` on its own schedule.
    unless skipIR do
      mtime := max mtime (← getMTime self.cFile)
      if isModule then
        mtime := mtime
        |> max (← getMTime self.irSigFile)
        |> max (← getMTime self.irFile)
    return mtime
  catch e =>
    try getMTime self.ltarFile catch
    | .noFileOrDirectory .. => throw e
    | e => throw e

@[deprecated Module.getMTime +typeChanged (since := "2025-03-04")]
public instance : GetMTime Module := ⟨Module.getMTime (isModule := false)⟩

/--
The artifacts with the objects `objs` stored with their hashes (`Artifact.id?`, `Artifact.state?`), each by its path:
an importer's compile then keys an import by its object, with no read of its bytes (`recordImportIds`).
-/
def ModuleOutputArtifacts.withObjs (self : ModuleOutputArtifacts) (objs : Array (FilePath × FileObj)) :
    ModuleOutputArtifacts :=
  let set (a : Artifact) : Artifact := match objs.find? (·.1 == a.path) with
    | some (_, obj) => {a with id? := some obj.1, state? := some obj.2}
    | none => a
  {self with
    olean := set self.olean
    oleanServer? := self.oleanServer?.map set
    oleanPrivate? := self.oleanPrivate?.map set
    ilean := set self.ilean
    irSig? := self.irSig?.map set
    ir? := self.ir?.map set
    c? := self.c?.map set
    bc? := self.bc?.map set
  }

def ModuleOutputArtifacts.setMTime (self : ModuleOutputArtifacts) (mtime : MTime) : ModuleOutputArtifacts :=
  {self with
    olean := {self.olean with mtime}
    oleanServer? := self.oleanServer?.map ({· with mtime})
    oleanPrivate? := self.oleanPrivate?.map ({· with mtime})
    ilean := {self.ilean with mtime}
    irSig? := self.irSig?.map ({· with mtime})
    ir? := self.ir?.map ({· with mtime})
    c? := self.c?.map ({· with mtime})
    bc? := self.bc?.map ({· with mtime})
  }

def Module.mkArtifacts (mod : Module) (srcFile : FilePath) (isModule : Bool) : ModuleArtifacts where
  lean? := srcFile
  olean? := mod.oleanFile
  oleanServer? := if isModule then some mod.oleanServerFile else none
  oleanPrivate? := if isModule then some mod.oleanPrivateFile else none
  ilean? := mod.ileanFile
  irSig? := if isModule then some mod.irSigFile else none
  ir? := if isModule then some mod.irFile else none
  c? := mod.cFile
  bc? := if Lean.Internal.hasLLVMBackend () then some mod.bcFile else none

def Module.computeIRArtifacts
  (mod : Module) (elabArts : ModuleOutputArtifacts) (reuse : Bool)
: FetchM ModuleOutputArtifacts :=
  return {elabArts with
    irSig? := some <| ← compute mod.irSigFile "ir.sig"
    ir? := some <| ← compute mod.irFile "ir"
    c? := some <| ← compute mod.cFile "c"
    ltar? := if reuse then elabArts.ltar? else none
  }
where
  @[inline] compute file ext := do
    -- Note: Lean produces LF-only line endings for `.c` and `.ilean`, so no normalization.
    computeArtifact file ext (text := false)

/--
The module's existing `.ltar`, if it still has the hash recorded when it was packed (its `.hash`,
which `--rehash` does not replace here), and its commit sidecar binds it for the input of the module's trace
(`Module.ltarCommit?`, PC14 r11). It is not read when it is the cache entry for that hash.
An archive with no recorded hash, with other contents, or that no counting commit binds is removed, with its `.hash`
and its sidecar, so that it is packed again from the module's own outputs when needed: an archive carries its own
trace, so nothing else shows that it belongs to this module's input.
-/
def Module.verifiedLocalLtar? (mod : Module) : JobM (Option Artifact) := do
  if ← getNoRestore then return none
  unless (← mod.ltarFile.pathExists) do return none
  if let some hash ← Hash.load? (mod.ltarFile.toString ++ ".hash") then
    let entry := (← getLakeCache).artifactDir / artifactPath hash "ltar"
    let isEntry := (← (mod.ltarFile.isSameFile entry).toBaseIO) matches .ok true
    -- `(← a) || (← b)` would run both: hash the archive only when it is not the entry
    let intact ← if isEntry then pure true else do
      pure ((← computeFileHash mod.ltarFile) == hash)
    if intact then
      let bound ← match ← readTraceFile mod.traceFile with
        | .ok data => pure (← mod.ltarCommit? data.depHash hash).isSome
        | _ => pure false
      if bound then
        let mtime := (← getMTime mod.ltarFile |>.toBaseIO).toOption.getD 0
        let art : Artifact := {
          descr := artifactWithExt hash "ltar"
          name := mod.ltarFile.toString
          path := mod.ltarFile
          mtime
        }
        return some art
      logVerbose s!"{mod.ltarFile}: no commit that counts binds it for the module's input (PC14 r11); discarding it"
    else
      logWarning s!"{mod.ltarFile}: does not match the hash recorded when it was packed; \
        discarding it"
  mod.removeLtar
  return none

/-- The parts of `Lake.Usage.outputParts` that a module's build makes (`Module.computeArtifacts`), and so the parts a keep
must restore. -/
def computedParts (isModule skipIR : Bool) : Array String :=
  #["olean", "ilean"] ++ (if isModule then #["olean.server", "olean.private"] else #[]) ++
    (if isModule && !skipIR then #["ir.sig", "ir"] else #[]) ++ (if isModule && skipIR then #[] else #["c"]) ++
    (if Lean.Internal.hasLLVMBackend () then #["bc"] else #[])

def Module.computeArtifacts
  (mod : Module) (isModule : Bool) (skipIR : Bool) (oleanHash? : Option Hash := none)
  (oleanObj? : Option FileObj := none)
  (remote? : Option RemoteExec.Record := none) (held : Std.TreeMap String Hash := {})
  (checked : Std.TreeMap String Hash := {})
: FetchM ModuleOutputArtifacts := do
  let parts := computedParts isModule skipIR
  return {
    isModule
    olean := ← match oleanHash? with
      | some hash => computeArtifactOfHash mod.oleanFile hash "olean" oleanObj?
      | none => compute mod.oleanFile "olean"
    oleanServer? := ← computeIf (parts.contains "olean.server") mod.oleanServerFile "olean.server"
    oleanPrivate? := ← computeIf (parts.contains "olean.private") mod.oleanPrivateFile "olean.private"
    ilean := ← compute mod.ileanFile "ilean"
    irSig? := ← computeIf (parts.contains "ir.sig") mod.irSigFile "ir.sig"
    ir? := ← computeIf (parts.contains "ir") mod.irFile "ir"
    c? := ← computeIf (parts.contains "c") mod.cFile "c"
    bc? := ← computeIf (parts.contains "bc") mod.bcFile "bc"
    ltar? := ← mod.verifiedLocalLtar?
    reads? := ← computeIf (← mod.readsFile.pathExists) mod.readsFile "reads.json"
    qcontrib? := ← computeIf (← mod.qcontribFile.pathExists) mod.qcontribFile "qcontrib"
    qtrace? := ← computeIf (← mod.qtraceFile.pathExists) mod.qtraceFile "qtrace"
    remote?
  }
where
  @[inline] compute file ext := do
    if let some hash := held.get? ext then
      return {
        descr := artifactWithExt hash ext
        path := file
        mtime := 0
        held? := remote?.bind (·.outputs.get? ext)
      }
    if let some hash := checked.get? ext then
      return ← computeArtifactOfHash file hash ext
    -- Note: Lean produces LF-only line endings for `.c` and `.ilean`, so no normalization.
    computeArtifact file ext (text := false)
  computeIf c file ext := do
     if c then return some (← compute file ext) else return none

instance : ToOutputJson ModuleOutputArtifacts := ⟨(toJson ·.descrs)⟩

/--
Decodes a module's output descriptors (as recorded by `buildAction`/`writeFetchTrace`, see
`ToOutputJson ModuleOutputArtifacts`) from a saved trace, if present and well-formed.
-/
def SavedTrace.moduleOutputDescrs? (self : SavedTrace) : Option ModuleOutputDescrs := do
  let .ok data := self | none
  let some outputs := data.outputs? | none
  (ModuleOutputDescrs.fromJson? outputs).toOption

/--
The message `<file>: source file was modified during the build` if the module's source changed since `recFetchInput`
read it: the input hash covers the source as read then, while `lean` reads it again and a usage skip keeps old outputs.
-/
def Module.sourceChanged? (mod : Module) (presetup : ModulePreSetup) : JobM (Option String) := do
  -- A rewrite can keep the modification time (`cp -p`, `rsync -a`, or a read part-way through one
  -- in-place `write`), so compare the contents too; and a rewrite put back (other bytes read by a compile, then the
  -- first bytes again with their modification time, `cp -p`) moves the status-change time, so compare the whole stamp
  -- the setup recorded: a service compile reads the source by path and has no read record that would see it
  if (← getMTime presetup.srcFile) != presetup.srcMTime ||
      Hash.ofText (← IO.FS.readFile presetup.srcFile) != presetup.srcHash ||
      (presetup.srcStamp?.isSome && (← Lean.Toolchain.stampOf presetup.srcFile) != presetup.srcStamp?) then
    let relSrcFile := relPathFrom mod.pkg.dir presetup.srcFile
    return some s!"{relSrcFile}: source file was modified during the build"
  return none

/-- Fails, discarding the module's outputs, if its source changed since `recFetchInput` read it
(`Module.sourceChanged?`). -/
def Module.checkSourceUnchanged (mod : Module) (presetup : ModulePreSetup) : JobM Unit := do
  if let some msg ← mod.sourceChanged? presetup then
    mod.clearOutputArtifacts
    removeStamp mod.sourceStampFile mod.name.toString
    error s!"{msg}; its outputs were discarded (build again to compile the current version)"

/--
The outputs that a module's archive (`.ltar`) holds after its trace, in archive order, each with
the base directory it is relative to: `false` for the library directory (the `.olean` parts,
`.ilean`, IR, the read record, `Lake.ModuleReads`, the contribution record and the question trace), `true` for the IR
directory (the `.c` and `.bc`).
-/
public def ModuleOutputDescrs.ltarFiles
  (descrs : ModuleOutputDescrs)
: Except String (Array (ArtifactDescr × Bool)) := do
  -- Note: oleans parts must be in the order of `.olean`, `.olean.server`, `.olean.private`
  let mut files := descrs.oleanParts.map (·, false)
  files := files.push (descrs.ilean, false)
  if let some descr := descrs.irSig? then
    files := files.push (descr, false)
  if let some descr := descrs.ir? then
    files := files.push (descr, false)
  if let some descr := descrs.c? then
    files := files.push (descr, true)
  if Internal.hasLLVMBackend () then
    let some descr := descrs.bc?
      | throw "LLVM backend enabled but module outputs lack bitcode"
    files := files.push (descr, true)
  if let some descr := descrs.reads? then
    files := files.push (descr, false)
  if let some descr := descrs.qcontrib? then
    files := files.push (descr, false)
  if let some descr := descrs.qtrace? then
    files := files.push (descr, false)
  return files

/--
The `leantar` arguments that pack a module's outputs into the archive `ltar`: its trace,
`fileName "trace"`, then the file `fileName ext` of each output of `files` (see `ltarFiles`),
relative to `libDir` or `irDir`.

`-s` strips the trace's `depHash`, so that the archive's bytes depend only on the files it holds.
Consumers supply the hash again on unpack (see `Module.unpackLtar`).
-/
public def ltarPackArgs
  (files : Array (ArtifactDescr × Bool)) (fileName : String → String) (libDir irDir ltar : FilePath)
: Array String :=
  let args := #["-s", "-C", libDir.toString, "-C", irDir.toString, ltar.toString, fileName "trace"]
  files.foldl (init := args) fun args (descr, inIrDir) =>
    args.push "-i" |>.push (if inIrDir then "1" else "0") |>.push (fileName descr.ext)

def Module.checkArchivable (mod : Module) (arts : ModuleOutputArtifacts) : JobM Unit := do
  if arts.untraced then
    error s!"cannot archive {mod.name}: no trace describes the build service's outputs of it, so Lake did not write one"

/--
The commit of the module's trace, if it counts (`readTraceFile`, `traceCommitted`), with the trace's input hash: the
commit that an archive packed now keeps in its sidecar (`Module.packLtar`, PC14 r11).
-/
def Module.countingTraceCommit? (mod : Module) : JobM (Option (TraceCommit × Hash)) := do
  let .ok data ← readTraceFile mod.traceFile | return none
  return data.commit?.map (·, data.depHash)

/--
Packs the module's outputs `arts` into its `.ltar`, with its trace, and writes the archive's commit sidecar: the commit of
that trace and its input hash, and the archive's digest (`Module.writeLtarCommit`, PC14 r11). It packs only a result
whose trace counts (`Module.countingTraceCommit?`), and otherwise packs nothing and fails, naming the module.
-/
def Module.packLtar
  (self : Module) (arts : ModuleOutputArtifacts)
  (fetchOutputs : ModuleOutputArtifacts → Array String → JobM Unit := fun _ _ => pure ())
: JobM Artifact := do
  self.checkArchivable arts
  let traceText ← IO.FS.readFile self.traceFile
  let .ok trace := BuildMetadata.parse traceText
    | error s!"cannot archive {self.name}: its build trace cannot be read"
  let some commit := trace.commit?
    | error s!"cannot archive {self.name}: its trace names no build commit"
  unless ← traceCommitted (some commit) do
    error s!"cannot archive {self.name}: its trace does not count (no commit of a build covers it)"
  let inputHash := trace.depHash
  let arts ← if (← self.checkArtifactsExist arts.isModule arts.c?.isNone) then pure arts else
    self.restoreAllArtifacts arts
  let captured := (SavedTrace.ok trace).moduleOutputDescrs?
  let qtraceSha? := captured.bind (·.qtraceSha256?)
  -- A compile may leave a local question trace without publishing it as an output.
  let descrs := if qtraceSha?.isNone && (captured.bind (·.qtrace?)).isNone then
    {arts.descrs with qtrace? := none}
  else arts.descrs
  if (captured.bind (·.qtrace?)).isSome && descrs.qtrace?.isNone then
    error s!"{self.traceFile}: cannot archive a missing question trace"
  let files ← match descrs.ltarFiles with
    | .ok files => pure files
    | .error e => error e
  fetchOutputs arts (files.map (·.1.ext))
  -- Pack the captured trace that supplied the commit and question-trace digest.
  let stage ← uniqueTmpPath (self.ltarFile.addExtension "stage")
  createParentDirs stage
  IO.FS.createDir stage
  try
    for (descr, inIrDir) in files do
      unless inIrDir do
        let name := self.fileName descr.ext
        let dest := stage / name
        let src := self.leanLibDir / name
        if descr.ext == "qtrace" then
          let some sha := qtraceSha? >>= Sha256.ofHex?
            | error s!"{self.traceFile}: no valid SHA-256 for the question trace"
          let bytes ← IO.FS.readBinFile src
          unless sha256Bytes bytes == sha do
            error s!"{src}: cannot archive a question trace that does not match SHA-256 {sha}"
          IO.FS.writeBinFile dest bytes
        else if (← (IO.FS.hardLink src dest).toBaseIO) matches .error _ then
          copyFile src dest
    IO.FS.writeFile (stage / self.fileName "trace") traceText
    let args := ltarPackArgs files self.fileName stage self.irDir self.ltarFile
    -- leantar writes in place. The old archive can be a hard link to its cache entry.
    self.removeLtar
    withBuildSlot <| proc (quiet := true) (lend := true) {cmd := (← getLeantar).toString, args}
  finally
    removeDirAllIfExists stage
  let art ← if (← self.pkg.isArtifactCacheWritable) then
    cacheArtifact self.ltarFile "ltar" (useLocalFile := ← self.pkg.restoreAllArtifacts)
  else
    computeArtifact self.ltarFile "ltar"
  self.writeLtarCommit commit inputHash art.descr.hash
  return art

section RemoteExec
/-! ## Build service (contract C2.1, C5.1)

The parts of service mode that need this file's private helpers (`mkModuleSetup`,
`computeArtifacts`): the per-module action's head, its `run` request, a module's promotion, and the
fetch that replaces a local compile. The session, path rewriting, typed calls and the promotion of
native artifacts are in `Lake.Build.RemoteExec`.
-/

/--
The line of a module job in `LAKE_REMOTE_EXEC_LOG` (service mode, see `appendRemoteLog`). `outcome` is
the line the job writes if it ends now: each step of the job sets it before it can fail, and each path
sets its result. The job writes it once (`written`): at the end of `fetchCore`, or on the job's result
when the job ended before `fetchCore` wrote it (`Module.writeUnwrittenLine`).
-/
structure ModuleLine where
  /-- `LAKE_REMOTE_EXEC_LOG`, if set. -/
  log? : Option FilePath
  outcome : IO.Ref RemoteOutcome
  /-- How the job found its outputs without a compile: a cache restore, replay or usage keep. -/
  found : IO.Ref (Option RemoteOutcome)
  /-- When the job's work started. -/
  start : IO.Ref (Option RemoteLogStart)
  written : IO.Ref Bool
  rerun : IO.Ref (Option RemoteOutcome)

def ModuleLine.new (log? : Option FilePath) : BaseIO ModuleLine :=
  return {
    log?, outcome := ← IO.mkRef (.error "setup"), found := ← IO.mkRef none, start := ← IO.mkRef none
    written := ← IO.mkRef false, rerun := ← IO.mkRef none }

/-- Notes outputs found without a compile (`ModuleLine.found`): `bucket` when the shared remote cache's
mapping named them, which is not the service, so with no record; else `local-cache` with `record?`. -/
def ModuleLine.noteFound (line? : Option ModuleLine) (record? : Option RemoteExec.Record)
    (fromRemoteCache := false) : BaseIO Unit := do
  if let some line := line? then
    line.found.set (some (if fromRemoteCache then .ofRecord "bucket" none else .ofRecord "local-cache" record?))

/-- Notes a replay of the module's trace, with the trace's record, unless the job noted how it found
the outputs that the trace describes (an archive it unpacked, `fetchFromCache?`). -/
def ModuleLine.noteReplay (line? : Option ModuleLine) (record? : Option RemoteExec.Record) : BaseIO Unit := do
  if let some line := line? then
    line.found.modify fun found? => found? <|> some (.ofRecord "local-cache" record?)

def ModuleLine.noteKept (line? : Option ModuleLine) (record? : Option RemoteExec.Record) : BaseIO Unit := do
  if let some line := line? then
    line.found.set (some (.ofRecord "kept" record?))

def ModuleLine.checkKeptSource (line? : Option ModuleLine) (mod : Module)
    (presetup : ModulePreSetup) : JobM Unit := do
  if let some line := line? then
    let outcome ← line.outcome.get
    line.outcome.set (.error "source-changed")
    mod.checkSourceUnchanged presetup
    line.outcome.set outcome
  else
    mod.checkSourceUnchanged presetup

/-- Writes the job's line `o`, unless the job wrote its line already. -/
def ModuleLine.write (line : ModuleLine) (mod : Module) (o : RemoteOutcome) : IO Unit := do
  let some log := line.log? | return
  if ← line.written.swap true then return
  let start ← match ← line.start.get with
    | some s => pure s
    | none => RemoteLogStart.now
  appendRemoteLog log "lean" mod.name.toString start o

/-- Why a module's job that failed failed, from what has finished (`Module.jobFailure`). -/
inductive JobFailure where
  /-- A job of one of the module's direct imports that its presetup waits on failed. -/
  | importFailed
  /-- The build's cancellation token cut the job short (`--fail-fast`, after another job failed). -/
  | canceled
  /-- The job failed on its own: its presetup (a header it cannot read, an import it cannot find) or its work. -/
  | own
  deriving BEq

/--
Why `mod`'s job failed, with its final state `s`: `importFailed` when a job of one of the module's direct imports that
the presetup waits on failed (an import that was only canceled did not, as the presetup's import fold takes it): its
`elabArts`, its presetup, or, while the build's cancellation token is unset, its `metaExportInfo` (`fetchImportInfo`),
which also waits on its `irArts`. Else `canceled` for a canceled job, else `own`. It reads only jobs that have
finished, and waits for none: an import's job whose failure failed the presetup has finished, or the import's presetup
has (then that job fails too).
-/
def Module.jobFailure (mod : Module) (store : IO.Ref BuildStore) (ctx : BuildContext) (s : JobState) :
    BaseIO JobFailure := do
  let snap ← store.get
  let canceling ← match ctx.cancelTk? with
    | some tk => tk.isSet
    | none => pure false
  -- The result of a job that the build started, if it has finished (read with no wait)
  let finished? {α : Type} (job? : Option (Job α)) : BaseIO (Option (JobResult α)) := do
    let some job := job? | return none
    if ← IO.hasFinished job.task then return some job.task.get else return none
  -- A failed job, but one that was only canceled (as the presetup's import fold takes it)
  let failed {α : Type} (job? : Option (Job α)) : BaseIO Bool := do
    return match ← finished? job? with
      | some (.error _ si) => !si.canceled || si.log.maxLv ≥ .error
      | _ => false
  -- The direct imports, from the module's header if it was read: for each import, every package's
  -- module of its name, as `fetchImportInfo` waits on each
  let imports : Array Module := match (← finished? (snap.getInfo? mod.input)) with
    | some (.ok input _) =>
      -- Not a self-import: the module's own presetup, which it fails, would make it `importFailed`, not `own`
      input.imports.filter (·.module != mod.name) |>.flatMap (ctx.workspace.findModules ·.module)
    | _ => #[]
  -- Once the cancellation token is set, an import's `metaExportInfo` also fails when the token canceled a
  -- continuation it waits on (its `irArts`, after its `elabArts` succeeded), which the renewed state of a
  -- registered job no longer says: so it counts only while the token is unset
  let importFailed ← imports.anyM fun imp =>
    failed (snap.getInfo? imp.elabArts) <||> failed (snap.getInfo? imp.presetup) <||>
      (if canceling then pure false else failed (snap.getInfo? imp.metaExportInfo))
  if importFailed then return .importFailed
  -- A job that failed with no error of its own logged once the build was canceled was canceled
  -- too, as a fetch is (`isCanceledFetch`)
  if s.canceled || (canceling && !(s.log.hasEntries && s.log.maxLv ≥ .error)) then return .canceled
  return .own

/--
Writes the line of a module job that ended before `fetchCore` wrote one: its presetup failed, so
`Job.bindM` never ran the job's work, or `--fail-fast` canceled the job before or between its runs. The
line is `import-failed` when a job of one of the module's direct imports failed, `error` with code `canceled` for a
canceled job, and else `error` with code `setup` (`Module.jobFailure`). The line is written before any reader sees the
job's result. A module whose import failed is no failure of its own (`failedOnlyForService`), so the job logs no
error; a line it cannot append is a warning in its log.
-/
def Module.writeUnwrittenLine (mod : Module) (line : ModuleLine) (job : Job ModuleOutputArtifacts) :
    SpawnM (Job ModuleOutputArtifacts) := .ofFn fun _ _ _ store ctx _ =>
  job.bindTask fun task => BaseIO.mapTask (t := task) (sync := true) fun r => do
    let .error e s := r | return r
    if ← line.written.get then return r
    let o : RemoteOutcome := match ← mod.jobFailure store ctx s with
      | .importFailed => {result := "import-failed"}
      | .canceled => .error "canceled"
      | .own => .error "setup"
    let .error err ← (line.write mod o).toBaseIO | return r
    return .error e <| s.logEntry <| .warning (remoteLineAppendFailure mod.name.toString err)

/--
The path part of a module's action (contract C2.1): plugins, dynlibs and `LEAN_PATH`, rewritten to input-root-relative
form. A plugin or dynlib of the workspace goes in by the digest and executable bit of its output on the service when it
has one (`nativeServiceOutput`, which first promotes a native artifact of this build that has no service record), so
that neither its local bytes nor its mode enter the action; any other one of the workspace with a path in the input
root (an `extern_lib`'s, or one that `buildNativeSharedLib` links on this machine) goes in by path.
A toolchain plugin, one with a path below the local sysroot (`pathBelow?`), is named under the remote one. A plugin or
dynlib with no path in the input root (`remoteBuildPath`) and none below the sysroot makes the request fail.
-/
def remoteHead (presetup : ModulePreSetup) (s : RemoteSession) : JobM (Except PromotionError RemoteHead) := do
  let actionPath ← JobM.runFetchM (getNeutralLoadPath (some s.sysroot))
  let sysrootStr := s.sysroot.toString
  let mut plugins := #[]
  let mut dynlibs := #[]
  let mut inputFiles := #[]
  let mut digestInputs := #[]
  let mut staged : Std.HashMap String FilePath := {}
  for (isPlugin, lib) in presetup.plugins.map (true, ·) ++ presetup.dynlibs.map (false, ·) do
    let some (r, inWorkspace) := actionPath lib
      | return .error (.failed s!"{lib.path} has no path in the action's input root")
    if isPlugin then plugins := plugins.push r else dynlibs := dynlibs.push r
    if inWorkspace then
      if let some previous := staged[r]? then
        unless previous == lib.path do
          return .error (.failed s!"{previous} and {lib.path} both map to {r}")
        continue
      staged := staged.insert r lib.path
      match ← nativeServiceOutput s lib.path with
      | .ok (some o) => digestInputs := digestInputs.push (lib.path, r, o)
      | .ok none => inputFiles := inputFiles.push (lib.path, r)
      | .error e => return .error e
  return .ok {sysroot := sysrootStr, plugins, dynlibs, inputFiles, digestInputs}

/-- A module's outputs as a service action takes them (`Module.serviceFor`): the service record that describes them
and, when this process promoted the module (`Module.promote`, which can restore another process's promotion), its
outputs since then, which hold the service's bytes and are the files that requests name. -/
structure ModuleService where
  record? : Option RemoteExec.Record := none
  promoted? : Option ModuleOutputArtifacts := none

structure ModulePublication where
  promoted : NameMap ModuleOutputArtifacts := {}
  hashes : NameMap Hash := {}
  generation : Nat := 0
  summaries : NameMap (Option ModuleMetaExportInfo) := {}
  retained : Nat := 0

structure ModuleBuildState where
  promotions : Std.Mutex (Std.HashMap Name (IO.Promise (Except PromotionError ModuleService)))
  publication : Std.Mutex ModulePublication
  deriving TypeName

def moduleBuildState : JobM ModuleBuildState := do
  let some cell := (← getBuildContext).moduleBuildState?
    | error "the build has no module service state"
  cell.atomically (m := BaseIO) do
    if let some state := (← get).bind (·.get? ModuleBuildState) then return state
    let state : ModuleBuildState := {promotions := ← Std.Mutex.new {}, publication := ← Std.Mutex.new {}}
    set (some (Dynamic.mk state))
    return state

/--
The environment of a module compile on the service but `LEAN_PATH` (`Module.remoteRunRequest`), as a local compile's
(`compileLeanModule`, `compileEnv`): `PATH` as a local compile has it (`leanCompilePath`, the remote toolchain's
`bin` first) unless `LAKE_LEAN_ENV` names it, the variables of `LAKE_LEAN_ENV`, on Linux the toolchain's library
directory under the remote `sysroot` first on `LD_LIBRARY_PATH`, where the dynamic loader finds Lake's shared library
for a plugin linked against it, the test hook that holds a compile, the usage recorders' test-only switches and the
runtime's variables (`Module.buildLean`). The one declared environment of every remote Lean action: a compile's
launcher sets it with `LEAN_PATH`, and the runtime probe's sets it as it is, so that the probe measures what a compile
maps (`RemoteExec.launch`, `pinnedRuntime`).
-/
def remoteLeanEnv (sysroot : String) : JobM (Array (String × String)) := do
  let leanEnv := (← getLakeEnv).leanEnv
  let leanEnv := if !Platform.isLinux then leanEnv else
    let lib := s!"{sysroot}/lib/lean"
    if leanEnv.any (·.1 == "LD_LIBRARY_PATH") then
      leanEnv.map fun (n, v) => if n == "LD_LIBRARY_PATH" then (n, s!"{lib}:{v}") else (n, v)
    else leanEnv.push ("LD_LIBRARY_PATH", lib)
  let path := if leanEnv.any (·.1 == "PATH") then #[] else
    #[("PATH", leanCompilePath (FilePath.mk s!"{sysroot}/bin/lean"))]
  return path ++ leanEnv ++ ((← IO.getEnv "LAKE_TEST_HOLD_AFTER").toArray.map ("LEAN_TEST_HOLD_AFTER", ·)) ++
    (← usageTestEnv) ++ (← leanRuntimeEnv)

/--
Lake's static launcher for this build's remote Lean actions (`RemoteLauncher`): `bin/lake-launch` beside this Lake,
which the route-lake overlay ships, or the file `LAKE_REMOTE_EXEC_STATIC_LAUNCHER` names, with its SHA-256. One path and
one identity: `LAKE_REMOTE_EXEC_LAUNCHER`, which images set to the launcher of older Lakes, is not read, and the build
says so once at verbose level. A toolchain without the launcher can send no compile whose result Lake stores, and nothing
stands in for it (no interpreter, no `env` of the worker's image): the error names why (`Module.fetchRemote` refuses
remote reuse with it), before any action is sent. The file is read and hashed again only when its path, size or
modification time changed (`launcherRead`).
-/
def remoteLauncher (s : RemoteSession) : JobM (Except String RemoteLauncher) := do
  if let some old := s.cfg.ignoredLauncher? then
    unless (← ignoredLauncherNoticed.swap true) do
      logVerbose s!"LAKE_REMOTE_EXEC_LAUNCHER={old} is ignored: this Lake starts its remote Lean actions through its \
        static launcher (LAKE_REMOTE_EXEC_STATIC_LAUNCHER names another)"
  let path := s.cfg.launcher?.getD ((← getLakeEnv).lake.binDir / "lake-launch")
  let st? ← match ← path.metadata.toBaseIO with
    | .ok m => pure (if m.type == .file then some m else none)
    | .error _ => pure none
  let some st := st?
    | return .error s!"the build service's compiles run through Lake's static launcher, and there is no launcher file \
        at {path} (the route-lake overlay ships bin/lake-launch beside Lake; LAKE_REMOTE_EXEC_STATIC_LAUNCHER names \
        another)"
  if let some (p, size, mtime, l) ← launcherRead.get then
    if p == path && size == st.byteSize && mtime == st.modified then return .ok l
  match ← (IO.FS.readBinFile path).toBaseIO with
  | .ok bytes =>
    let l : RemoteLauncher := {path, sha256 := sha256Bytes bytes, size := bytes.size}
    launcherRead.set (some (path, st.byteSize, st.modified, l))
    return .ok l
  | .error e => return .error s!"Lake's static launcher {path} cannot be read: {e}"

/-- The runtime this build pins for the compiles of `mod` on the service (`pinnedRuntime`), of the worker selector
its actions name (`RemoteSession.platformJson`), probed through the launcher in a compile's environment
(`remoteLeanEnv`). -/
def Module.pinnedRuntime (mod : Module) (s : RemoteSession) : JobM (Except PromotionError ServiceRuntimePin) := do
  let launcher ← match ← remoteLauncher s with
    | .ok l => pure l
    | .error e => return .error (.failed e)
  Lake.pinnedRuntime s launcher (← remoteLeanEnv s.sysroot.toString) (s.platformJson mod.name.toString)

/-- The pin after `stale` for the compiles of `mod` (`repinRuntime`), probed as `Module.pinnedRuntime` probes. -/
def Module.repinRuntime (mod : Module) (s : RemoteSession) (stale : Nat) :
    JobM (Except PromotionError ServiceRuntimePin) := do
  let launcher ← match ← remoteLauncher s with
    | .ok l => pure l
    | .error e => return .error (.failed e)
  Lake.repinRuntime s launcher (← remoteLeanEnv s.sysroot.toString) (s.platformJson mod.name.toString) stale

/-- The recorded pin of the compiles of `mod` (`lastPinnedRuntime`) as a pin for a build that cannot probe, with the
launcher it was probed through; with `notice`, the build's one line on it (`noteRecordedPin`). `none` without a launcher
or a record. -/
def Module.recordedPin? (mod : Module) (s : RemoteSession) (notice : Bool) : JobM (Option ServiceRuntimePin) := do
  let .ok launcher ← remoteLauncher s | return none
  let some recorded ← Lake.lastPinnedRuntime s launcher (s.platformJson mod.name.toString) | return none
  if notice then noteRecordedPin recorded
  return some {epoch := 0, runtime := recorded.runtime, launcher}

/--
The pin of a build that cannot probe, for `mod`'s restores and keep decisions alike (`Module.recordedPin?`): under
`--no-build`, which sends no request, or when this process found the service unreachable. `none` for a build that can
probe, which probes fresh and re-keys before every reuse route, and for a service that refused or failed in another way.
-/
def Module.unprobedPin? (mod : Module) (s : RemoteSession) : JobM (Option ServiceRuntimePin) := do
  if (← getNoBuild) then return ← mod.recordedPin? s false
  if (← sessionDecision s) matches .unreachable _ then return ← mod.recordedPin? s true
  return none

/-- The service record of the module's outputs `arts`, its job's result: its trace's, if the trace describes those
outputs. -/
def Module.serviceRecordOf? (mod : Module) (arts : ModuleOutputArtifacts) : JobM (Option RemoteExec.Record) := do
  if let some record := arts.remote? then return some record
  let savedTrace ← readTraceFile mod.traceFile
  let some record := savedTrace.remote? | return none
  let some traced := savedTrace.moduleOutputDescrs? | return none
  if traced.heldEntry? != arts.heldEntry? || (savedTrace.usageKeep?.isSome && traced.heldEntry?.isNone) then
    return none
  let ds := arts.descrs
  let same (a b : Option ArtifactDescr) := a.map (·.hash) == b.map (·.hash)
  let describes := ds.olean.hash == traced.olean.hash && ds.ilean.hash == traced.ilean.hash &&
    same ds.oleanServer? traced.oleanServer? && same ds.oleanPrivate? traced.oleanPrivate? &&
    same ds.irSig? traced.irSig? && same ds.ir? traced.ir? && same ds.c? traced.c? && same ds.bc? traced.bc?
  return if describes then some record else none

/-- Each output of a module's service action: its path in the input root, its extension (its name in the service
record) and its local file. -/
def Module.remoteOutputFiles (mod : Module) : List (String × String × FilePath) := [
  (remoteLibPath mod "olean", "olean", mod.oleanFile),
  (remoteLibPath mod "olean.server", "olean.server", mod.oleanServerFile),
  (remoteLibPath mod "olean.private", "olean.private", mod.oleanPrivateFile),
  (remoteLibPath mod "ilean", "ilean", mod.ileanFile),
  (remoteLibPath mod "ir.sig", "ir.sig", mod.irSigFile),
  (remoteLibPath mod "ir", "ir", mod.irFile),
  (remoteIrPath mod "c", "c", mod.cFile),
  (remoteIrPath mod "bc", "bc", mod.bcFile),
  (serviceReadsName, "reads", mod.serviceReadsFile),
  (remoteLibPath mod "qtrace", "qtrace", mod.qtraceFile),
  (remoteLibPath mod "qcontrib", "qcontrib", mod.qcontribFile),
  (remoteLibPath mod "qtimes", "qtimes", mod.qtimesFile)]

def Module.rejectedRecordFile (mod : Module) (record : RemoteExec.Record) : FilePath :=
  let key := (sha256Bytes (toJson record).compress.toUTF8).hex
  mod.traceFile.addExtension s!"remote-rejected-{key}"

def Module.recordRejected (mod : Module) (record? : Option RemoteExec.Record) : BaseIO Bool := do
  let some record := record? | return false
  (mod.rejectedRecordFile record).pathExists

def Module.retireRecord (mod : Module) (record : RemoteExec.Record) : JobM Unit := do
  let marker := mod.rejectedRecordFile record
  writeFileAtomic marker ""
  let trace ← readTraceFile mod.traceFile
  if trace.remote?.map mod.rejectedRecordFile == some marker then
    removeFileIfExists mod.traceFile
    removeStamp mod.outputsStampFile mod.name.toString

def retiredHeldEntryFile (store : Lake.Usage.Store) (name : Sha256) : FilePath :=
  store.root / "service-retired" / name.hex

def heldEntryRetired (name? : Option Sha256) : JobM Bool := do
  let some name := name? | return false
  (retiredHeldEntryFile (← getBuildContext).usage.store name).pathExists

def Module.checkHeldEntryNotRetired (mod : Module) (name? : Option Sha256) : JobM Unit := do
  let some name := name? | return
  if ← heldEntryRetired (some name) then
    error s!"{mod.name}: kept usage entry {name.hex} is retired"

def heldKeepUsable (name? : Option Sha256) (generation? : Option Nat) (remote? : Option RemoteExec.Record) :
    JobM Bool := do
  -- Older remote keeps did not record which shared entry supplied their outputs.
  if name?.isNone && generation?.isSome && remote?.isSome then return false
  return !(← heldEntryRetired name?)

def Module.heldKeepReplay (mod : Module) (record : RemoteExec.Record) (name : Sha256) : BlobReplay := {
  action := record.action
  heldEntry? := some name
  run := fun digest => do
    let message := s!"{mod.name}: kept usage entry {name.hex} lost build-service output {digest}"
    let cfg ← getBuildConfig
    unless cfg.heldReader || cfg.noBuild do
      let marker := retiredHeldEntryFile (← getBuildContext).usage.store name
      unless ← marker.pathExists do
        if let .error e ← (writeFileAtomic marker "").toBaseIO then
          return .error (.failed s!"{message}. Could not retire the entry: {e}")
    return .error (.failed message)
}

def Module.missingRecordedOutputs (mod : Module) (record : RemoteExec.Record) (select : String → Bool)
    (descrs : ModuleOutputDescrs) (arts? : Option ModuleOutputArtifacts := none) :
    BaseIO (Array (RemoteExec.RecordOutput × FilePath × ArtifactDescr)) := do
  let mut needed := #[]
  for (_, ext, file) in mod.remoteOutputFiles do
    unless select ext do continue
    let some descr := descrs.find? ext | continue
    let some out := record.outputs.get? ext | continue
    unless descr.ext == ext do continue
    let path := (arts?.bind (·.find? ext)).map (·.path) |>.getD file
    unless ← path.pathExists do
      needed := needed.push (out, path, descr)
  return needed

public def Module.hasMissingRecordedOutputs (mod : Module) (select : String → Bool)
    (records? : Option FilePath := none) : LogIO Bool := do
  let trace ← readTraceFile mod.traceFile records?
  let some record := trace.remote? | return false
  let some descrs := trace.moduleOutputDescrs? | return false
  return !(← mod.missingRecordedOutputs record select descrs).isEmpty

def Module.usesSharedServiceCache (mod : Module) : JobM Bool := do
  return (← mod.pkg.isArtifactCacheWritable) && (← mod.pkg.restoreAllArtifacts) &&
    (← ModuleReads.load mod.readsFile (fresh := false)).known

def Module.verifyFetchedOutput (mod : Module) (record : RemoteExec.Record)
    (out : RemoteExec.RecordOutput) (file : FilePath) (descr : ArtifactDescr) (cacheable := true) :
    JobM Unit := do
  let readOnly := (← getHeldReader) || (← getNoBuild)
  let cache? ← if cacheable && !readOnly && (← mod.pkg.isArtifactCacheWritable) &&
      !(← mod.recordRejected (some record)) && (← ModuleReads.load mod.readsFile (fresh := false)).known
    then some <$> getLakeCache else pure none
  unless ← saveMaterializedArtifact cache? out file descr (writeHash := !readOnly) do
    removeOutputFile file
    unless readOnly do mod.retireRecord record
    error s!"{file}: the build service's bytes do not match the digest or hash recorded for {mod.name}"

def Module.fetchRecordedOutputs? [MonadJobK m] (mod : Module) (record : RemoteExec.Record)
    (exts : Array String) (descrs : ModuleOutputDescrs) (arts? : Option ModuleOutputArtifacts := none)
    (replay? : Option BlobReplay := none) (lost? : Option RemoteExec.Error := none) :
    m Bool := ofJobK do
  let cfg ← getBuildConfig
  let reader := cfg.heldReader
  mod.checkHeldEntryNotRetired descrs.heldEntry?
  let replay? := (descrs.heldEntry?.map (mod.heldKeepReplay record)) <|> replay?
  let mut lost? := lost?
  repeat
    let needed ← mod.missingRecordedOutputs record exts.contains descrs arts?
    if needed.isEmpty then return true
    let some s ← remoteSession?
      | error s!"{needed[0]!.2.1}: {mod.name}'s output is held by the build service; set LAKE_REMOTE_EXEC to fetch it"
    let outcome ← IO.mkRef (RemoteOutcome.error "materialize")
    unless ← useService s outcome do return false
    let (claimed, others) ← claimHeldFetches (needed.map fun (out, file, _) => (file, out.digest))
    let mine := needed.filter fun (out, file, _) => claimed.contains (file, out.digest)
    try
      unless mine.isEmpty do
        let cache ← getLakeCache
        let rejected ← mod.recordRejected (some record)
        let cacheable := !rejected && !(arts?.any fun arts => arts.cacheSkipped || arts.untraced)
        let shared ← mod.usesSharedServiceCache
        let shared := shared && cacheable && !cfg.noBuild
        let mine ← if !shared && !cfg.noBuild && !rejected && (← mod.pkg.isArtifactCacheReadable) then
            mine.filterM fun (out, file, descr) => do
              return !(← cache.restoreServiceOutput out descr file)
          else pure mine
        let files := mine.map fun (out, file, _) => (out.digest, file, out.executable)
        let download? := if shared then some fun epoch => do
            for (out, file, descr) in mine do
              let result ← try cache.materializeHeldOutput s epoch out descr file catch e =>
                unless reader do mod.retireRecord record
                throw e
              if let .error e := result then return .error e
            return .ok {}
          else none
        let fetched ← materializeHeldFiles? s mod.name.toString files replay? lost?
          (rerunLost := !reader) (download? := download?)
        unless fetched do return false
        unless download?.isSome do
          for (out, file, descr) in mine do
            mod.verifyFetchedOutput record out file descr cacheable
    finally
      releaseHeldFetches claimed
    if others.isEmpty then return true
    for task in others do discard <| IO.wait task
    lost? := none
  return false

def Module.recordedOutputs? (mod : Module) (arts? : Option ModuleOutputArtifacts) :
    JobM (Option (RemoteExec.Record × ModuleOutputDescrs)) := do
  let (record?, descrs?) ← match arts? with
    | some arts => pure (← mod.serviceRecordOf? arts, some arts.descrs)
    | none =>
      let trace ← readTraceFile mod.traceFile
      pure (trace.remote?, trace.moduleOutputDescrs?)
  return Prod.mk <$> record? <*> descrs?

def Module.fetchHeldOutputs (mod : Module) (exts : Array String) (arts? : Option ModuleOutputArtifacts)
    (record : RemoteExec.Record) (descrs : ModuleOutputDescrs) (lost? : Option RemoteExec.Error := none) :
    JobM Unit := do
  let reader ← getHeldReader
  let report (why : String) : JobM Unit := do
    for (_, file, descr) in ← mod.missingRecordedOutputs record exts.contains descrs arts? do
      logError s!"{mod.name}: cannot fetch {file}, which the build service holds: {why}; \
        run `lake build +{mod.name}:{descr.ext}`"
  try
    if ← mod.fetchRecordedOutputs? record exts descrs arts? (lost? := lost?) then return
  catch e =>
    if reader then report "the build service could not supply it (see the error above)"
    throw e
  if reader then
    report "the build service lost it, and a reader runs no action"
    failure
  error s!"{mod.name}: the build service did not supply its outputs; run `lake build +{mod.name}`"

public def Module.fetchOutputs (mod : Module) (exts : Array String)
    (arts? : Option ModuleOutputArtifacts := none) : JobM Unit := do
  let some (record, descrs) ← mod.recordedOutputs? arts? | return
  mod.fetchHeldOutputs exts arts? record descrs

public def Module.restoreRecordedOutput (mod : Module) (arts : ModuleOutputArtifacts) (ext : String) :
    JobM Unit := do
  if ← getNoBuild then return
  let some art := arts.find? ext | return
  let some (_, _, file) := mod.remoteOutputFiles.find? (·.2.1 == ext) | return
  if art.path == file || (← file.pathExists) then return
  let some (record, descrs) ← mod.recordedOutputs? (some arts) | return
  mod.fetchHeldOutputs #[ext] none record descrs

public def Module.hasMissingImportFiles (mod : Module) (records? : Option FilePath := none) : LogIO Bool :=
  mod.hasMissingRecordedOutputs importArtExts.flatten.contains records?

public def Module.fetchImportFiles (mod : Module) (arts? : Option ModuleOutputArtifacts := none) :
    JobM Unit :=
  mod.fetchOutputs importArtExts.flatten arts?

public def fetchModuleOutputs (modules : Array (Module × Array String × Option ModuleOutputArtifacts)) :
    JobM Unit := do
  let s? ← remoteSession?
  let batch := s?.any (·.cfg.lazy)
  let cfg ← getBuildConfig
  let mut held := #[]
  let mut shared := #[]
  for (mod, exts, arts?) in modules do
    let some (record, descrs) ← mod.recordedOutputs? arts? | continue
    mod.checkHeldEntryNotRetired descrs.heldEntry?
    let files ← mod.missingRecordedOutputs record exts.contains descrs arts?
    unless files.isEmpty do
      let sharedCache ← mod.usesSharedServiceCache
      let cached ← if batch && cfg.heldReader && !cfg.noBuild && !sharedCache &&
          (← mod.pkg.isArtifactCacheReadable) && !(← mod.recordRejected (some record)) then do
          let cache ← getLakeCache
          files.anyM fun (_, _, descr) => (cache.artifactDir / descr.relPath).pathExists
        else pure false
      if !batch || sharedCache || cached then
        shared := shared.push (mod, exts, arts?, record, descrs)
      else
        held := held.push (mod, exts, arts?, record, descrs, files)
  let reader := cfg.heldReader
  let canBatch ← if let some s := s? then
      pure <| held.size > 1 && ((← sessionDecision s) matches .active)
    else pure false
  let losses ← match canBatch, s? with
    | true, some s => do
      let losses ← materializeTogether s
        (held.map fun (_, _, _, _, _, files) => files.map fun (out, file, _) => (out.digest, file, out.executable))
      for (mod, _, arts?, record, _, files) in held do
        let cacheable := !(arts?.any fun arts => arts.cacheSkipped || arts.untraced)
        for (out, file, descr) in files do
          if ← file.pathExists then mod.verifyFetchedOutput record out file descr cacheable
      pure losses
    | _, _ => pure (held.map fun _ => none)
  let pending := shared.map (·, none) ++
    (held.zip losses).map fun ((mod, exts, arts?, record, descrs, _), lost?) =>
      ((mod, exts, arts?, record, descrs), lost?)
  let mut failed? : Option Log.Pos := none
  for ((mod, exts, arts?, record, descrs), lost?) in pending do
    if failed?.isSome then
      for (_, file, descr) in ← mod.missingRecordedOutputs record exts.contains descrs arts? do
        logError s!"{mod.name}: cannot fetch {file}, which the build service holds: not fetched after the failure above; \
          run `lake build +{mod.name}:{descr.ext}`"
    else if reader then
      try mod.fetchHeldOutputs exts arts? record descrs lost? catch pos => failed? := some pos
    else
      mod.fetchHeldOutputs exts arts? record descrs lost?
  if let some pos := failed? then throw pos

public def fetchImportFilesOf (modules : Array (Module × Option ModuleOutputArtifacts)) : JobM Unit :=
  fetchModuleOutputs (modules.map fun (mod, arts?) => (mod, importArtExts.flatten, arts?))

public def fetchAllOutputsOf (modules : Array Module) : JobM Unit :=
  fetchModuleOutputs (modules.map fun mod => (mod, (mod.remoteOutputFiles.map (·.2.1)).toArray, none))

def fetchImportOutputs (imports : NameMap ImportArtifacts) : JobM Unit := do
  if (← getLakeEnv).remoteExec?.isNone then return
  let mut selected := #[]
  for (name, paths) in imports do
    if paths.origin? == some .toolchain then continue
    let rows := paths.toArrays
    unless ← rows.anyM (·.anyM (fun path => (!·) <$> path.pathExists)) do continue
    let some mod ← findModule? name | continue
    let arts ← (← mod.elabArts.fetch).await
    let mut exts := #[]
    for i in [:rows.size] do
      for j in [:rows[i]!.size] do
        exts := exts.push importArtExts[i]![j]!
    selected := selected.push (mod, exts, some arts)
  fetchModuleOutputs selected

/--
The read record of the module's compile on the build service (`Module.serviceReadsFile`, as the service returned it), in
Lake's terms (`ModuleReads.ofServiceRecord`), with what its request handed the action (`handed`). The service's file
goes once read: the module's own record (`Module.readsFile`) is the one the outputs carry.
-/
def Module.serviceReads (mod : Module) (handed : ServiceHanded) : JobM ModuleReads := do
  -- The files whose raw bytes the key holds: the request's names but its declared outputs, the source's names and the
  -- imports' artifacts
  let reads ← ModuleReads.ofServiceRecord mod.serviceReadsFile (handed.names.map (·.1)) handed.imports handed.outputs
    handed.sysroot (keyedEnvNames (← getLakeEnv).leanEnv)
    (notRaw := handed.outputs ++ handed.sources ++ handed.imports) (plain := handed.plain)
  removeFileIfExists mod.serviceReadsFile
  -- As for a local compile (`Module.buildLean`): the first observation the key does not determine, by its spelling
  if let some (p, op) := reads.first? then
    logWarning s!"{mod.name}: its compile observed '{p}' ({op}), which its key does not determine, so it gets no key \
      and compiles on every build; to key a file it reads, declare it in the library's `needs`"
  return reads

/-- `arts` with no Lake cache entry, unless `reads` is known: the key of the outputs of a compile whose record is not
known covers nothing another build computes (`ModuleReads.trace?`). -/
def ModuleOutputArtifacts.cacheIfKnown (arts : ModuleOutputArtifacts) (reads : ModuleReads) : ModuleOutputArtifacts :=
  if reads.known then arts else {arts with olean := {arts.olean with cacheSkipped := true}}

/-- The import artifacts `old` of a module with the paths of its promoted outputs `arts` (`ModuleService.promoted?`). -/
def ModuleOutputArtifacts.importArtifacts (arts : ModuleOutputArtifacts) (old : ImportArtifacts) : ImportArtifacts :=
  {old with toArrays := old.toArrays.mapIdx fun i row => row.mapIdx fun j path =>
    let promoted? := arts.find? importArtExts[i]![j]!
    (promoted?.map (·.path)).getD path}

/-- A promotion checks the build's cancellation token around waits that do not observe it. -/
def checkPromotionCanceled : JobM Unit := do
  if let some tk := (← getBuildContext).cancelTk? then
    if ← tk.isSet then Job.cancelJob

/--
Writes the saved trace of a service action's outputs `arts` under `depTrace` with the service's record, with the right
to record the action's result (`Recordable`, which only a pinned action has): the trace a later build replays.
-/
def Module.saveServiceTrace (mod : Module) (_ : Recordable) (depTrace : BuildTrace) (arts : ModuleOutputArtifacts)
    (log : Log) (record : RemoteExec.Record) (usageKeep? : Option UsageKeep := none) : JobM Unit :=
  writeBuildTrace mod.traceFile depTrace (toJson arts.descrs) log (remote? := some record) (usageKeep? := usageKeep?)

/--
Ends a promotion of the module (`Module.promoteUnder`, `Module.restorePromoted?`), whose files now hold the outputs
`arts` with the service's bytes and whose trace is written under `depTrace`, the module's trace after the promotion of
its inputs (`Module.retrace`): the trace of a `--no-build` run goes. With the right to record the promotion's result
(`grant?`, which only a pinned promotion has) and traced outputs, when the old `.ltar` existed (`hadLtar`) or the build
writes `-o` mappings, it packs that archive after writing the trace, and the build publishes the replacement outputs
and their archive key together. Otherwise (an untraced promotion, or one with no such right) the previous archive
mapping goes. The contribution digest is also replaced because the importers' decisions read the new contribution
record.
-/
def Module.notePromoted (mod : Module) (depTrace : BuildTrace) (hadLtar : Bool) (grant? : Option Recordable)
    (arts : ModuleOutputArtifacts) : JobM ModuleOutputArtifacts := do
  removeFileIfExists (mod.traceFile.addExtension "nobuild")
  let outputsRef? ← if (← localRuntimeDigest).isSome then Internal.getOutputsRef? mod.pkg else pure none
  let mut arts := arts
  let recorded := grant?.isSome && !arts.untraced
  if recorded && (hadLtar || outputsRef?.isSome) then
    -- After the trace, which the archive holds
    arts := {arts with ltar? := some (← mod.packLtar arts)}
  -- The key of `trackOutputsIfEnabled` for a module that its job did not build on the service
  let jobHash := (← mod.elabArts.fetch).getTrace.hash
  (← moduleBuildState).publication.atomically (m := BaseIO) do
    let current ← get
    let oldHash := (current.hashes.find? mod.name).getD jobHash
    let hashes ← match grant? with
      | some _ =>
        if arts.untraced then do
          if let some ref := outputsRef? then ref.modify (·.erase oldHash)
          pure (current.hashes.erase mod.name)
        else do
          if let (some ref, some ltar) := (outputsRef?, arts.ltar?) then
            ref.replace oldHash depTrace.hash ltar.descr (mod.platformIndependent.getD false)
          pure (current.hashes.insert mod.name depTrace.hash)
      | none => do
        if let some ref := outputsRef? then ref.modify (·.erase oldHash)
        pure (current.hashes.erase mod.name)
    set ({
      promoted := current.promoted.insert mod.name arts
      hashes := hashes
      generation := current.generation + 1
    } : ModulePublication)
  let contrib? := arts.contribSha256? >>= Sha256.ofHex?
  ((← getBuildContext).usage.contribs.atomically
    (modify fun m => match contrib? with | some sha => m.insert mod.name sha | none => m.erase mod.name) : BaseIO Unit)
  return arts

/--
Another Lake process's promotion of the module, if the Lake cache entry of `depTrace`, the module's trace after the
promotion of its inputs (`Module.retrace`) under the pin of `grant` (a pinned promotion's right to record its result,
`Recordable`), has the service's record (`Module.promoteUnder` reads it under the input lock): restores the entry's
outputs over the module's files, writes the trace as a promotion does, with that record, and ends the promotion as
`Module.promoteUnder` does (`Module.notePromoted`). Called under the module's publication lock
(`Module.lockPublication`): the old trace goes before any output, so that a kill leaves no trace that describes other
outputs.
-/
def Module.restorePromoted? (mod : Module) (s : RemoteSession) (grant : Recordable) (depTrace : BuildTrace) :
    JobM (Option ModuleService) := do
  let out? ← try (← getLakeCache).readOutputs? mod.pkg.cacheScope depTrace.hash catch e => do
    dropLogFrom e
    pure none
  let some out := out? | return none
  unless ← usageKeepCurrent out.usageKeep? do return none
  let some record := out.remote? | return none
  if ← mod.recordRejected (some record) then return none
  let arts? ← try some <$> resolveModuleOutputArtifacts (.ofData out.data (remote? := some record)) catch e => do
    dropLogFrom e
    pure none
  let some arts := arts? | return none
  unless ← heldKeepUsable arts.heldEntry? out.usageKeep? out.remote? do return none
  if let some why ← mod.storedTraceRefusal? arts.qtraceSha256? (arts.qtrace?.map (·.path)) then
    logVerbose s!"{mod.name}: the cached promotion is not reused: {why}"
    return none
  let log := (← readTraceFile mod.traceFile).log
  let hadLtar ← mod.ltarFile.pathExists
  let eager := !s.cfg.lazy || hadLtar || (← Internal.getOutputsRef? mod.pkg).isSome
  if eager && (mod.remoteOutputFiles.any fun (_, ext, _) => (arts.find? ext).any (·.held?.isSome)) then
    return none
  checkPromotionCanceled
  removeFileIfExists mod.traceFile
  -- The files have the local build's bytes, which `restoreArtifact` would replace only with a warning; the `.ltar` goes
  -- too, as in a promotion
  mod.clearOutputArtifacts
  mod.clearOutputHashes
  let some arts ← mod.restoreAllArtifacts? arts (ltarCommit? := some (.restored, depTrace.hash)) | do
    mod.clearOutputArtifacts
    return none
  checkPromotionCanceled
  mod.saveServiceTrace grant depTrace arts log record (usageKeep? := out.usageKeep?)
  let arts ← mod.notePromoted depTrace hadLtar (some grant) arts
  return some {record? := some record, promoted? := some arts}

/-- The value of `job`, a job of the build that ended; else why there is none, naming `what` the job made. -/
def awaitBuilt (what : String) (job : Job α) : ExceptT String JobM α := do
  let some a ← job.wait? | throwThe String s!"the job of {what} failed"
  return a

/-- The monad of `Module.promotedExportInfo?`: each module's result, once computed, and why a result cannot be computed
(`Module.retrace` then keeps the module's trace). -/
abbrev PromotedExportInfoM := StateT (NameMap (Option ModuleMetaExportInfo)) (ExceptT String JobM)

/--
The import info (`importInfo`) of the module `modName`, whose direct imports are `imports` (`ModuleInput.imports`), as
`fetchImportInfo` makes it from the export infos of the imports: for each import, the one that `expInfo?` gives, else
the build's (`metaExportInfo`). Also whether `expInfo?` gave any.
-/
def mixImportInfo (modName : Name) (isModule : Bool) (imports : Array ModuleImport)
    (expInfo? : Module → PromotedExportInfoM (Option ModuleMetaExportInfo)) :
    PromotedExportInfoM (ModuleImportInfo × Bool) := do
  let level := importerLevel isModule
  let mut info := ModuleImportInfo.nil modName
  let mut changed := false
  for imp in imports do
    -- The first module of the name, as `fetchImportInfo` takes it
    let some mod := imp.module? | continue
    match ← expInfo? mod with
    | some expInfo =>
      changed := true
      info := info.addImport level imp.toImport expInfo
    | none =>
      info := info.addImport level imp.toImport (← awaitBuilt mod.name.toString (← mod.metaExportInfo.fetch))
  return (info, changed)

mutual

/--
The export info of `mod` (`metaExportInfo`) as the next build computes it once the promotions `promoted`
(`promotedModules`) are in place: from the outputs of its promotion if `mod` was promoted, and from the import info that
its imports' export infos then give (`promotedImportInfo?`), as `computeExportInfo` and `computeMetaExportInfo` make it.
It is `none` when the export info is the build's: neither `mod` nor a module that it imports, directly or not, was
promoted.
-/
partial def Module.promotedExportInfo? (promoted : NameMap ModuleOutputArtifacts) (mod : Module)
    (onMemo : Name → BaseIO Unit := fun _ => pure ()) : PromotedExportInfoM (Option ModuleMetaExportInfo) := do
  if let some info? := (← get).find? mod.name then
    onMemo mod.name
    return info?
  let input ← awaitBuilt mod.name.toString (← mod.input.fetch)
  let importInfo? ← promotedImportInfo? promoted mod.name input.header.isModule input.imports onMemo
  let own? := promoted.find? mod.name
  let info? ← if own?.isNone && importInfo?.isNone then pure none else some <$> do
    let elabArts ← match own? with
      | some arts => pure arts
      | none => do awaitBuilt mod.name.toString (← mod.elabArts.fetch)
    -- As in `recBuildIRArts`: the IR is the elaboration's unless code generation was postponed
    let irArts ← awaitBuilt mod.name.toString (← mod.irArts.fetch)
    let irArts := match own? with
      | some arts =>
        if arts.c?.isSome then arts
        else {irArts with olean := arts.olean, oleanServer? := arts.oleanServer?, oleanPrivate? := arts.oleanPrivate?}
      | none => irArts
    let importInfo ← match importInfo? with
      | some info => pure info
      | none => do awaitBuilt mod.name.toString (← mod.importInfo.fetch)
    let info := mkExportInfo mod.name input.trace elabArts.olean importInfo
    match mkMetaExportInfo mod.name info irArts importInfo with
    | .ok info => pure info
    | .error e => throwThe String s!"{mod.name}: {e}"
  modify (·.insert mod.name info?)
  return info?

/--
The import info (`importInfo`) of the module `modName`, whose direct imports are `imports` (`ModuleInput.imports`), as
the next build computes it once the promotions `promoted` are in place (`Module.promotedExportInfo?`, `mixImportInfo`);
`none` when the export info of no import changed.
-/
partial def promotedImportInfo? (promoted : NameMap ModuleOutputArtifacts) (modName : Name) (isModule : Bool)
    (imports : Array ModuleImport) (onMemo : Name → BaseIO Unit := fun _ => pure ()) :
    PromotedExportInfoM (Option ModuleImportInfo) := do
  let (info, changed) ← mixImportInfo modName isModule imports fun mod => mod.promotedExportInfo? promoted onMemo
  return if changed then some info else none

end

/--
The module's library trace (the first of its local inputs, `recFetchPreSetup`, `loadedLibsTrace`) mixed again from the
libraries its setup loads (`ModulePreSetup.libFiles`) with the hash of the service's output for each that this process
promoted (`NativeArtifact.promotedHash?`); `none` when the module loads none that it promoted, or its trace takes no
library trace (`platformIndependent`). Its error says why when those files do not give the library trace of the
module's setup.
-/
def Module.promotedLibTrace? (mod : Module) (presetup : ModulePreSetup) : ExceptT String JobM (Option BuildTrace) := do
  if mod.platformIndependent == some true then return none
  let mut promoted := false
  let mut libFiles := #[]
  for (p, h?) in presetup.libFiles do
    match (← nativeArtifact? p).bind (·.promotedHash?) with
    | some h =>
      promoted := true
      libFiles := libFiles.push (p, some h)
    | none => libFiles := libFiles.push (p, h?)
  unless promoted do return none
  unless presetup.trace.inputs[1]?.map (·.hash) == some (loadedLibsTrace presetup.libFiles).hash do
    throwThe String "its library trace is not the one that its setup made"
  return some (loadedLibsTrace libFiles)

/--
Recomputes the module's trace from the import and library traces recorded with the promoted outputs.
-/
def Module.remixPromotedTrace (mod : Module) (presetup : ModulePreSetup) (s : RemoteSession)
    (info? : Option ModuleImportInfo) (libTrace? : Option BuildTrace) : ExceptT String JobM BuildTrace := do
  if info?.isNone && libTrace?.isNone then return s.mixTimeout presetup.trace
  let malformed := "its trace is not the one that its setup makes"
  let mut inputs := presetup.trace.inputs
  if let some info := info? then
    let some deps := inputs[0]? | throwThe String malformed
    let atServer := mod.importsAtServer presetup
    let (built, _) ← (mixImportInfo mod.name presetup.isModule presetup.directImports fun _ => pure none).run' {}
    unless deps.inputs[1]?.map (·.hash) == some (built.importsTrace atServer).hash do
      throwThe String "its imports' trace is not the one that its setup made"
    let some deps := deps.withInput? 1 (info.importsTrace atServer) | throwThe String malformed
    inputs := inputs.set! 0 deps
  if let some libTrace := libTrace? then
    inputs := inputs.set! 1 libTrace
  let some trace := presetup.trace.withInputs? inputs | throwThe String malformed
  return s.mixTimeout trace

partial def sameRetrace (a b : BuildTrace) : Bool :=
  a.caption == b.caption && a.hash == b.hash && a.mtime == b.mtime &&
    a.inputs.size == b.inputs.size && (a.inputs.zip b.inputs).all (fun (a, b) => sameRetrace a b)

def sameExportSummary (a? b? : Option ModuleMetaExportInfo) : Bool :=
  let traces (e : ModuleMetaExportInfo) :=
    #[e.srcTrace, e.artsTrace, e.transTrace, e.metaArtsTrace, e.irSigArtsTrace, e.allArtsTrace,
      e.serverArtsTrace, e.irArtsTrace, e.metaTransTrace, e.allTransTrace, e.legacyTransTrace,
      e.irSigTransTrace, e.serverTransTrace, e.serverAllTransTrace, e.irTransTrace, e.irSigAllTransTrace]
  match a?, b? with
  | none, none => true
  | some a, some b =>
    a.arts.toArrays == b.arts.toArrays && a.allArts.toArrays == b.allArts.toArrays &&
      ((traces a).zip (traces b)).all fun (a, b) => sameRetrace a b
  | _, _ => false

/--
The trace of the module's action as the next build computes it from the files, with the timeout rule
(`RemoteSession.mixTimeout`), for an action on the service whose request promoted inputs (`Module.fetchRemote`'s,
`Module.promote`'s): the module's trace (`ModulePreSetup.trace`) with the imports' trace and the library trace mixed
again from the hashes of the service's outputs that this process's promotions put in place of the outputs that the
build's jobs hashed (`promotedImportInfo?`, `Module.promotedLibTrace?`). It is the module's trace when no promotion
changed either. An error says why it cannot be computed: the module's trace is not the mix that `recFetchPreSetup`
makes, the same mix with no promotion substituted does not give the imports' trace or the library trace of the
module's setup, or a job it reads failed.
-/
def Module.retraceInputs (mod : Module) (presetup : ModulePreSetup) (s : RemoteSession) :
    JobM (Except String BuildTrace) := ExceptT.run do
  let env ← getLakeEnv
  let start ← if env.traceRetrace then IO.threadCpuNanosNow else pure 0
  let publication := (← moduleBuildState).publication
  let view ← publication.atomically (m := BaseIO) get
  let promoted := view.promoted
  let importPromoted ← if promoted.isEmpty then pure false else do
    let imps ← awaitBuilt mod.name.toString (← mod.transImports.fetch)
    pure (imps.any (promoted.contains ·.name))
  let recompute := fun onMemo =>
    promotedImportInfo? promoted mod.name presetup.isModule presetup.directImports onMemo
  let hits ← IO.mkRef (0 : Nat)
  let onMemo name := if view.summaries.contains name then hits.modify (· + 1) else pure ()
  let (info?, summaries) ← if importPromoted then (recompute onMemo).run view.summaries
    else pure (none, view.summaries)
  let libTrace? ← mod.promotedLibTrace? presetup
  let trace ← mod.remixPromotedTrace presetup s info? libTrace?
  if env.verifyRetrace then
    let (expected?, fresh) ← if importPromoted then (recompute (fun _ => pure ())).run {} else pure (none, {})
    let expected ← mod.remixPromotedTrace presetup s expected? libTrace?
    unless sameRetrace trace expected do
      (error s!"retrace oracle: {mod.name} MISMATCH" : JobM Unit)
    for (name, cached) in view.summaries do
      if let some expected := fresh.find? name then
        unless sameExportSummary cached expected do
          (error s!"retrace oracle: {mod.name} MISMATCH in {name}" : JobM Unit)
    logVerbose s!"retrace oracle: {mod.name} OK"
    if (← hits.get) > 0 then logVerbose "retrace memo: hit"
  let beforePublish ← if env.traceRetrace then IO.threadCpuNanosNow else pure 0
  let (kept, retained) ← publication.atomically (m := BaseIO) do
    let mut current ← get
    let mut kept := 0
    -- A summary may depend on a module whose files this snapshot did not yet see promoted.
    if current.generation == view.generation then
      for (name, summary) in summaries do
        let charge := 4096 + 16 * name.toString.utf8ByteSize
        unless current.summaries.contains name || current.retained + charge > 64 * 1024 * 1024 do
          current := {current with
            summaries := current.summaries.insert name summary
            retained := current.retained + charge
          }
          kept := kept + 1
      set current
    return (kept, current.retained)
  if env.traceRetrace then
    let stop ← IO.threadCpuNanosNow
    logVerbose s!"retrace memo: {mod.name} hits={← hits.get} kept={kept} retained={retained} \
      cpu_ns={stop - start} publish_ns={stop - beforePublish}"
  return trace

/-- `Module.retraceInputs`, or the module's trace with the timeout rule when it cannot be computed: the action has
run, and a trace that keeps the hash from before the promotion costs one more build of the module. A verbose line says
so. -/
def Module.retrace (mod : Module) (presetup : ModulePreSetup) (s : RemoteSession) : JobM BuildTrace := do
  match ← mod.retraceInputs presetup s with
  | .ok trace => return trace
  | .error why =>
    logVerbose s!"{mod.name}: its trace keeps the hash from before the promotion of its inputs: {why}"
    return s.mixTimeout presetup.trace

end RemoteExec


/--
The outputs the saved trace describes (`descrs`) that are not in the build directory with the bytes recorded for
them, hashed as the cache hashes a module output (`computeBinFileHash`), each with the description recorded for it
(`none` if `descrs` describes no such output). Empty if every output matches.
-/
def Module.outputMismatches (mod : Module) (isModule postponesCompile : Bool) (descrs : ModuleOutputDescrs) :
    JobM (Array (FilePath × Option ArtifactDescr)) := do
  let required : Array (Bool × FilePath × Option ArtifactDescr) := #[
    (true, mod.oleanFile, some descrs.olean),
    (isModule, mod.oleanServerFile, descrs.oleanServer?),
    (isModule, mod.oleanPrivateFile, descrs.oleanPrivate?),
    (isModule && !postponesCompile, mod.irSigFile, descrs.irSig?),
    (isModule && !postponesCompile, mod.irFile, descrs.ir?),
    (true, mod.ileanFile, some descrs.ilean),
    (!(isModule && postponesCompile), mod.cFile, descrs.c?),
    (Lean.Internal.hasLLVMBackend (), mod.bcFile, descrs.bc?)]
  let mut mismatches := #[]
  for (c, file, descr?) in required do
    unless c do continue
    match descr? with
    | none => mismatches := mismatches.push (file, none)
    | some descr =>
      match (← (computeBinFileHash file).toBaseIO) with
      | .ok hash => unless hash == descr.hash do mismatches := mismatches.push (file, some descr)
      | .error _ => mismatches := mismatches.push (file, some descr)
  return mismatches

/--
Keeps outputs that still match the saved trace and whose held usage entry has not been retired.
With `cacheWith? = some useLocalFile`, checks their bytes while saving them to the cache. The archive's commit must
count for the saved trace's input. Otherwise checks the build directory's bytes directly.
-/
def Module.keepOutputs? (mod : Module) (isModule postponesCompile : Bool) (saved : SavedTrace)
    (cacheWith? : Option Bool) : JobM (Option ModuleOutputArtifacts) := do
  let .ok data := saved | return none
  let some descrs := saved.moduleOutputDescrs? | return none
  if ← heldEntryRetired descrs.heldEntry? then return none
  match cacheWith? with
  | some useLocalFile => mod.recacheOutputArtifacts? isModule useLocalFile postponesCompile descrs data.depHash
  | none =>
    unless (← mod.outputMismatches isModule postponesCompile descrs).isEmpty do return none
    let arts ← mod.computeArtifacts isModule postponesCompile
    return some {arts with
      contribSha256? := descrs.contribSha256?
      qtraceSha256? := descrs.qtraceSha256?
      qtrace? := if descrs.qtraceSha256?.isSome then arts.qtrace? else none
      heldEntry? := descrs.heldEntry?
    }

/--
An error reading or installing the question trace is local. Return it separately from
errors that show the archive's question trace is invalid.
-/
def Module.restoreArchivedQTrace (self : Module) (savedTrace : SavedTrace) : JobM (Except IO.Error Unit) := do
  let descrs? := savedTrace.moduleOutputDescrs?
  let expected? := descrs?.bind (·.qtraceSha256?) >>= Sha256.ofHex?
  let store := (← getBuildContext).usage.store
  match ← self.qtraceFile.symlinkMetadata.toBaseIO with
  | .error (.noFileOrDirectory ..) =>
    if (descrs?.bind (·.qtrace?)).isSome then
      error s!"{self.qtraceFile}: the archive is missing its question trace"
    -- An older archive can use the same verified blob if the destination already holds it.
    if let some expected := expected? then
      if (← store.readBlob expected) matches .ok _ then
        return ← (store.restore expected self.qtraceFile).toBaseIO
    return .ok ()
  | .error e => return .error e
  | .ok {type := .file, ..} =>
    let some expected := expected?
      | error s!"{self.traceFile}: no valid SHA-256 for the archived question trace"
    let bytes ← match ← (IO.FS.readBinFile self.qtraceFile).toBaseIO with
      | .ok bytes => pure bytes
      | .error e => return .error e
    unless sha256Bytes bytes == expected do
      error s!"{self.qtraceFile}: the archived question trace does not match SHA-256 {expected}"
    unless (← localRuntimeDigest).isSome do return .ok ()
    return (← (store.putBytes bytes).toBaseIO).map (fun _ => ())
  | .ok _ => error s!"{self.qtraceFile}: the archived question trace is not a regular file"

/--
Unpacks `ltar`, installs its verified question trace, then writes `commit` into the build trace.
A cache mapping supplies `.restored`. A local archive supplies the commit from its sidecar (`Module.ltarCommit?`).
In service mode, a checked shared-cache restore gets `fromRemoteCache`, and another archive gets `fromArchive`.
-/
def Module.unpackLtar (self : Module) (ltar : FilePath) (inputHash : Hash) (commit : TraceCommit)
    (fromRemoteCache := false) : JobM (Except IO.Error Unit) := do
  -- Archive has no `depHash` (packed with `-s`); supply it via `-j -` JSON stdin.
  let input := Json.arr #[Json.mkObj [
    ("file", toJson ltar.toString),
    ("hash", toJson inputHash.hex)
  ]]
  let args := #[
    "-C", self.leanLibDir.toString,
    "-C", self.irDir.toString,
    "-x", "-j", "-"
  ]
  withBuildSlot <| proc (quiet := true) (input? := input.compress) (lend := true)
    {cmd := (← getLeantar).toString, args}
  -- Read the archive's metadata before adding the commit. The ordinary trace reader requires one that counts.
  let contents ← IO.FS.readFile self.traceFile
  let .ok trace@(.obj fields) := Json.parse contents
    | error s!"{self.traceFile}: invalid archived build trace"
  let .ok data := BuildMetadata.fromJson? trace
    | error s!"{self.traceFile}: invalid archived build metadata"
  if let .error e ← self.restoreArchivedQTrace (.ok data) then return .error e
  recordTraceWrite self.traceFile
  let serviceMode := (← getLakeEnv).remoteExec?.isSome
  let fields := fields.erase "fromRemoteCache"
  let fields := if serviceMode && fromRemoteCache then fields.erase "fromArchive" else fields
  -- Keep leantar's trace shape for readers that use the absence of `inputs` and `synthetic`.
  let trace := (Json.obj fields).setObjVal! "commit" commit.toJson
  let trace := if serviceMode then
      trace.setObjVal! (if fromRemoteCache then "fromRemoteCache" else "fromArchive") true
    else trace
  return (← (writeFileAtomic self.traceFile trace.pretty).toBaseIO).map (fun _ => ())

/--
The cached archives that this process could not unpack, as `<cache scope>/<input hash>`: a build
that met one compiles the module and does not restore that input's archive again (see
`Module.rejectArchive`).
-/
builtin_initialize rejectedArchives : Std.Mutex (Std.HashSet String) ← Std.Mutex.new {}

/-- The key of `mod`'s input `inputHash` in `rejectedArchives`. -/
def Module.archiveKey (mod : Module) (inputHash : Hash) : String :=
  s!"{mod.pkg.cacheScope}/{inputHash}"

/--
Whether this process has removed the witnesses (see `Module.rejectArchive`) that killed builds
left in the cache's quarantine directory (see `reapWitnesses`).
-/
builtin_initialize witnessesReaped : IO.Ref Bool ← IO.mkRef false

/-- The day of the Unix epoch of `secs` seconds, which a witness's name holds. -/
def witnessDay (secs : Int) : Int := secs / (24 * 60 * 60)

/--
Removes, once per process, the witnesses in `cache`'s quarantine directory that were made before
yesterday: a build removes each witness it makes after the unpack, so these are the ones of
builds killed during an unpack. Each would keep its archive's bytes on disk after the cache
removed the archive. A witness's name holds the day it was made (`witness.<day>.…`, see
`witnessDay`), as its modification time is the archive's (it is a hard link). No unpack takes a
day, so a witness in use is never removed.
-/
def reapWitnesses (cache : Cache) : BaseIO Unit := do
  if ← witnessesReaped.modifyGet (fun done => (done, true)) then
    return
  let .ok entries ← cache.quarantineDir.readDir.toBaseIO
    | return
  let .ok now ← wallClockSecs.toBaseIO
    | return
  let today := s!"witness.{witnessDay now}."
  let yesterday := s!"witness.{witnessDay now - 1}."
  for entry in entries do
    let name := entry.fileName
    if name.startsWith "witness." && !name.startsWith today && !name.startsWith yesterday then
      discard <| (IO.FS.removeFile entry.path).toBaseIO

/-- Keeps local installation failures separate so the caller can retry the verified archive. -/
def Module.tryUnpackLtar (mod : Module) (ltar : FilePath) (inputHash : Hash) (commit : TraceCommit)
    (fromRemoteCache := false) : JobM (Except Log (Except IO.Error Unit)) := do
  try
    return .ok (← mod.unpackLtar ltar inputHash commit fromRemoteCache)
  catch e =>
    return .error (← takeLogFrom e)

/--
Handles a cached archive of `mod`'s input that did not unpack (`log` is the failure), though its
digests matched: the build treats it as a cache miss and compiles. It removes what the unpack left
(the outputs and the trace), takes the archive out of the cache, records the failure in the read
status (see `RemoteReadStatus`) at verbose level, and does not restore this input's archive again
in this process.

As the push does with an entry it found wrong (see `Lake.quarantineUnlessReplaced`), it takes the
archive away from its name only by renaming it into the cache's quarantine directory, which
captures exactly the file that is there, and then checks that it took the file that did not
unpack: `witness?` is a hard link to that file, made before the unpack, and
`System.FilePath.isSameFile` compares the device and inode, so a file that another process
installed in the meantime differs however it was written (a size and a modification time cannot
tell a same-size replacement written within one kernel tick from the original). Such a file goes
back to its name, so this build removes only the bytes it tested. Without a witness (a cache
this package does not write, or the link failed) the archive stays where it is: this build could
not tell it from a replacement, and this process does not restore it again. The archive is also
left where it is when it is not in this cache's artifacts.
-/
def Module.rejectArchive
  (mod : Module) (inputHash : Hash) (ltar : FilePath) (witness? : Option FilePath)
  (log : Log)
: JobM Unit := do
  rejectedArchives.atomically (modify (·.insert (mod.archiveKey inputHash)))
  discard <| mod.clearOutputArtifacts.toBaseIO
  discard <| (removeFileIfExists mod.traceFile).toBaseIO
  let cache ← getLakeCache
  let moved ←
    if !ltar.toString.startsWith (cache.artifactDir.toString ++ "/") then
      pure "it is not in the cache"
    else if let some witness := witness? then
      let take : IO String := do
        IO.FS.createDirAll cache.quarantineDir
        let name := ltar.fileName.getD "archive.ltar"
        let captured ← uniqueTmpPath (cache.quarantineDir / name)
        try
          IO.FS.rename ltar captured
        catch
          | .noFileOrDirectory .. => return "another process moved it away first"
          | e => throw e
        let tested ← (· matches .ok true) <$> (captured.isSameFile witness).toBaseIO
        unless tested do
          -- Another process installed an archive after the unpack failed: it is not this
          -- build's to remove
          discard <| (IO.FS.rename captured ltar).toBaseIO
          return "another process replaced it, which this build kept"
        match (← (cache.quarantine captured name).toBaseIO) with
        | .ok (some dest) => return s!"moved it to: {dest}"
        | .ok none => return s!"moved it to: {captured}"
        | .error e => return s!"moved it to: {captured} ({e})"
      match (← take.toBaseIO) with
      | .ok msg => pure msg
      | .error e => pure s!"could not move it into quarantine: {e}"
    else
      pure "left where it is: this build has no link to tell it from a replacement"
  let why := log.entries.foldl (init := "") fun msg entry =>
    if msg.isEmpty then entry.message else s!"{msg}\n- {entry.message}"
  let msg := s!"{mod.name}: the cached archive {ltar} did not unpack ({moved}); \
    compiling the module instead:\n{why}"
  let status := (← getBuildContext).remoteReadStatus
  liftM (m := BaseIO) <| status.modify (·.add msg)
  -- A cache failure, not a build failure: verbose, so `--wfail` builds still compile
  logVerbose msg

def Module.recBuildLtar (self : Module) : FetchM (Job FilePath) := do
  withRegisterJob s!"{self.name}:ltar" <| withCurrPackage self.pkg do
  (← self.irArts.fetch).mapM fun arts => do
    -- A promotion replaced the outputs that the module's job made
    let promoted ← (← moduleBuildState).publication.atomically (m := BaseIO) (return (← get).promoted)
    let arts := (promoted.find? self.name).getD arts
    self.checkArchivable arts
    let art ← arts.ltar?.getDM do
      if (← getNoBuild) then
        modify ({· with wantsRebuild := true})
        error "archive does not exist and needs to be built"
      else
        updateAction .build
        self.packLtar arts (fun a exts => self.fetchOutputs exts (some a))
    newTrace s!"{self.name.toString}:ltar"
    addTrace art.trace
    return art.path

/-- The `ModuleFacetConfig` for the builtin `ltarFacet`. -/
public def Module.ltarFacetConfig : ModuleFacetConfig ltarFacet :=
  mkFacetJobConfig recBuildLtar

/--
The directory of the package's compiles in progress (`Module.buildLean`): each compile's own directory, and each
module's publication lock (`Module.lockPublication`).
-/
def Package.stageDir (pkg : Package) : FilePath :=
  pkg.buildDir / "stage"

/--
Takes the module's publication lock, an exclusive `flock` of `<stage dir>/<module>.lock`, and returns its handle; the
kernel releases it when the process dies. A compile holds it while it puts its outputs, records and trace in the
build directory (`Module.buildLean`; on the build service `Module.buildRemote`, `Module.promote` and
`Module.restorePromoted?`), so that two builds that share the package's build directory (workspaces that
require one path package) publish one compile after the other, never parts of two. The wait runs on a dedicated
task, as an input lock's does (`Lake.InputLock`).
-/
def Module.lockPublication (mod : Module) : IO IO.FS.Handle := do
  let file := mod.pkg.stageDir / s!"{mod.name}.lock"
  createParentDirs file
  let h ← IO.FS.Handle.mk file .append
  unless (← h.tryLock) do
    IO.ofExcept <| ← IO.wait <| ← IO.asTask (prio := .dedicated) h.lock
  return h

/--
Runs `act` while holding the module's publication lock (`Module.lockPublication`). `act` must not compile the module
(`Module.buildLean` takes the lock itself, from another handle, which waits for this one).
-/
def Module.withPublicationLock (mod : Module) (act : JobM α) : JobM α := do
  let h ← mod.lockPublication
  try act finally discard <| h.unlock.toBaseIO

/--
Runs `act` while holding the module's publication lock (`Module.lockPublication`), as `Module.withPublicationLock`
does, but hands `act` the action that releases the lock, for it to release once the trace is written; the lock is
released when `act` ends if it was not before.
-/
def Module.withPublicationLockUntil (mod : Module) (act : BaseIO Unit → JobM α) : JobM α := do
  let lock ← IO.mkRef (some (← mod.lockPublication))
  let release : BaseIO Unit := do if let some h ← lock.swap none then discard <| h.unlock.toBaseIO
  try act release finally release

/-- The file in a compile's own directory whose `flock` the compile holds while it runs (`Module.buildLean`). -/
def stageLockName : String := ".lock"

/--
Whether `file` names a compile directory of the module named `name` (`Module.newStage`): `name` followed by the suffix
of `uniqueTmpPath`, `.<pid>.<n>.<random>.tmp`, and nothing else. A directory of a module whose name extends `name`
(`<name>.<more>.<pid>.<n>.<random>.tmp`) is not one.
-/
def isStageOf (name file : String) : Bool :=
  let pre := name.splitOn "."
  let parts := file.splitOn "."
  parts.length == pre.length + 4 && parts.take pre.length == pre &&
    match parts.drop pre.length with
    | [pid, n, r, "tmp"] =>
      let digits (s : String) := !s.isEmpty && s.all Char.isDigit
      digits pid && digits n && !r.isEmpty && r.all fun c => c.isDigit || ('a' ≤ c && c ≤ 'f')
    | _ => false

/--
Removes the module's compile directories (`Module.newStage`, `isStageOf`) other than `own` that no compile holds any
more: those whose lock (`stageLockName`) this process can take, since a compile holds it until it ends, and the kernel
releases it when the compile's process dies (a crash, a kill). The lock file is opened, never created: a directory with
none belongs to a compile between creating the directory and its lock, or to one that died there, and goes only if it is
empty, which the compile then sees (`Module.newStage`). A directory of a compile still running in another process stays.
Called under the module's publication lock (`Module.lockPublication`).
-/
def Module.removeStaleStages (mod : Module) (own : FilePath) : IO Unit := do
  let .ok entries ← mod.pkg.stageDir.readDir.toBaseIO | return
  let name := mod.name.toString
  for e in entries do
    unless isStageOf name e.fileName && e.path != own do continue
    unless (← e.path.isDir) do continue
    match ← (IO.FS.Handle.mk (e.path / stageLockName) .read).toBaseIO with
    | .ok h =>
      if (← h.tryLock.toBaseIO) matches .ok true then
        discard <| (removeDirAllIfExists e.path).toBaseIO
        discard <| h.unlock.toBaseIO
    | .error (.noFileOrDirectory ..) => discard <| (IO.FS.removeDir e.path).toBaseIO
    | .error _ => pure ()

/--
Makes the compile directory of a compile of the module, `<stage dir>/<module>.<pid>.<n>.<random>.tmp`
(`uniqueTmpPath`), new and empty, and takes the lock in it (`stageLockName`) that the compile holds until it ends.
Returns the directory, its device and inode, and the lock's handle. A sweep of another compile of the module
(`Module.removeStaleStages`) may take a directory before its compile locks it: a directory removed before its lock file
exists, or found after the lock is taken to be gone or another directory than the one made, is left, and another is
made.
-/
def Module.newStage (mod : Module) : IO (FilePath × (String × String) × IO.FS.Handle) := do
  IO.FS.createDirAll mod.pkg.stageDir
  for _ in [0:8] do
    let stage ← uniqueTmpPath (mod.pkg.stageDir / mod.name.toString)
    IO.FS.createDir stage
    let .ok made ← stage.metadata.toBaseIO | continue
    match ← (IO.FS.Handle.mk (stage / stageLockName) .append).toBaseIO with
    | .error (.noFileOrDirectory ..) => continue
    | .error e => throw e
    | .ok h =>
      unless (← h.tryLock) do IO.ofExcept <| ← IO.wait <| ← IO.asTask (prio := .dedicated) h.lock
      if let .ok now ← stage.metadata.toBaseIO then
        if now.device == made.device && now.inode == made.inode then
          return (stage, (toString made.device, toString made.inode), h)
      discard <| h.unlock.toBaseIO
  throw <| IO.userError s!"{mod.name}: other builds removed each new directory of its compile under {mod.pkg.stageDir}"

/--
Puts the file `staged` of a compile's own directory at `final`, by a rename, or else (e.g., the two are on different
file systems) by a copy into a new temporary file beside `final`, created exclusively, renamed over it
(`writeBinFileReplacing`), which then removes `staged`. Either way `final` gets a new inode and never a part: `final` can
be a hard link to a Lake cache entry that other modules' outputs share (`Cache.insertEntry`), or a file an importer has
mapped, which a write in place would change, and a removal before the write would leave without a file meanwhile.
-/
def publishFile (staged final : FilePath) : IO Unit := do
  createParentDirs final
  match (← (IO.FS.rename staged final).toBaseIO) with
  | .ok _ => pure ()
  | .error _ =>
    writeBinFileReplacing final (← IO.FS.readBinFile staged)
    removeFileIfExists staged

/-! ## The decision (`Lake.Usage`)

A module whose Lake trace is stale goes to the decision (`Lake.Usage.decide`) before it compiles: the decision keeps an
earlier compile's outputs from the store when every question that compile asked of its inputs still gets the same
answer. Every compile writes its question trace and contribution record (`--qtrace`, `--qcontrib`), and a compile whose
read record is known and whose self-check holds gets an entry in the store, which the build writes at its next
checkpoint whose check of the toolchain against the build's start pin passes (`commitCheckpoint`).
-/

/--
The toolchain's admission for this build (PC14 r11): the one admission the build took when it started
(`UsageContext.start`, `Lean.Toolchain.admitPinned`, which verifies the toolchain first where no verification is newer
than its manifest, into the build's fallback directory when the toolchain's own is not writable, then reads the
manifest once under it), as the `Admission` that every decision (`Module.usageDecision`) and self-check
(`Module.recordEntry`) of the build takes (`Lake.Usage.Admission.ofStart`), or the first file whose stamp or bytes
differ, with why. A toolchain without `compilerDigest` has no admission: its manifest is missing.
-/
def usageAdmitted : JobM (Except (FilePath × String) Lake.Usage.Admission) := do
  return admitBuildToolchain (← getBuildContext) (← getLeanSysroot)

/-- Whether the build's toolchain is admitted (`usageAdmitted`): `none` when it is, else the first file that differs,
with why; every reuse route asks it before it reuses anything. -/
def usageAdmission : JobM (Option (FilePath × String)) := do
  match ← usageAdmitted with
  | .ok _ => return none
  | .error e => return some e

/--
The saved trace of `mod`, `saved`, as the build's reuse routes may take it (C4): none when the toolchain is not
admitted (`usageAdmission`), so that nothing replays; none when the question trace stored beside its outputs has no
`searchFree` (`Module.savedTraceRefusal?`): its compile may have loaded an import through the search path, so its
outputs are reused by no route; none when a keep wrote it (`SavedTrace.usageKeep?`) under a store, a generation or a
control state other than the ones this build read (`usageKeepCurrent`), so that the module goes to the decision again.
-/
def usableTrace (mod : Module) (saved : SavedTrace) : JobM SavedTrace := do
  if (← usageAdmission).isSome then return .missing
  let name? := saved.moduleOutputDescrs?.bind (·.heldEntry?)
  unless ← heldKeepUsable name? saved.usageKeep? saved.remote? do return .missing
  if saved matches .ok _ then
    if let some why ← mod.savedTraceRefusal? then
      logVerbose s!"{mod.name}: its outputs are not reused by their saved trace: {why}"
      return .missing
  return if ← usageKeepCurrent saved.usageKeep? then saved else .missing

/--
The `lean` flags of a compile of `mod` (`Module.buildLean`, `compileLeanModule`) as its compile identity holds them
(`Lake.Usage.normalizeFlags`): the module's arguments, the record flags, the source (`srcArg`) and each output's flag.
The identity takes each path a flag names as its kind, so the paths here are the kinds' names.
-/
def Module.compileFlags (mod : Module) (presetup : ModulePreSetup) (srcArg : String) : Array String :=
  let args := mod.weakLeanArgs ++ mod.leanArgs ++ #["--reads=reads.json", "--qtrace=qtrace", "--qcontrib=qcontrib",
    "--qtimes=qtimes", srcArg, "-o", "olean", "-i", "ilean"]
  let args := if presetup.isModule && presetup.postponeCompile then args else args ++ #["-c", "c"]
  let args := if Lean.Internal.hasLLVMBackend () then args ++ #["-b", "bc"] else args
  args ++ #["--setup", "setup.json", "--json"]

/--
The COMPILE.json of the compile of `mod` that `lake build` runs (`Module.buildLean`) with the setup `setup`: its source
as `lean` is handed it and the source's bytes, its header's imports verbatim, its flags and environment, the plugins
(each with the initializer `Lean.loadPlugin` runs) and shared libraries of the setup by digest in load order, the
toolchain `tc`, and the SHA-256 of each `.qcontrib` in its closure (C3 `contrib_digests`): a workspace module's as the
job that made or kept that module recorded it (`UsageContext.contribs`), a toolchain module's as the toolchain's
manifest lists it (its exact projection). A toolchain module whose entry names no record (a toolchain built without
them) has none, and the decision keeps nothing over it (`Lake.Usage.contribSource`). Fails when the manifest cannot be
read or lists no record that an entry names. Its runtime is this machine's (`tc`), or for a compile on the build
service the runtime the build pinned for its compiles there (`pin?`, `ServiceRuntimePin`), which the compile requires,
with the
SHA-256 of the launcher that every such compile runs through (`CompileSpec.launcher?`).
-/
def Module.compileSpec (mod : Module) (presetup : ModulePreSetup) (setup : ModuleSetup) (tc : UsageToolchain)
    (digestInputs : Array (FilePath × String × RemoteExec.RecordOutput) := #[])
    (pin? : Option ServiceRuntimePin := none) :
    JobM (Except String Lake.Usage.CompileSpec) := do
  let ctx ← getBuildContext
  let memo := ctx.usage.store.memo
  let sourceName := (mod.sourceName presetup.srcFile).toString
  let sha256 ← memo.sha256File presetup.srcFile
  let size := (← presetup.srcFile.metadata).byteSize.toNat
  let libDigest (path : FilePath) : IO Sha256 := do
    if let some (_, _, out) := digestInputs.find? (·.1 == path) then
      let some sha := Sha256.ofHex? out.digest.hash
        | throw <| IO.userError s!"{mod.name}: invalid digest for {path}"
      return sha
    memo.sha256File path
  let loaded : IO (Array Lake.Usage.PluginFile × Array Lake.Usage.LoadedFile) := do
    let plugins ← setup.plugins.mapM fun p => do
      return ({path := p.path, initFn? := p.initFn?, sha256 := ← libDigest p.path} : Lake.Usage.PluginFile)
    let dynlibs ← setup.dynlibs.mapM fun p => do
      return ({path := p, sha256 := ← libDigest p} : Lake.Usage.LoadedFile)
    return (plugins, dynlibs)
  let (plugins, dynlibs) ← match ← loaded.toBaseIO with
    | .ok loaded => pure loaded
    | .error e => return .error e.toString
  let contribs ← (ctx.usage.contribs.atomically get : BaseIO _)
  let mut contribDigests := setup.importArts.foldl (init := {}) fun m n a =>
    match a.origin? != some .toolchain, contribs.find? n with
    | true, some d => m.insert n d
    | _, _ => m
  let toolchainMods := setup.importArts.foldl (init := #[]) fun acc n a =>
    if a.origin? == some .toolchain && a.contrib?.isSome then acc.push n else acc
  unless toolchainMods.isEmpty do
    let exact? ← match ← usageAdmitted with
      | .ok admitted => pure admitted.exact?
      | .error _ =>
        match ← memo.toolchainExact tc.root with
        | .ok exact? => pure exact?
        | .error e => return .error s!"the toolchain's manifest: {e}"
    for n in toolchainMods do
      let some d := exact? (Lake.Usage.toolchainRel n "qcontrib") >>= Sha256.ofHex?
        | return .error s!"the toolchain's manifest lists no record of {n}"
      contribDigests := contribDigests.insert n d
  let leanPath ← getLeanPath
  let env := (← compileEnv) ++ #[("LEAN_PATH", leanPath.toString), ("PATH", leanCompilePath (← getLean))]
  let imports := presetup.directImports.map (·.toImport)
  return .ok {
    module := mod.name, sourcePath := handedName (← IO.currentDir) presetup.srcFile, sourceName
    source := {sha256, size}, isModule := presetup.isModule
    isPrelude := !(imports[0]? == some {module := `Init} && imports[1]? == some {module := `Init, isMeta := true})
    precompile := mod.shouldPrecompile, imports, setup, leanPath := leanPath.toArray
    leanFlags := mod.compileFlags presetup sourceName
    env := env.qsort (·.1 < ·.1)
    plugins, dynlibs
    compilerDigest := tc.compilerDigest, coreContribDigest := tc.coreContribDigest, toolchainGithash := tc.githash
    toolchainDigest := tc.compilerDigest.hex
    release := Lean.versionStringCore, toolchainRoot := tc.root
    runtimeDigest := (pin?.map (·.runtime)) <|> tc.runtimeDigest
    launcher? := pin?.map (·.launcher.sha256)
    platform := System.Platform.target, contribDigests
  }

/-- Appends a decision record to the build's sink (`LAKE_USAGE_DECISIONS`), if it has one. -/
def appendDecision (record : Lake.Usage.DecisionRecord) : JobM Unit := do
  let some sink := (← getBuildContext).decisionSink? | return
  let line := record.line
  if let .error e ← (sink.handle.atomically do (← get).putStrLn line; (← get).flush : IO Unit).toBaseIO then
    logWarning s!"LAKE_USAGE_DECISIONS: could not append the decision of {record.module}: {e}"

/--
The COMPILE.json of a compile of `mod` (`Module.compileSpec`, with the runtime `pin?` of a compile on the build
service), or why the build can make none: its toolchain has no compiler digest (`usageToolchain`), or its manifest binds
no record of a toolchain module of the setup. A compile with none writes no records.
-/
def Module.usageSpec (mod : Module) (presetup : ModulePreSetup) (setup : ModuleSetup)
    (digestInputs : Array (FilePath × String × RemoteExec.RecordOutput) := #[])
    (pin? : Option ServiceRuntimePin := none) :
    JobM (Except String Lake.Usage.CompileSpec) := do
  match ← usageToolchain with
  | .ok tc => mod.compileSpec presetup setup tc digestInputs pin?
  | .error e => return .error e

/-- Where a part of an entry's outputs (`Lake.Usage.outputParts`) goes in the module's build directory. -/
public def Module.outputPartFile? (mod : Module) : String → Option FilePath
  | "olean" => some mod.oleanFile
  | "olean.server" => some mod.oleanServerFile
  | "olean.private" => some mod.oleanPrivateFile
  | "ilean" => some mod.ileanFile
  | "ir.sig" => some mod.irSigFile
  | "ir" => some mod.irFile
  | "c" => some mod.cFile
  | "bc" => some mod.bcFile
  | _ => none

def serviceEntryFile (store : Lake.Usage.Store) (name : Lake.Usage.EntryName) : FilePath :=
  store.root / "service" / name.hex

def retiredHeldEntryReason (name : Sha256) : Lake.Usage.Reason :=
  {rule := .heldRecords, detail := s!"the service outputs of usage entry {name.hex} were lost"}

def Module.heldStoreEntry? (mod : Module) (store : Lake.Usage.Store) (name : Lake.Usage.EntryName)
    (entry : Lake.Usage.Entry) (presetup : ModulePreSetup) :
    JobM (Except Lake.Usage.Reason (Option (RemoteExec.Record × Std.TreeMap String Hash))) := do
  let required := mod.requiredOutputFiles presetup.isModule presetup.postponeCompile
  let sidecar := serviceEntryFile store name
  let refuse {α : Type} (detail : String) : Except Lake.Usage.Reason α :=
    .error {rule := .heldRecords, detail := s!"usage entry {name.hex}: {detail}"}
  let allLocal ← required.allM fun (ext, _) => do
    let some digest := entry.output? ext | return false
    (store.casPath digest).pathExists
  if allLocal || !(← sidecar.pathExists) then return .ok none
  let some s ← remoteSession? | return refuse "its outputs are held by the build service"
  unless s.cfg.lazy do return refuse "its outputs have no local usage-store blobs"
  let .ok text ← (IO.FS.readFile sidecar).toBaseIO | return refuse "its service record could not be read"
  let .ok json := Json.parse text | return refuse "its service record could not be decoded"
  let .ok record := json.getObjValAs? RemoteExec.Record "record" | return refuse "it has no service record"
  let .ok descrs := json.getObjValAs? ModuleOutputDescrs "outputs" | return refuse "it has no output descriptors"
  if record.action.isEmpty || (← mod.recordRejected (some record)) then
    return refuse "its service record is invalid"
  let mut held : Std.TreeMap String Hash := {}
  let mut files := #[]
  let mut expected := #[]
  for (ext, file) in required do
    let some digest := entry.output? ext | return refuse s!"it names no .{ext} digest"
    let some out := record.outputs.get? ext | return refuse s!"its service record names no .{ext} output"
    let some descr := descrs.find? ext | return refuse s!"it has no .{ext} output descriptor"
    let some (rel, _, _) := mod.remoteOutputFiles.find? (·.2.1 == ext)
      | return refuse s!"it has no service path for .{ext}"
    unless out.digest.hash == digest.hex && descr.ext == ext do
      return refuse s!"its .{ext} output does not match the entry"
    held := held.insert ext descr.hash
    files := files.push (rel, file, out)
    expected := expected.push descr.hash
  match ← hashHeldFiles s mod.name.toString files (skipCacheLookup := true) (rerunLost := false) with
  | .ok (some hashes) =>
    if hashes == expected then return .ok (some (record, held))
    return refuse "its worker output hashes do not match the recorded hashes"
  | .ok none => return refuse "the build service could not verify its held outputs"
  | .error (.failed detail) | .error (.unavailable _ detail) | .error (.runtime detail) => return refuse detail

/--
Keeps the outputs of the entry `name` (`Lake.Usage.Verdict.keep`). A service-only entry needs a fresh worker check
before it replaces the module's outputs. Under the publication lock, the local blobs and read records are restored,
the log is replayed, and the trace records `keep`, the store identity and control generation the keep was made under
(`usageKeep`), and any held entry. Source changes fail the build as they do for a compile
(`Module.checkSourceUnchanged`).
With the outputs, it returns each part file the entry lists and its SHA-256, which a mapping is checked against
(`Module.publishKept`).
-/
def Module.keepFromStore (mod : Module) (presetup : ModulePreSetup) (depTrace : BuildTrace)
    (name : Lake.Usage.EntryName) (keep : UsageKeep) :
    JobM (Except Lake.Usage.Reason (ModuleOutputArtifacts × Array (FilePath × Lake.Sha256))) := do
  let store := (← getBuildContext).usage.store
  let refuse {α : Type} (detail : String) : Except Lake.Usage.Reason α :=
    .error {rule := .storeUnreadable, detail := s!"usage entry {name.hex}: {detail}"}
  if ← heldEntryRetired (some name) then return .error (retiredHeldEntryReason name)
  let entry ← match ← store.readEntry name with
    | .ok e => pure e
    | .error _ => return refuse "could not be read again"
  -- the trace stored with the entry vouches that its compile loaded nothing through the search path (C2)
  if let some why ← mod.storedTraceRefusal? (some entry.trace.hex) then
    return refuse why
  let service? ← match ← mod.heldStoreEntry? store name entry presetup with
    | .ok service => pure service
    | .error reason => return .error reason
  unless (mod.requiredOutputFiles presetup.isModule presetup.postponeCompile).all
      (fun (ext, _) => (entry.output? ext).isSome) do
    return refuse "does not name every required module output"
  let parts := entry.outputs.filterMap fun (part, h?) =>
    match mod.outputPartFile? part, h? with
    | some file, some h => some (file, h)
    | _, _ => none
  let restored ← mod.withPublicationLock do
    if ← heldEntryRetired (some name) then return .error (retiredHeldEntryReason name)
    removeFileIfExists mod.traceFile
    mod.clearOutputArtifacts
    mod.clearOutputHashes
    let roots ← usageReadRoots
    let restore : IO (Lake.Log × ModuleReads) := do
      for (part, h?) in entry.outputs do
        if service?.any (·.2.contains part) then continue
        if let (some file, some h) := (mod.outputPartFile? part, h?) then store.restore h file
      store.restore entry.trace mod.qtraceFile
      store.restore entry.contrib mod.qcontribFile
      -- The module's read record holds the entry's checks, so that Lake's trace reuse makes them again
      -- (`ModuleReads.trace?`)
      let checks ← match entry.reads with
        | none => pure #[]
        | some h =>
          let bytes ← IO.ofExcept (← store.readBlob h)
          let some text := String.fromUTF8? bytes | throw <| IO.userError s!"reads blob {h} is not UTF-8"
          let checks ← IO.ofExcept (Json.parse text >>= ReadCheck.fromJsonSet?)
          pure (checks.map fun c => {c with path := (c.file roots).toString})
      let reads : ModuleReads := {checks}
      reads.save mod.readsFile
      let some h := entry.output? "log" | return ({}, reads)
      let bytes ← IO.ofExcept (← store.readBlob h)
      let some text := String.fromUTF8? bytes | throw <| IO.userError s!"log blob {h} is not UTF-8"
      if entry.writer == "buck" then
        -- A Buck entry's log is the stream `lean --json` printed: logged as a compile here logs that stream
        let (_, log) ← (logLeanOutput {exitCode := 0, stdout := text, stderr := ""}
          (mod.sourceName presetup.srcFile)).run? {}
        return (log.filter (·.level ≥ .info), reads)
      return (← IO.ofExcept (Json.parse text >>= fromJson? (α := Lake.Log)), reads)
    match ← restore.toBaseIO with
    | .ok (log, reads) =>
      mod.checkSourceUnchanged presetup
      let arts ← mod.computeArtifacts presetup.isModule presetup.postponeCompile
        (remote? := service?.map (·.1)) (held := (service?.map (·.2)).getD {})
      let arts := {arts with
        contribSha256? := some entry.contrib.hex
        qtraceSha256? := some entry.trace.hex
        heldEntry? := service?.map (fun _ => name)
      }
      updateAction .replay
      log.replay
      -- Saved as the next build computes the trace from the record restored here, as a compile's (`Module.buildLean`)
      let (trace, localHash) := if depTrace.hash == presetup.trace.hash then
          let kept := presetup.withReads reads none
          (kept.trace, kept.localTrace.hash)
        else (depTrace, presetup.localTrace.hash)
      writeBuildTrace mod.traceFile trace (toJson arts.descrs) log
        (localHash? := some localHash) (usageKeep? := some keep) (remote? := arts.remote?)
      return .ok (arts, parts)
    | .error e =>
      mod.clearOutputArtifacts
      mod.clearOutputHashes
      return refuse s!"could not be restored: {e}"
  return restored

/-- What the decision of a stale module gives (`Module.decideModule`). -/
inductive DecideOutcome where
  /-- The decision kept an entry, whose outputs are now the module's: kept under the store and control generation
  `keep`, with each part file the entry lists and its SHA-256 there (`Module.keepFromStore`). -/
  | kept (arts : ModuleOutputArtifacts) (keep : UsageKeep) (parts : Array (FilePath × Lake.Sha256))
  /-- The module compiles, with the COMPILE.json of its compile if the build could make one. -/
  | compile (spec? : Option Lake.Usage.CompileSpec)

/--
Publishes a keep's outputs by input hash, as a compile's are (C4, task 1.14): each part the entry lists is checked on
disk against the SHA-256 the entry gives it (`parts`); then the parts are saved to Lake's cache
(`Module.cacheOutputArtifacts`), and the outputs go to the write-back queue of the shared remote cache, if it is on, and
to the local cache mapping, both with the keep's store and control generation `keep`, which a build under another
store or generation takes as stale (`usageKeepCurrent`). A keep whose read record its input hash does not cover, one of
whose parts differs
from the entry's, or whose outputs Lake's cache cannot hold, publishes nothing and logs why. Gives the outputs as the
cache holds them, else `arts`.
-/
def Module.publishKept (mod : Module) (presetup : ModulePreSetup) (depTrace : BuildTrace)
    (arts : ModuleOutputArtifacts) (keep : UsageKeep) (parts : Array (FilePath × Lake.Sha256)) :
    JobM ModuleOutputArtifacts := do
  unless (← mod.pkg.isArtifactCacheWritable) do return arts
  unless (← ModuleReads.load mod.readsFile (fresh := false)).known do
    logVerbose s!"{mod.name}: kept; no cache mapping: its read record is not one its input hash covers"
    return arts
  if let some why ← mod.storedTraceRefusal? arts.qtraceSha256? then
    logVerbose s!"{mod.name}: kept; no cache mapping: {why}"
    return arts
  if let some record := arts.remote? then
    let cache ← getLakeCache
    let restore ← mod.pkg.restoreAllArtifacts
    let save (file : FilePath) (art? : Option Artifact) : JobM (Except String (Option Artifact)) := do
      let some art := art? | return .ok none
      return (← cache.saveArtifactIfMatches file (some art.hash) art.ext (useLocalFile := restore) (pin := .link)).map some
    let .ok reads? ← save mod.readsFile arts.reads? | return arts
    let .ok qcontrib? ← save mod.qcontribFile arts.qcontrib? | return arts
    let .ok qtrace? ← save mod.qtraceFile arts.qtrace? | return arts
    let cached := {arts with reads?, qcontrib?, qtrace?}
    unless cached.cacheSkipped do
      mod.publishMapping <|
        cache.writeOutputs mod.pkg.cacheScope depTrace.hash cached.descrs (log := (← readTraceFile mod.traceFile).log)
          (remote? := some record) (usageKeep? := some keep)
    return cached
  for (file, h) in parts do
    match ← (sha256File file).toBaseIO with
    | .ok now =>
      if now != h then
        logVerbose s!"{mod.name}: kept; no cache mapping: {file} has SHA-256 {now.hex}, not the store entry's {h.hex}"
        return arts
    | .error e =>
      logVerbose s!"{mod.name}: kept; no cache mapping: {file} could not be read: {e}"
      return arts
  let cached ← mod.cacheOutputArtifacts presetup.isModule (← mod.pkg.restoreAllArtifacts) presetup.postponeCompile
  let cached := {cached with
    contribSha256? := arts.contribSha256?, qtraceSha256? := arts.qtraceSha256?, ltar? := arts.ltar?}
  if cached.cacheSkipped then
    logVerbose s!"{mod.name}: kept; no cache mapping: Lake's cache cannot hold its outputs"
    return cached
  let current ← readTraceFile mod.traceFile
  queueCompiledOutputs none mod.pkg depTrace.hash mod.name.toString (some presetup.srcHash)
    (toJson {cached.descrs with ltar? := none}) current.log (usageKeep? := some keep)
    (publish := (← localRuntimeDigest).isSome)
  mod.publishMapping <|
    (← getLakeCache).writeOutputs mod.pkg.cacheScope depTrace.hash cached.descrs (log := current.log)
      (usageKeep? := some keep)
  return cached

/--
The decision of `mod` with the pre-setup `presetup` (`Lake.Usage.decide`), with its COMPILE.json when the build can make
one and its record: rule `binding` when the build can make no compile identity (`Module.usageSpec`), and
`toolchain-unverified` when the toolchain is not admitted: the decision takes the build's admission (`usageAdmitted`)
and refuses without it. For a module that goes to the build service, `pin?` is the runtime the build pinned for its
compiles there, so that a keep takes only an entry of that runtime. It writes nothing.
-/
def Module.usageDecision (mod : Module) (presetup : ModulePreSetup) (pin? : Option ServiceRuntimePin := none) :
    JobM (Option Lake.Usage.CompileSpec × Lake.Usage.Verdict × Lake.Usage.DecisionRecord) := do
  let refuse (spec? : Option Lake.Usage.CompileSpec) (reason : Lake.Usage.Reason) :=
    (spec?, Lake.Usage.Verdict.compile reason, ({
      module := mod.name, identity := spec?.map Lake.Usage.compileIdentity, verdict := some "compile"
      rule := some reason.rule} : Lake.Usage.DecisionRecord))
  let setup ← mkModuleSetup mod presetup
  let spec ← match ← mod.usageSpec presetup setup (pin? := pin?) with
    | .ok spec => pure spec
    | .error e => return refuse none {rule := .binding, detail := s!"no compile identity: {e}"}
  let (verdict, record) ← Lake.Usage.decide (← usageAdmitted) spec (← getBuildContext).usage.store
  if let .keep name := verdict then
    if ← heldEntryRetired (some name) then
      let reason := retiredHeldEntryReason name
      return (some spec, .compile reason, {record with verdict := some "compile", rule := some reason.rule, entry := none})
  return (some spec, verdict, record)

/--
The decision of a module whose Lake trace is stale (`Module.usageDecision`, with the service's pinned runtime `pin?`):
its record goes to `LAKE_USAGE_DECISIONS`, and `lake build -v` prints `Kept <M> (<N> questions hold)` or
`Compiling <M>: <reason>`. A selected entry must also restore its local blobs or verify its held outputs.
-/
def Module.decideModule (mod : Module) (presetup : ModulePreSetup) (depTrace : BuildTrace)
    (pin? : Option ServiceRuntimePin := none) : JobM DecideOutcome := do
  let (spec?, verdict, record) ← mod.usageDecision presetup pin?
  (← getBuildContext).usage.store.memo.decisions.modify (· + 1)
  match verdict with
  | .keep name =>
    -- a keep is stamped with the store identity and control generation it was made under (C4)
    match ← currentUsageKeep? with
    | none =>
      appendDecision {record with verdict := some "compile", rule := some .storeUnreadable, entry := none}
      logVerbose s!"Compiling {mod.name}: store-unreadable: ctl/cutoff names no store identity"
      return .compile spec?
    | some keep =>
      match ← mod.keepFromStore presetup depTrace name keep with
      | .ok (arts, parts) =>
        appendDecision record
        (← getBuildContext).usage.store.noteKept name
        logVerbose s!"Kept {mod.name} ({record.questions} questions hold)"
        return .kept arts keep parts
      | .error reason =>
        appendDecision {record with verdict := some "compile", rule := some reason.rule, entry := none}
        logVerbose s!"Compiling {mod.name}: {reason.render}"
        return .compile spec?
  | .compile reason =>
    appendDecision record
    logVerbose s!"Compiling {mod.name}: {reason.render}"
    return .compile spec?

/--
The decision `lake build` makes for `mod` now (`Module.usageDecision`), whatever its Lake trace says: the module's imports
are built first, as `lake build` builds them, and nothing of the module is written (`lake explain`).
-/
public def Module.explain (mod : Module) : FetchM (Job (Lake.Usage.Verdict × Lake.Usage.DecisionRecord)) := do
  (← mod.presetup.fetch).mapM fun presetup => do
    let (_, verdict, record) ← mod.usageDecision presetup
    return (verdict, record)

/-- A compile of a module made again into a directory of its own (`Module.recompileInto`). -/
public structure Recompiled where
  /-- The compile identity of the spec the compile used, `none` when the module has no usage spec. -/
  identity? : Option Lake.Sha256
  /-- Each output part (`Lake.Usage.outputParts`) that this compile or the module's build wrote, with this compile's
  file and the module's. -/
  parts : Array (String × FilePath × FilePath)
  /-- The contribution record this compile wrote, when the module has a usage spec. -/
  qcontrib? : Option FilePath

/--
A compile of a module as the build would run it, gathered without running it (`Module.compilePlan`), so that it can run
later outside the build, from copies of its inputs (`lake usage audit sample`): its source as the compile names it in
its package's directory, its setup, `lean`'s arguments and environment, the outputs the compile writes (`finals`, at the
module's own paths, which a compile into a directory replaces by that directory) and its usage spec (COMPILE.json), if
it has one, whose identity and digests say which inputs the compile reads.
-/
public structure CompilePlan where
  module : Name
  pkgDir : FilePath
  srcName : FilePath
  srcFile : FilePath
  setup : ModuleSetup
  finals : ModuleArtifacts
  leanArgs : Array String
  leanPath : System.SearchPath
  lean : FilePath
  leanEnv : Array (String × String)
  spec? : Option Lake.Usage.CompileSpec
  /-- Whether the module postpones code generation (`compiler.postponeCompile`): its compile then writes no `.c`. -/
  postponeCompile : Bool
  /-- Each output part (`Lake.Usage.outputParts`) with the file name the compile gives it. -/
  partNames : Array (String × String)
  /-- The file names of the question trace, the contribution record and the times the compile writes. -/
  qtraceName : String
  qcontribName : String
  qtimesName : String

/--
The compile `lake build` would run for `mod` now, as a plan (`CompilePlan`): its presetup and setup are fetched, and
nothing runs. `Module.recompileInto` runs its plan, and `lake usage audit sample` runs it from copies of its inputs. In
a build that may not build (`noBuild`), a module whose imports are not up to date fails here instead.
-/
public def Module.compilePlan (mod : Module) : FetchM (Job CompilePlan) := do
  (← mod.presetup.fetch).mapM fun presetup => do
    let setup ← mkModuleSetup mod presetup
    -- Under `noRestore` (the sampled audit's gather, `Workspace.tryNoBuild`) nothing is fetched: an import that is not
    -- here fails, and the module's own outputs, which may be held on the build service, are not fetched at all
    if ← getNoRestore then
      for (_, arts) in setup.importArts do
        if arts.origin? == some .toolchain then continue
        for row in arts.toArrays do
          for path in row do
            unless ← path.pathExists do
              error s!"{path}: required import is missing and cache restore is disabled"
      fetchNativeFiles ((presetup.dynlibs ++ presetup.plugins).map (·.path))
    else
      fetchImportOutputs setup.importArts
      mod.fetchOutputs ((mod.requiredOutputFiles presetup.isModule presetup.postponeCompile).map (·.1))
    let spec? := (← mod.usageSpec presetup setup).toOption
    let name (f : FilePath) := f.fileName.getD f.toString
    return {
      module := mod.name, pkgDir := mod.pkg.dir, srcName := mod.sourceName presetup.srcFile
      srcFile := presetup.srcFile, setup, finals := mod.mkArtifacts presetup.srcFile presetup.isModule
      leanArgs := mod.weakLeanArgs ++ mod.leanArgs, leanPath := ← getLeanPath, lean := ← getLean
      leanEnv := ← compileEnv, spec?
      postponeCompile := presetup.isModule && Compiler.compiler.postponeCompile.get setup.options.toOptions
      partNames := Lake.Usage.outputParts.filterMap fun part => (part, name ·) <$> mod.outputPartFile? part
      qtraceName := name mod.qtraceFile, qcontribName := name mod.qcontribFile, qtimesName := name mod.qtimesFile }

/--
Compiles `mod` again into the directory `dir` (`lake usage audit clean`): the compile `Module.compilePlan` gathers, the
question trace and contribution record flags included (the contribution writer writes digests into the `.olean` parts),
writing nothing of the module's own: every output part goes to `dir`. Only the compile runs: a module that postpones code
generation gets no code-generation outputs here.
-/
public def Module.recompileInto (mod : Module) (dir : FilePath) : FetchM (Job Recompiled) := do
  (← mod.compilePlan).mapM fun plan => do
    let place (f : FilePath) : FilePath := dir / (f.fileName.getD f.toString)
    let finals := plan.finals
    let outputs : ModuleArtifacts := {finals with
      olean? := finals.olean?.map place, oleanServer? := finals.oleanServer?.map place
      oleanPrivate? := finals.oleanPrivate?.map place, ilean? := finals.ilean?.map place
      irSig? := finals.irSig?.map place, ir? := finals.ir?.map place, c? := finals.c?.map place
      bc? := finals.bc?.map place}
    IO.FS.createDirAll dir
    let usageArgs := match plan.spec? with
      | some spec => #[s!"--qtrace={dir / plan.qtraceName}", s!"--qcontrib={dir / plan.qcontribName}",
          s!"--qtimes={dir / plan.qtimesName}", s!"--qtrace-identity={(Lake.Usage.compileIdentity spec).hex}"]
      | none => #[]
    withJobBuildSlot do
      compileLeanModule plan.srcName plan.srcName plan.setup (dir / "setup.json") outputs
        (plan.leanArgs ++ usageArgs) plan.leanPath plan.lean (takeSlot := false) (cwd? := some plan.pkgDir)
        (leanEnv := plan.leanEnv)
    let parts ← plan.partNames.filterMapM fun (part, name) => do
      let some file := mod.outputPartFile? part | return none
      let fresh := dir / name
      if (← fresh.pathExists) || (← file.pathExists) then return some (part, fresh, file) else return none
    return {identity? := plan.spec?.map Lake.Usage.compileIdentity, parts,
            qcontrib? := plan.spec?.map fun _ => dir / plan.qcontribName}

/--
The entry of a fresh compile of `spec` whose outputs are the files `files` (each with its part of
`Lake.Usage.outputParts`), whose messages are `log` (those of level info and above, which a keep replays), and whose
trace and contribution record are at `qtrace` and `qcontrib`: each blob goes into the store's `cas/` now, and the entry
to the build's list (`UsageContext.entries`), which the build's next checkpoint whose check passes writes. A Lean
runtime that cannot be measured (`localRuntimeDigest`) writes neither: the entry's identity would bind no runtime (plan
task 4.21), and the self-check does not look at the runtime.
First the self-check (`Lake.Usage.SelfCheck`): a compile whose recorded answers the closure's records do not give
writes no entry, and its record (rule `selfCheckMiss`) goes to `LAKE_USAGE_DECISIONS`. `checks` are the checks of the
files the compile read that its identity does not hold (`ReadVerdict.checks`), stored rooted
(`Lake.Usage.Store.readRoots`) so that they hold on a machine with the same files at another place; an entry with none
stores no `reads` blob.
-/
def Module.recordEntry (mod : Module) (spec : Lake.Usage.CompileSpec) (files : Array (String × FilePath)) (log : Log)
    (qtrace qcontrib : FilePath) (qtimes? : Option FilePath) (checks : Array ReadCheck)
    (service? : Option (RemoteExec.Record × ModuleOutputDescrs) := none) : JobM Unit := do
  if (← localRuntimeDigest).isNone then
    logVerbose s!"{mod.name}: no store entry: the Lean runtime cannot be measured"
    return
  let ctx ← getBuildContext
  let store := ctx.usage.store
  let bytes ← IO.FS.readBinFile qtrace
  let trace ← match Lean.ModuleUsage.Trace.decode? bytes with
    | .ok t => pure t
    | .error e =>
      logWarning s!"{mod.name}: its compile wrote a question trace that does not decode ({e}), so it gets no store entry"
      return
  match ← Lake.Usage.SelfCheck.run (← usageAdmitted) spec store trace with
  | .error reason =>
    logVerbose s!"{mod.name}: no store entry: {reason.render}"
    return
  | .ok check =>
    unless check.ok do
      if let some record := check.record? spec then appendDecision record
      match check.misses[0]?, check.searchLoads[0]? with
      | some (q, recorded, computed), _ =>
        logWarning s!"{mod.name}: its compile recorded {recorded.text} for {q.render}, where its closure's records \
          give {computed.text}; it gets no store entry ({check.misses.size} of {check.checked} answers differ)"
      | none, some m =>
        logWarning s!"{mod.name}: its compile loaded {check.searchLoads.size} modules through the search path, first \
          {m}, where its setup names its closure; it gets no store entry"
      | none, none => pure ()
      return
  let some tc := (← (ctx.usage.toolchain.atomically get : BaseIO _)).bind (·.toOption) | return
  if (← (ctx.usage.storeUnwritable.atomically get : BaseIO _)).isSome then return
  -- A store that cannot be written fails no compile: its first failure is kept for the build's one warning at its end
  -- (`settleBuild`), and no entry is written from then on (`writeUsageEntries`, from each checkpoint)
  let put : IO Lake.Usage.Entry := do
    let expected (part : String) := service?.bind (fun (record, _) => record.outputs.get? part)
    let save (part : String) (file : FilePath) : IO Sha256 := do
      let bytes ← IO.FS.readBinFile file
      if (expected part).any (!·.matchesBytes bytes) then
        throw <| IO.userError s!"{file}: bytes changed before saving the usage entry of {mod.name}"
      store.putBytes bytes
    if (expected "qtrace").any (!·.matchesBytes bytes) then
      throw <| IO.userError s!"{qtrace}: bytes changed before saving the usage entry of {mod.name}"
    let outputs ← Lake.Usage.outputParts.mapM fun part => do
      if part == "log" then
        return (part, some (← store.putBytes (toJson (log.filter (·.level ≥ .info))).compress.toUTF8))
      match files.find? (·.1 == part) with
      | some (_, file) => return (part, some (← save part file))
      | none =>
        let some out := expected part | return (part, none)
        let some h := Sha256.ofHex? out.digest.hash
          | throw <| IO.userError s!"invalid service digest for {mod.name}.{part}"
        return (part, some h)
    return {
      module := mod.name, identity := Lake.Usage.compileIdentity spec
      trace := ← store.putBytes bytes, contrib := ← save "qcontrib" qcontrib
      reads := ← (if checks.isEmpty then pure none else some <$> store.putBytes
        (Lake.Usage.canonicalJson (ReadCheck.toJsonSet (checks.map (·.rooted (store.readRoots spec))))).toUTF8 :
        IO (Option Sha256))
      times := ← qtimes?.mapM (save "qtimes"), commands := none
      outputs, toolchain := tc.githash, compiler := tc.compilerDigest, writer := "lake", commit := none
      createdAt := ← utcNowText
    }
  let put : IO Lake.Usage.Entry := do
    let entry ← put
    if let some (record, descrs) := service? then
      -- Bind deferred blobs to this entry's exact bytes without changing the entry format.
      let metadata := Json.mkObj [("record", toJson record), ("outputs", toJson descrs)]
      writeFileAtomic (serviceEntryFile store entry.name) metadata.compress
    return entry
  match ← put.toBaseIO with
  | .ok entry => (ctx.usage.entries.atomically (modify (·.push entry)) : BaseIO Unit)
  | .error e =>
    (ctx.usage.storeUnwritable.atomically (modify (· <|> some s!"{store.root}: {e}")) : BaseIO Unit)

/--
Notes the SHA-256 of the module's `.qcontrib` as the job that made or kept its outputs `arts` recorded it
(`ModuleOutputDescrs.contribSha256?`; for outputs replayed from the trace, the trace's), for its importers' decisions
(`UsageContext.contribs`).
-/
def Module.noteContrib (mod : Module) (arts : ModuleOutputArtifacts) : JobM Unit := do
  let recorded? ← match arts.contribSha256? with
    | some hex => pure (some hex)
    | none => pure ((← readTraceFile mod.traceFile).moduleOutputDescrs? >>= (·.contribSha256?))
  let some sha := recorded? >>= Sha256.ofHex? | return
  (((← getBuildContext).usage.contribs.atomically (modify (·.insert mod.name sha))) : BaseIO Unit)

/--
Compiles the module. `setup?` is its `ModuleSetup` if the caller already computed it; otherwise it is computed here.

One compile's outputs, records and messages are published as one unit. `lean` writes its outputs and records into a
directory of this compile's own (under `Package.stageDir`), and Lake hashes them there, so that what the trace binds is
what this compile wrote, never a file another build wrote at the same path (two workspaces that require one path
package share its build directory, each holding only its own workspace's lock). Then, under the module's publication
lock (`Module.lockPublication`), the old trace goes first, then the old outputs and records, then this compile's files
are renamed into place, and `buildAction` writes the trace last, before the lock is released: a crash at any point
leaves no trace, so the module compiles again, and a build that shares the build directory publishes before or after.
The compile holds a lock in its own directory until it ends; a later compile of the module removes, under the
publication lock, each such directory whose lock nobody holds (`Module.removeStaleStages`): what a crashed build left.
-/
def Module.buildLean
  (mod : Module) (presetup : ModulePreSetup) (setup? : Option ModuleSetup := none)
  (spec? : Option Lake.Usage.CompileSpec := none)
: JobM ModuleOutputArtifacts := do
  let depTrace ← getTrace
  -- The publication lock, held from the publication of the outputs until `buildAction` has written the trace
  let lock ← IO.mkRef (none : Option IO.FS.Handle)
  -- The trace and local hash that the compile saves (`buildAction`'s `finalize`): the build's own, or for a compile
  -- with no key, one no build matches
  let final ← IO.mkRef (depTrace, some presetup.localTrace.hash)
  try
    buildAction depTrace mod.traceFile (localHash? := some presetup.localTrace.hash)
      (finalize := some (final.get : JobM _)) do
    -- The log that `buildAction` saves in the trace, and a store entry keeps: every entry from here on
    let logPos ← getLogPos
    -- New and empty for this compile (`createDir` fails on a name that exists), so that nothing in the stage existed
    -- before the compile but what Lake puts there, and the stage is scratch for the compile
    -- (`ModuleReads.ofLeanRecord`); its lock is held until the compile ends (`Module.removeStaleStages`)
    let (stage, stageId, stageLock) ← mod.newStage
    try
      -- A file of the module's build directory in the compile's own directory: by its name
      let staged (file : FilePath) : FilePath := stage / (file.fileName.getD file.toString)
      let args := mod.weakLeanArgs ++ mod.leanArgs
      -- The compile's dependency file (`Lean.ReadRecord`)
      let leanReads := stage / "reads.lean.json"
      let args := args.push s!"--reads={leanReads}"
      -- The source's name is `Core.Context.fileName` and part of the key (`Module.sourceName`)
      let relSrcFile := mod.sourceName presetup.srcFile
      let setup ← setup?.getDM (mkModuleSetup mod presetup)
      fetchImportOutputs setup.importArts
      fetchNativeFiles (setup.dynlibs ++ setup.plugins.map (·.path))
      -- Every compile writes its question trace and contribution record, bound to its compile identity
      -- (`Lake.Usage.compileIdentity`); one whose COMPILE.json the build cannot make writes none
      let spec? ← match spec? with
        | some spec => pure (some spec)
        | none => pure (← mod.usageSpec presetup setup).toOption
      let args := match spec? with
        | some spec => args ++ #[s!"--qtrace={staged mod.qtraceFile}", s!"--qcontrib={staged mod.qcontribFile}",
            s!"--qtimes={staged mod.qtimesFile}", s!"--qtrace-identity={(Lake.Usage.compileIdentity spec).hex}"]
        | none => args
      let finals := mod.mkArtifacts presetup.srcFile presetup.isModule
      let outputPaths : ModuleArtifacts := {finals with
        olean? := finals.olean?.map staged, oleanServer? := finals.oleanServer?.map staged
        oleanPrivate? := finals.oleanPrivate?.map staged, ilean? := finals.ilean?.map staged
        irSig? := finals.irSig?.map staged, ir? := finals.ir?.map staged, c? := finals.c?.map staged
        bc? := finals.bc?.map staged}
      -- A compile that fails leaves no outputs, as before: the old ones describe sources that changed
      mod.clearOutputArtifacts
      -- What the compile is handed whose observations its key determines (`Lake.ModuleReads`): the files whose raw
      -- bytes the key hashes, the setup (hashed now) and the dynlibs, plugins and `needs` files exactly as the key took
      -- them (`ModulePreSetup.neededFiles`, `libFiles`, not listed again), each with the hash the key took, to compare
      -- with its bytes now and after the compile; the artifacts of the imports Lake builds; the toolchain's
      -- directories; the stage
      let cwd ← IO.currentDir
      let abs := handedName cwd
      let handed := (presetup.neededFiles ++ presetup.libFiles).map fun (p, h?) => (abs p, h?)
      let setupHash := (← (computeBinFileHash mod.setupFile).toBaseIO).toOption
      let rawFiles := #[abs mod.setupFile] ++ (handed.filter (·.2.isSome)).map (·.1)
      let absent := (handed.filter (·.2.isNone)).foldl (·.insert ·.1) ({} : Std.HashSet String)
      let handedChanged? := (← presetup.handedChanged?).map (abs ·)
      let hashBefore (p : String) : Option Hash :=
        if p == abs mod.setupFile then setupHash else (handed.find? (·.1 == p)).bind (·.2)
      -- Each with the identity of the file whose hash the key holds
      let importIdsRef := (← getBuildContext).importIds
      let importIds ← (importIdsRef.atomically get : BaseIO (Std.HashMap String (Option (Hash × Option FileObj))))
      let mut imports : Std.HashMap String (Option (String × String × String)) := {}
      let mut importHashes : Std.HashMap String Hash := {}
      -- A toolchain entry's files are the toolchain's, which its admission binds and the read record leaves out
      for (_, a) in (setup.importArts.filter fun _ a => a.origin? != some .toolchain) do
        for part in a.toArrays do
          for p in part do
            let k := abs p
            let obj? ← match (importIds.get? k).join with
              | some (h, some o) => pure (some (o, h))
              | some (h, none) => do
                -- No object stored with the hash is still at the path: its bytes, read at rest, must be the ones
                -- hashed, and the object read is the one recorded (none, for every importer, if they are not)
                let reads ← IO.mkRef 0
                let start ← IO.monoNanosNow
                let o? ← importAtRest k h (reads? := some reads)
                let ms := ((← IO.monoNanosNow) - start) / 1000000
                logVerbose s!"{mod.name}: Lake holds no object of the import '{k}' that is still at its path, so it \
                  read its bytes ({if o?.isSome then "the ones hashed" else "not the ones hashed, or not at rest"}; \
                  {← reads.get} reads, {ms} ms)"
                (importIdsRef.atomically (modify (·.insert k (o?.map (h, some ·)))) : BaseIO Unit)
                pure (o?.map (·, h))
              | none => pure none
            imports := imports.insert k (obj?.map fun (((d, i), st), _) => (toString d, toString i, st))
            if let some (_, h) := obj? then importHashes := importHashes.insert k h
      let sysroot := abs (← getLeanSysroot)
      let roots := #[sysroot, (← IO.FS.realPath sysroot |>.toBaseIO).toOption.map (·.toString) |>.getD sysroot]
      -- The real directories of the toolchain Lake runs: its `lean`'s sysroot and library directory
      let real (p : FilePath) : JobM (Option String) := do
        return (← (IO.FS.realPath p).toBaseIO).toOption.bind normalizePath
      let leanSysroot? := (← real (← getLean)).bind fun l =>
        (FilePath.mk l).parent.bind (·.parent) |>.map (·.toString)
      let ranFrom := #[leanSysroot?, ← real (FilePath.mk sysroot / "lib" / "lean")].filterMap id
      let listings := presetup.neededListings.foldl (init := {}) fun m (d, names?) => m.insert (abs d) names?
      let inputs : ReadInputs := {
        raw := rawFiles.foldl (·.insert ·) {}, absent, imports, importHashes, roots, stage := some (abs stage),
        stageId := some stageId, ranFrom, listings,
        keyedEnv := keyedEnvNames (← getLakeEnv).leanEnv}
      -- Test hooks, which only wait, so neither hides an observation nor enters the key: with `LAKE_TEST_HOLD_DIR`, a
      -- module whose `<dir>/<module>.hold` exists has its compile held in its build slot before `lean` starts (Lake
      -- writes `<dir>/<module>.started` and waits for `<dir>/<module>.go`); `LAKE_TEST_HOLD_AFTER` goes to `lean` as
      -- `LEAN_TEST_HOLD_AFTER`, which holds the compile after it observes a path (`lean_io_record_observe`). The rest of
      -- the compile's environment is `compileEnv`'s.
      let holdDir? := (← IO.getEnv "LAKE_TEST_HOLD_DIR").map FilePath.mk
      let holdAfter := (← IO.getEnv "LAKE_TEST_HOLD_AFTER").map (fun v => #[("LEAN_TEST_HOLD_AFTER", v)]) |>.getD #[]
      withJobBuildSlot do
        if let some dir := holdDir? then
          if ← (dir / s!"{mod.name}.hold").pathExists then
            IO.FS.writeFile (dir / s!"{mod.name}.started") ""
            repeat
              if ← (dir / s!"{mod.name}.go").pathExists then break
              IO.sleep 20
        compileLeanModule relSrcFile relSrcFile setup mod.setupFile outputPaths args
          (← getLeanPath) (← getLean) (takeSlot := false) (cwd? := some mod.pkg.dir)
          (leanEnv := (← compileEnv) ++ holdAfter)
      mod.checkSourceUnchanged presetup
      -- A compile whose observations its key does not all determine (`ModuleReads.ofLeanRecord`), or one that reached
      -- a keyed file other than the one its key holds, or a keyed file whose bytes changed while it ran, gets no key:
      -- a trace no build matches and no cache entry (`cacheOutputs` checks the record)
      let verdict ← ModuleReads.ofLeanRecord leanReads inputs
      -- An import whose status changed since Lake hashed it (a hard link or an unlink, as another tree's restore
      -- makes), on the same device and inode with the same size and time, is hashed again: its key holds if its bytes
      -- are those Lake hashed
      let (importChanged?, rehashed) ← verdict.checkImports
      for (p, reads, ms, obj?) in rehashed do
        logVerbose s!"{mod.name}: its compile read '{p}', whose status changed after Lake hashed it; its bytes are the \
          ones its key holds ({reads} reads, {ms} ms)"
        -- The state read again is stored with the hash for the build's later importers, as git's index refreshes a
        -- file's stat once its bytes are the ones recorded, unless racily clean (`isRacy`) or moved since the read
        if let some obj := obj? then
          if let some h := importHashes.get? p then
            if let .ok m ← (FilePath.mk p).metadata.toBaseIO then
              if ((m.device, m.inode), stateOf m) == obj && !(← isRacy m) then
                (importIdsRef.atomically (modify (·.insert p (some (h, some obj)))) : BaseIO Unit)
      let changed? ← match handedChanged? <|> verdict.changed? <|> importChanged? with
        | some p => pure (some p)
        | none => verdict.check hashBefore
      -- A compile that read an import artifact other than the one Lake hashed, or a handed file that changed, has no key
      -- either: its verdict says so, so that nothing publishes its outputs under the key (`cacheCompiledArtifacts`, the
      -- cache step's mapping), and the next build compiles it again
      let reads := if changed?.isSome then {verdict.reads with known := false} else verdict.reads
      let keyed := reads.known
      unless keyed do
        if let some nonce ← ModuleReads.unknown.trace? (← usageReadRoots) then
          final.set (depTrace.mix nonce, some (presetup.localTrace.mix nonce).hash)
      -- A keyed compile is saved as the next build computes it from the record this compile writes (a module whose last
      -- compile observed only what its key determines), whatever the record before it said (e.g., none, lost with the
      -- outputs of a compile that failed): else the next build compiles the module once more
      let presetup ← if keyed && !presetup.reads.known && depTrace.hash == presetup.trace.hash then do
          let known := presetup.withReads {} none
          final.set (known.trace, some known.localTrace.hash)
          pure known
        else pure presetup
      if let some (p, op) := reads.first? then
        logWarning s!"{mod.name}: its compile observed '{p}' ({op}), which its key does not determine, so it gets \
          no key and compiles on every build; to key a file it reads, declare it in the library's `needs`"
      else if let some p := changed? then
        logVerbose s!"{mod.name}: its compile read '{p}', which is not the file its key holds (it changed while the \
          module compiled, or is not the one Lake hashed), so its outputs get no cache entry and the next build \
          compiles it again"
      reads.save (staged mod.readsFile)
      -- One read of the `.olean` gives the artifact's hash
      let (olean, oleanObj?) ← withFileObj (staged mod.oleanFile) (IO.FS.readBinFile (staged mod.oleanFile))
      -- The outputs this compile wrote, as `Module.computeArtifacts` takes them, each with its extension and hash, and
      -- the object whose bytes gave the hash (`withFileObj`)
      let isModule := setup.isModule
      let skipIR := presetup.postponeCompile
      let mut outputs : Array (FilePath × String × Hash × Option FileObj) :=
        #[(mod.oleanFile, "olean", Hash.ofByteArray olean, oleanObj?)]
      for (c, file, ext) in #[(isModule, mod.oleanServerFile, "olean.server"),
          (isModule, mod.oleanPrivateFile, "olean.private"), (true, mod.ileanFile, "ilean"),
          (isModule && !skipIR, mod.irSigFile, "ir.sig"), (isModule && !skipIR, mod.irFile, "ir"),
          (!(isModule && skipIR), mod.cFile, "c"), (Lean.Internal.hasLLVMBackend (), mod.bcFile, "bc")] do
        if c then
          -- Note: Lean produces LF-only line endings for `.c` and `.ilean`, so no normalization.
          let (hash, obj?) ← withFileObj (staged file) (computeFileHash (staged file))
          outputs := outputs.push (file, ext, hash, obj?)
      -- The compile's read record (`Lake.ModuleReads`), a known empty one included: an output like the others, cached
      -- and restored with them, which the next build's key covers
      let (readsHash, readsObj?) ← withFileObj (staged mod.readsFile) (computeFileHash (staged mod.readsFile))
      outputs := outputs.push (mod.readsFile, "reads.json", readsHash, readsObj?)
      -- The compile's question records: an importer's decision takes the contribution record only with the SHA-256
      -- recorded here (`ModuleOutputDescrs.contribSha256?`), and a compile whose key covers its reads gets a store entry
      -- (`Module.recordEntry`) with the checks of the files it read that its identity does not hold
      -- (`ReadVerdict.checks`), which the decision makes again before it keeps the entry.
      let records ← if spec?.isSome then
          pure ((← (staged mod.qtraceFile).pathExists) && (← (staged mod.qcontribFile).pathExists))
        else pure false
      -- The contribution record is an output too, cached, restored and archived with the others, so that a machine
      -- whose store never held it gets it with them (`Module.restoreContrib`)
      let mut contribSha? : Option Sha256 := none
      if records then
        let (bytes, obj?) ← withFileObj (staged mod.qcontribFile) (IO.FS.readBinFile (staged mod.qcontribFile))
        outputs := outputs.push (mod.qcontribFile, "qcontrib", Hash.ofByteArray bytes, obj?)
        contribSha? := some (sha256Bytes bytes)
      -- The trace goes into the store, where a restore of these outputs from Lake's cache reads its `searchFree`
      -- (`Module.storedTraceRefusal?`), and is an output too, cached, restored and archived with the others, so that a
      -- store that never held it gets it with them (`ModuleOutputDescrs.qtrace?`); an unmeasured runtime publishes
      -- neither (plan task 4.21), and then a restore finds no trace and reuses nothing
      let mut qtraceSha? : Option Sha256 := none
      if records && (← localRuntimeDigest).isSome then
        discard <| ((← getBuildContext).usage.store.putFile (staged mod.qtraceFile)).toBaseIO
        let (bytes, obj?) ← withFileObj (staged mod.qtraceFile) (IO.FS.readBinFile (staged mod.qtraceFile))
        outputs := outputs.push (mod.qtraceFile, "qtrace", Hash.ofByteArray bytes, obj?)
        qtraceSha? := some (sha256Bytes bytes)
      if let some spec := spec? then
        if records && keyed then
          let files := (outputs.filter (Lake.Usage.outputParts.contains ·.2.1)).map fun (file, ext, _) =>
            (ext, staged file)
          let qtimes? := if ← (staged mod.qtimesFile).pathExists then some (staged mod.qtimesFile) else none
          mod.recordEntry spec files ((← getLog).takeFrom logPos) (staged mod.qtraceFile) (staged mod.qcontribFile)
            qtimes? verdict.checks
      -- Test hook, which only waits: with `LAKE_TEST_HOLD_PUBLISH`, a module whose `<dir>/<module>.hold` exists is held
      -- after its outputs are hashed and before they are published (Lake writes the staged `.olean`'s path to
      -- `<dir>/<module>.staged` and waits for `<dir>/<module>.go`)
      if let some dir := (← IO.getEnv "LAKE_TEST_HOLD_PUBLISH").map FilePath.mk then
        if ← (dir / s!"{mod.name}.hold").pathExists then
          IO.FS.writeFile (dir / s!"{mod.name}.staged") (staged mod.oleanFile).toString
          repeat
            if ← (dir / s!"{mod.name}.go").pathExists then break
            IO.sleep 20
      -- Publication, under the lock: the trace goes first, so that no outputs that are not the ones it describes are
      -- ever next to it, then the old outputs and records
      lock.set (some (← mod.lockPublication))
      mod.removeStaleStages stage
      removeFileIfExists mod.traceFile
      mod.clearOutputArtifacts
      mod.clearOutputHashes
      let mut arts : Array Artifact := #[]
      for (file, ext, hash, readObj?) in outputs do
        publishFile (staged file) file
        -- The object Lake stores with the hash: the staged file it read, where the rename left it exactly as read;
        -- else none (a rename moves the status-change time on most file systems), and the first compile handed it
        -- reads its bytes, so that a rewrite from the hash to the rename is never stored under the hash
        let obj? ← storedObj? file readObj?
        writeFileHash file hash
        let mtime := (← getMTime file |>.toBaseIO).toOption.getD 0
        let art : Artifact := {descr := artifactWithExt hash ext, name := file.toString, path := file, mtime}
        arts := arts.push {art with id? := obj?.map (·.1), state? := obj?.map (·.2)}
      for file in #[mod.qtraceFile, mod.qtimesFile] ++ (if records then #[] else #[mod.qcontribFile]) do
        if ← (staged file).pathExists then publishFile (staged file) file
      let art? (file : FilePath) : Option Artifact := arts.find? (·.path == file)
      let some oleanArt := art? mod.oleanFile | error "unreachable: no .olean artifact"
      let some ileanArt := art? mod.ileanFile | error "unreachable: no .ilean artifact"
      -- Outputs whose key does not cover the compile's reads get no cache entry (`ModuleOutputArtifacts.cacheSkipped`),
      -- nor do outputs whose reads hold only while checks Lake's key does not cover hold (`ModuleReads.checks`): a
      -- restore by key cannot make them first
      let oleanArt := if keyed && reads.checks.isEmpty then oleanArt else {oleanArt with cacheSkipped := true}
      return {
        isModule, olean := oleanArt, ilean := ileanArt
        oleanServer? := art? mod.oleanServerFile, oleanPrivate? := art? mod.oleanPrivateFile
        irSig? := art? mod.irSigFile, ir? := art? mod.irFile, c? := art? mod.cFile, bc? := art? mod.bcFile
        reads? := art? mod.readsFile, qcontrib? := art? mod.qcontribFile, contribSha256? := contribSha?.map (·.hex)
        qtraceSha256? := qtraceSha?.map (·.hex), qtrace? := art? mod.qtraceFile
      }
    finally
      discard <| (removeDirAllIfExists stage).toBaseIO
      discard <| stageLock.unlock.toBaseIO
  finally
    if let some h ← lock.get then discard <| h.unlock.toBaseIO

section RemoteExec

/--
The outputs of the compile that just ran (`Module.buildLean`), or that an archive restored, saved to Lake's cache
(`cacheOutputArtifacts`) only if its read record is known, as in the cache step's check: a compile with no key
publishes nothing to Lake's cache, not even its outputs' bytes, which no build could find by its key. The saved outputs
keep `contribSha?`, the module's contribution record SHA-256, which the cache mapping carries (`qcs`) with the record
itself, so that a restore by input hash brings the record back with those bytes (`restoreContrib`), as `publishKept`
does for a keep.
-/
def Module.cacheCompiledArtifacts (mod : Module) (presetup : ModulePreSetup) (contribSha? : Option String)
    (useLocalFile : Bool) : JobM ModuleOutputArtifacts := do
  let saved ← ModuleReads.load mod.readsFile (fresh := false)
  if saved.known then
    let cached ← mod.cacheOutputArtifacts presetup.isModule useLocalFile presetup.postponeCompile
    return {cached with contribSha256? := contribSha?, qtraceSha256? := ← mod.storeQTrace}
  else
    mod.computeArtifacts presetup.isModule presetup.postponeCompile

/--
Saves the outputs `arts` of a service action to the Lake cache and writes and publishes their mapping under `inputHash`
with the service's record, with the right to record the action's result (`Recordable`, which only a pinned action
has): the only writer of a service result's mapping. Untraced outputs and outputs whose cache entry is skipped get none.
-/
def Module.cacheRemoteOutputs [MonadJobK m] (mod : Module) (_ : Recordable) (presetup : ModulePreSetup)
    (inputHash : Hash) (arts : ModuleOutputArtifacts) (record : RemoteExec.Record) (inPromotion := false) :
    m ModuleOutputArtifacts := ofJobK do
  if arts.untraced || arts.cacheSkipped then return arts
  unless ← mod.pkg.isArtifactCacheWritable do return arts
  let cache ← getLakeCache
  let restore ← mod.pkg.restoreAllArtifacts
  let parts := mod.requiredOutputFiles presetup.isModule presetup.postponeCompile ++
    #[("reads.json", mod.readsFile), ("qcontrib", mod.qcontribFile), ("qtrace", mod.qtraceFile)]
  let mut saved : Std.TreeMap String Artifact := {}
  for (ext, file) in parts do
    let some art := arts.find? ext | continue
    if art.held?.isSome then continue
    let digest? := record.outputs.get? ext
    let save : JobM (Except String Artifact) := do
      cache.saveArtifactIfMatches file (some art.hash) ext
        (exe := digest?.any (·.executable)) (useLocalFile := restore)
        (pin := if inPromotion then .link else .rename) (digest? := digest?)
    let checked? ← try some <$> save catch e => do
      let log ← takeLogFrom e
      let details := log.entries.foldl (fun msg entry => s!"{msg}\n- {entry.message}") ""
      logWarning s!"{mod.name}: could not save build-service outputs to the local cache:{details}"
      pure none
    let some checked := checked? | return arts
    match checked with
    | .ok cached => saved := saved.insert ext cached
    | .error why =>
      let expected := #[(file, s!"hash {art.hash}")]
      discardServiceOutputs mod.pkg mod.name.toString #[(file, why)]
      let stillPresent ← entryExists file
      let fetched ← if inPromotion || digest?.isNone || stillPresent then pure false else
        try mod.fetchRecordedOutputs? record #[ext] arts.descrs (some arts) catch _ => pure false
      unless fetched do
        discardUncheckedOutputs mod.pkg mod.name.toString #[file]
        mod.retireRecord record
        failOutputIntegrity mod.name.toString expected "Lake could not fetch them again from the build service"
      let again ← try save catch e =>
        mod.retireRecord record *> throw e
      match again with
      | .ok cached => saved := saved.insert ext cached
      | .error why =>
        discardServiceOutputs mod.pkg mod.name.toString #[(file, why)] (next := "failing the job")
        mod.retireRecord record
        failOutputIntegrity mod.name.toString expected "they still differ after Lake fetched them again"
  let select ext (a : Artifact) := (saved.get? ext).getD a
  let cached := {arts with
    olean := select "olean" arts.olean
    oleanServer? := arts.oleanServer?.map (select "olean.server")
    oleanPrivate? := arts.oleanPrivate?.map (select "olean.private")
    ilean := select "ilean" arts.ilean
    irSig? := arts.irSig?.map (select "ir.sig")
    ir? := arts.ir?.map (select "ir")
    c? := arts.c?.map (select "c")
    bc? := arts.bc?.map (select "bc")
    reads? := arts.reads?.map (select "reads.json")
    qcontrib? := arts.qcontrib?.map (select "qcontrib")
    qtrace? := arts.qtrace?.map (select "qtrace")}
  unless cached.cacheSkipped do
    let log := (← readTraceFile mod.traceFile).log
    mod.publishMapping <|
      (← getLakeCache).writeOutputs mod.pkg.cacheScope inputHash cached.descrs (log := log) (remote? := some record)
  return cached

def Module.resultRecord (mod : Module) (presetup : ModulePreSetup) (result : RemoteExec.RunResult) :
    Except String RemoteExec.Record := do
  let found ← result.outputs.mapM fun o => do
    let some (_, ext, _) := mod.remoteOutputFiles.find? (·.1 == o.rel)
      | throw s!"the build service returned an unexpected output {o.rel} for {mod.name}"
    return (ext, o.digest, o.executable)
  let record := RemoteExec.Record.ofOutputs result.action found
  unless record.outputs.size == found.size && !record.action.isEmpty do
    throw s!"{mod.name}: the build service returned an invalid output record"
  if result.exitCode == 0 then
    let required := mod.requiredOutputFiles presetup.isModule presetup.postponeCompile
    if let some (ext, _) := required.find? (fun (ext, _) => !record.outputs.contains ext) then
      throw s!"the build service did not return .{ext} for {mod.name}"
  return record

def Module.serviceFiles (mod : Module) (record : RemoteExec.Record) :
    Array (String × FilePath × RemoteExec.RecordOutput) :=
  mod.remoteOutputFiles.toArray.filterMap fun (_, ext, file) =>
    (record.outputs.get? ext).map (ext, file, ·)

def Module.heldOutputHashes [MonadJobK m] (mod : Module) (s : RemoteSession) (record : RemoteExec.Record)
    (inputHash : Hash) (savedTrace : SavedTrace) (rerunLost := true) :
    m (Except PromotionError (Option (Std.TreeMap String Hash))) := ofJobK do
  let rejected ← mod.recordRejected (some record)
  let cached? ← if ← mod.pkg.isArtifactCacheReadable then
      try (← getLakeCache).readOutputs? mod.pkg.cacheScope inputHash catch e => do
        dropLogFrom e
        pure none
    else pure none
  let cachedDescrs? := cached?.bind fun out => (ModuleOutputDescrs.fromJson? out.data).toOption
  let cachedRecord? := cached?.bind (·.remote?)
  let cachedRejected ← mod.recordRejected cachedRecord?
  let traceRejected ← mod.recordRejected savedTrace.remote?
  let matched (ds : Option ModuleOutputDescrs) (previous : Option RemoteExec.Record) ext
      (out : RemoteExec.RecordOutput) : Option Hash := do
    let o ← previous >>= (·.outputs.get? ext)
    guard (o.digest == out.digest && o.executable == out.executable)
    let d ← ds >>= (·.find? ext)
    guard (d.ext == ext)
    return d.hash
  let mut missing := #[]
  let mut hashes : Std.TreeMap String Hash := {}
  for (rel, ext, file) in mod.remoteOutputFiles do
    unless (mod.outputPartFile? ext).isSome do continue
    let some out := record.outputs.get? ext | continue
    let previous := if rejected then none else
      (if cachedRejected then none else matched cachedDescrs? cachedRecord? ext out) <|>
      (if traceRejected then none else matched savedTrace.moduleOutputDescrs? savedTrace.remote? ext out)
    if let some hash := previous then
      hashes := hashes.insert ext hash
    else
      missing := missing.push (rel, ext, file, out)
  match ← hashHeldFiles s mod.name.toString (missing.map fun (rel, _, file, out) => (rel, file, out))
      (rerunLost := rerunLost && !rejected) (skipCacheLookup := rejected) with
  | .error e => return .error e
  | .ok none => return .ok none
  | .ok (some result) =>
    for i in [:missing.size] do hashes := hashes.insert missing[i]!.2.1 result[i]!
    return .ok (some hashes)

def Module.clearRecordRejection [MonadJobK m] (mod : Module) (s : RemoteSession) (record : RemoteExec.Record) :
    m Unit := ofJobK do
  unless ← mod.recordRejected (some record) do return
  let files := mod.remoteOutputFiles.toArray.filterMap fun (rel, ext, file) => do
    guard (ext != "reads" && ext != "qtimes")
    (record.outputs.get? ext).map (rel, file, ·)
  if let .ok (some _) ← hashHeldFiles s mod.name.toString files (skipCacheLookup := true) then
    removeFileIfExists (mod.rejectedRecordFile record)

def Module.finishRemoteArtifacts (mod : Module) (presetup : ModulePreSetup) (s : RemoteSession)
    (record : RemoteExec.Record) (held checked : Std.TreeMap String Hash) :
    JobM (ModuleOutputArtifacts × BuildTrace) := do
  let arts ← mod.computeArtifacts presetup.isModule presetup.postponeCompile
    (remote? := some record) (held := held) (checked := checked)
  match ← mod.retraceInputs presetup s with
  | .ok trace => return (arts, trace)
  | .error why =>
    logVerbose s!"{mod.name}: not tracing its service outputs: {why}"
    return ({arts with untraced := true}, s.mixTimeout presetup.trace)

/--
Whether the question trace at `qtrace`, returned by a service compile that required the runtime `pin`, names that
runtime. A compile of another runtime (a worker that dropped the check, or a cached result of another runtime) is
refused before anything of it is stored, published or kept; a trace that does not decode names no runtime.
-/
def traceRunsUnder (qtrace : FilePath) (pin : ServiceRuntimePin) : BaseIO Bool := do
  let .ok bytes ← (IO.FS.readBinFile qtrace).toBaseIO | return false
  let .ok trace := Lean.ModuleUsage.Trace.decode? bytes | return false
  return trace.runtimeDigest.map Lake.Usage.hexOfBytes == some pin.runtime.hex

/--
The question records of a service compile, as a local compile's (`Module.buildLean`): the SHA-256 of the contribution
record it returned, which an importer's decision takes the record with, goes into `arts`; and a compile whose read
record `reads` is known gets a store entry with the log `log` (`Module.recordEntry`), only with the right to record its
result (`entry?`: a `Recordable`, which only a pinned action has, with the compile's COMPILE.json), and only if each
materialized output holds the bytes the service's digest names (`served`): else the entry would bind files the service
did not certify. Used by the module's own service compile (`Module.buildRemote`) and by its promotion
(`Module.promoteUnder`), whose outputs replace the module's.
-/
def Module.noteServiceRecords (mod : Module) (entry? : Option (Recordable × Lake.Usage.CompileSpec))
    (reads : ModuleReads) (log : Log) (served : Array (RemoteExec.Digest × FilePath)) (arts : ModuleOutputArtifacts)
    : JobM ModuleOutputArtifacts := do
  let contribSha? : Option Sha256 ←
    if ← mod.qcontribFile.pathExists then some <$> sha256File mod.qcontribFile else pure none
  let arts := {arts with contribSha256? := contribSha?.map Sha256.hex}
  if arts.untraced then return arts
  -- The module's output parts only: the service's read record (`serviceReadsFile`) is consumed and removed by
  -- `Module.serviceReads` before this runs. A part is hashed only if it exists.
  let mismatch? ← served.findM? fun (d, file) => do
    if file == mod.serviceReadsFile then return false
    unless ← file.pathExists do return true
    return (← sha256File file).hex != d.hash
  if let some (d, file) := mismatch? then
    logVerbose s!"{mod.name}: no store entry: {file} does not hold the bytes of the service's digest {d.hash}"
  else if !reads.known then
    logVerbose s!"{mod.name}: no store entry: the service compile's read record is not known"
  else if contribSha?.isNone || !(← mod.qtraceFile.pathExists) then
    logVerbose s!"{mod.name}: no store entry: the service returned no question trace or contribution record"
  else
    if let some (_, spec) := entry? then
      let files ← Lake.Usage.outputParts.filterMapM fun part => do
        let some file := mod.outputPartFile? part | return none
        return if ← file.pathExists then some (part, file) else none
      let qtimes? := if ← mod.qtimesFile.pathExists then some mod.qtimesFile else none
      let service? := arts.remote?.map (·, arts.descrs)
      mod.recordEntry spec files log mod.qtraceFile mod.qcontribFile qtimes? reads.checks
        (service? := service?)
  let qtraceSha256? ← if mismatch?.isNone then do
      let some (digest, _) := served.find? (·.2 == mod.qtraceFile) | pure none
      pure ((← mod.storeQTrace).filter (· == digest.hash))
    else pure none
  return {arts with qtraceSha256?, qtrace? := if qtraceSha256?.isSome then arts.qtrace? else none}

structure ModuleRequestInputs where
  handed : ServiceHanded := {}
  spec? : Option Lake.Usage.CompileSpec := none
  digestLibs : Array FilePath := #[]
  changed? : Option FilePath := none

def sameServiceOutputs (before after : RemoteExec.Record) : Bool :=
  before.action == after.action &&
    before.outputs.toList.all fun (ext, out) =>
      ext == "reads" || ext == "qtimes" ||
        (after.outputs.get? ext).any fun next => next.digest == out.digest && next.executable == out.executable

mutual

/--
The module's service outputs, selected once across its importers (`promoteOnce`). A saved record
describes the module's outputs, not the imports against which its job reused them. Settle those
imports before deciding whether to reuse the record. A service compile in this build already did so.
-/
partial def Module.serviceFor (mod : Module) (s : RemoteSession) : JobM (Except PromotionError ModuleService) := do
  checkPromotionCanceled
  let (result, _) ← promoteOnce (← moduleBuildState).promotions mod.name do
    let some arts ← (← mod.elabArts.fetch).wait?
      | return .error (.failed s!"{mod.name}: its build failed")
    checkPromotionCanceled
    if let some name := arts.heldEntry? then
      if ← heldEntryRetired (some name) then
        return .error (.failed s!"{mod.name}: kept usage entry {name.hex} is retired")
    if arts.fromRemoteCache then return .ok {}
    if let some record ← mod.serviceRecordOf? arts then
      unless ← mod.recordRejected (some record) do return .ok {record? := some record}
    mod.promote s
  return result

/--
Promotes the module (see "Promotion of the inputs of service actions" in `Lake.Build.RemoteExec`): runs its own action
on the service, its imports and plugins promoted first (`Module.remoteRunRequest`, `remoteHead`), and materializes the
outputs over its files (`Module.promoteUnder`). A promotion is a compile on the service, so it pins first and every key
it uses (the input lock, the restore of another process's promotion, the trace, the Lake cache entry, the `-o` entry)
binds the pin's runtime and launcher, as its compile's identity does. A compile that exits with 78 or returns a trace of
another runtime pins again and runs again past the action cache, at most `runtimeProbeAttempts` times; after the last
refusal the promotion runs once unpinned and records nothing (`RuntimeRequirement.unpinned`): a refusal may cost reuse,
never a build.
-/
partial def Module.promote (mod : Module) (s : RemoteSession) (incompatibleSetup? : Option ModuleSetup := none) :
    JobM (Except PromotionError ModuleService) := do
  let some presetup ← (← mod.presetup.fetch).wait?
    | return .error (.failed s!"{mod.name}: its setup failed")
  let mut stale? : Option Nat := none
  for _ in [0:runtimeProbeAttempts] do
    let pin ← match ← (match stale? with | some e => mod.repinRuntime s e | none => mod.pinnedRuntime s) with
      | .ok pin => pure pin
      | .error e => return .error e
    match ← mod.promoteUnder presetup s incompatibleSetup? (.pinned pin) (skipCache := stale?.isSome) with
    | .error (.runtime _) => stale? := some pin.epoch
    | r => return r
  logInfo s!"{mod.name}: no worker of the build service ran its promotion under the pinned runtime in \
    {runtimeProbeAttempts} attempts, so it runs once without the runtime pin, and nothing of it is recorded"
  mod.promoteUnder presetup s incompatibleSetup? (.unpinned "the promotion after the runtime bound") (skipCache := true)

/--
One promotion of the module with the runtime requirement `req` (`Module.promote`). The `.hash` files, the trace and the
Lake cache entry (`cacheRemoteOutputs`) then follow the service's bytes, with the service's record, the trace and the
entry under the hash of the module's inputs after their promotion (`Module.retrace`), all keyed under `req`'s pin; the
old `.ltar` (packed from the old outputs) and the trace of a `--no-build` run go. Outputs whose promoted inputs' hash
cannot be established are untraced (`ModuleOutputArtifacts.untraced`): they replace the local files but get no trace,
cache entry or archive. When the old `.ltar` existed or the build writes `-o` mappings, the archive of traced outputs is
packed again, and the module's `-o` entry, which its `irArts` job wrote before any promotion of the module
(`trackOutputsIfEnabled`), becomes the hash of the trace mapped to that archive (`Module.notePromoted`). The run, the
materialize and the writes hold the input lock of the module's input under the pin's key, which the module's build takes
(`promotionRun`); under it, a cache entry that has the service's record (another process promoted the module under that
pin) is restored instead, with no request (`Module.restorePromoted?`), unless `incompatibleSetup?` supplies the setup
because the previous outputs failed validation (`Module.serviceFor`). The module's job wrote its one line already, and
the promotion replays none of Lean's messages and counts in no statistic. When the module's source changed since the
build hashed it (`Module.sourceChanged?`), the run may have read the new source, so the promotion fails with that message
and writes nothing. With `req` unpinned, the run neither reads nor fills the action cache and nothing of it is recorded:
no trace, no Lake cache entry, no store entry, no `-o` entry; the build uses its record and outputs only.
-/
partial def Module.promoteUnder (mod : Module) (presetup : ModulePreSetup) (s : RemoteSession)
    (incompatibleSetup? : Option ModuleSetup) (req : RuntimeRequirement) (skipCache : Bool) :
    JobM (Except PromotionError ModuleService) := do
  let msg (what : String) := s!"promoting {mod.name}: {what}"
  -- Every key of the promotion binds the requirement's runtime and launcher (an unpinned one, no measured runtime)
  let presetup := match req with
    | .pinned pin => presetup.withRuntime (some pin.runtime.hex) (some pin.launcher.sha256.hex)
    | .unpinned _ => presetup.withRuntime none
  -- The restore of another process's promotion looks under the key of a compile that read only its handed inputs (a
  -- known empty record): a promotion whose compile read a file the client staged has no Lake cache entry
  -- (`ModuleOutputArtifacts.cacheIfKnown`), so its module goes to the service. The input lock and the request stay
  -- those of the module's input before the promotion. An unpinned promotion restores nothing
  let handedOnly := presetup.withReads {} none
  let request ← IO.mkRef ({} : ModuleRequestInputs)
  let restore? : Option (JobM (Option ModuleService)) := match incompatibleSetup?, req.recordable? with
    | none, some grant => some do
      let r ← mod.withPublicationLock <| mod.restorePromoted? s grant (← mod.retrace handedOnly s)
      if let some {record? := some record, promoted? := some arts} := r then
        mod.registerServiceReplay s record (pure presetup) req (some arts)
      return r
    | _, _ => none
  -- A retry after a refused compile goes past the action cache, where that compile's result may sit under the same
  -- action; an unpinned run neither reads nor fills it
  let request' (byPath : Array (RemoteExec.Digest × FilePath)) :
      JobM (Except PromotionError (Json × Array (RemoteExec.Digest × FilePath))) := do
    match ← mod.serviceRequest presetup s incompatibleSetup? req (inputs? := some request) byPath with
    | .ok (params, digests) =>
      let params := if skipCache then params.setObjVal! "skipCacheLookup" (true : Json) else params
      let params := if req.records then params else params.setObjVal! "doNotCache" (true : Json)
      return .ok (params, digests)
    | .error e => return .error e
  let requiresRuntime := req.records
  promotionRun s msg mod.pkg (s.mixTimeout presetup.trace).hash request' restore? (requiresRuntime := requiresRuntime) fun result => do
  checkPromotionCanceled
  if let some changed ← mod.sourceChanged? presetup then
    return .error (.failed (msg
      s!"{changed}; the promotion wrote nothing (build again to compile the current version)"))
  let record ← match mod.resultRecord presetup result with
    | .ok record => pure record
    | .error why => return .error (.failed (msg why))
  mod.withPublicationLockUntil fun published => do
  let needsArchive := (← mod.ltarFile.pathExists) || (← Internal.getOutputsRef? mod.pkg).isSome
  let retraced ← mod.retraceInputs handedOnly s
  let held ← if s.cfg.lazy && !needsArchive && retraced.isOk && req.records then
      match ← mod.heldOutputHashes s record (retraced.toOption.getD presetup.trace).hash .missing
          (rerunLost := false) with
      | .error e => return .error e
      | .ok held => pure (held.getD {})
    else pure {}
  let files := (mod.serviceFiles record).filter fun (ext, _, _) => !(held.contains ext)
  let oldLog := (← readTraceFile mod.traceFile).log
  let hadLtar ← mod.ltarFile.pathExists
  checkPromotionCanceled
  removeFileIfExists mod.traceFile
  mod.clearOutputArtifacts
  removeFileIfExists mod.serviceReadsFile
  let epoch ← remoteEpoch
  if let .error e ← materializeFiles s epoch (files.map fun (_, file, o) => (o.digest, file, o.executable)) then
    return .error (.ofError e epoch (msg s!"materializing failed: {e.message}"))
  -- The returned question trace must name the pinned runtime before anything of the compile is stored or published; a
  -- compile that was to write one and returned none fails the check too
  if let some p := req.pin? then
    let wantsTrace := record.outputs.contains "qtrace" || (← request.get).spec?.isSome
    if wantsTrace then
      let ok ← if record.outputs.contains "qtrace" then traceRunsUnder mod.qtraceFile p else pure false
      unless ok do
        for (_, file, _) in files do
          removeFileIfExists file
        return .error (.runtime (msg s!"its compile ran under another runtime than the pinned {p.runtime.hex}, or \
          returned no question trace"))
  let (checked, _) ← checkServiceOutputs s mod.pkg mod.name.toString files (inPromotion := true)
  let inputs ← request.get
  let byPath := {presetup with libFiles := presetup.libFiles.filter (!inputs.digestLibs.contains ·.1)}
  let reads ← mod.withHandedUnchanged byPath inputs.changed? (← mod.serviceReads inputs.handed)
  if req.records then reads.save mod.readsFile
  let promoted := presetup.withReads reads (← reads.trace? (← usageReadRoots))
  let (arts, depTrace) ← mod.finishRemoteArtifacts promoted s record held checked
  -- An unpinned promotion is recorded nowhere (`untraced`, no COMPILE.json for a store entry)
  let arts := if req.records then arts.cacheIfKnown reads else {arts with untraced := true}
  let missing := if arts.untraced then (mod.serviceFiles record).filter fun (ext, _, _) => held.contains ext else #[]
  if !missing.isEmpty then
    let epoch ← remoteEpoch
    if let .error e ← materializeFiles s epoch (missing.map fun (_, file, o) => (o.digest, file, o.executable)) then
      return .error (.ofError e epoch (msg s!"materializing failed: {e.message}"))
  let arts ← if !missing.isEmpty then do
      let (checked, _) ← checkServiceOutputs s mod.pkg mod.name.toString missing (inPromotion := true)
      let materialized ← mod.computeArtifacts presetup.isModule presetup.postponeCompile
        (remote? := some record) (checked := checked)
      pure {materialized with untraced := true}
    else pure arts
  -- Past this check the owner finishes publishing the result, even if the build is canceled.
  checkPromotionCanceled
  let grant? := req.recordable?
  let arts ← mod.noteServiceRecords (grant?.bind fun grant => inputs.spec?.map (grant, ·)) reads oldLog
    (files.map fun (_, file, out) => (out.digest, file)) arts
  let arts ← match grant? with
    | some grant => if arts.untraced then pure arts else do
      mod.saveServiceTrace grant depTrace arts oldLog record
      mod.cacheRemoteOutputs grant promoted depTrace.hash arts record (inPromotion := true)
    | none => pure arts
  published
  mod.clearRecordRejection s record
  -- An unpinned promotion still ends as a promotion (its importers take its outputs), with no `-o` entry
  let arts ← mod.notePromoted depTrace hadLtar grant? arts
  mod.registerServiceReplay s record (pure presetup) req (some arts)
  return .ok {record? := some record, promoted? := some arts}

/-- The `run` request of the module's action with its head (`remoteHead`, `Module.remoteRunRequest`), and each input
that it takes by digest with its local path. An import's file whose digest is one of `byPath` goes by path; a plugin or
dynlib of the head that the request takes by digest stays so. `req` is what the compile requires of its runtime, with no
default (`RuntimeRequirement`). -/
partial def Module.serviceRequest (mod : Module) (presetup : ModulePreSetup) (s : RemoteSession)
    (setup? : Option ModuleSetup) (req : RuntimeRequirement)
    (inputs? : Option (IO.Ref ModuleRequestInputs) := none)
    (byPath : Array (RemoteExec.Digest × FilePath)) :
    JobM (Except PromotionError (Json × Array (RemoteExec.Digest × FilePath))) := do
  match ← remoteHead presetup s with
  | .ok head => do
    checkPromotionCanceled
    mod.remoteRunRequest presetup head s setup? req (inputs? := inputs?) byPath
  | .error e => return .error e

/--
The exact module-compile `run` request (contract C2.1): relative paths, `setup.json` inline, the toolchain as a
platform property, and the plugins and dynlibs of `head`. Each workspace import goes in with the outputs that its
service record describes (`Module.serviceFor`, which promotes an import that has none first), so that no local output
is an input: each of its files by the digest and executable bit of its output in that record, as `head` takes a
plugin, and by path when the record holds no such output or the digest is one of `byPath` (an input that the service
lost, `remakeLost`). The names in the input root, and so the action, are the same either way. The source goes by path,
in the input root under two names when they differ: first `src/<Module/Path>.lean` (`remoteClientSrcPath`), by which
the client finds the module's root and its declarations, then its path relative to the package's directory
(`remoteSrcPath`), which `lean` is handed with a leading `./`, so that `Core.Context.fileName` is a local compile's.
Returns the request and the inputs that it takes by digest, each with its local path. It fails when one of its names in
the input root is absolute or has a `..` component (`checkInputRootNames`), which a module's or a package's name can
make.

This is the one place that builds a module compile's argv and environment. `lean` with its arguments starts through
Lake's static launcher (`RemoteExec.launch`), staged as an executable input whose bytes must be the ones the build
hashed, with the one declared environment (`remoteLeanEnv`, and `LEAN_PATH`) as NAME=VALUE arguments: the worker's own
variables never reach the compile, and the request passes no variable any other way (its `env` is empty, and reclient
would rewrite a variable whose value is a path under the exec root). The launcher writes the messages and digests
sidecars. With `req` pinned (`RuntimeRequirement.pinned`), `lean` gets `--require-runtime=R` before every other option,
so R is part of the action digest and `lean` refuses another runtime before any code of the compile runs. The
COMPILE.json whose identity the records name has that runtime and the launcher's SHA-256 (`CompileSpec.launcher?`);
with no launcher Lake sends no compile (`remoteLauncher`).
-/
partial def Module.remoteRunRequest (mod : Module) (presetup : ModulePreSetup) (head : RemoteHead)
    (s : RemoteSession) (setup? : Option ModuleSetup) (req : RuntimeRequirement)
    (inputs? : Option (IO.Ref ModuleRequestInputs) := none)
    (byPath : Array (RemoteExec.Digest × FilePath)) :
    JobM (Except PromotionError (Json × Array (RemoteExec.Digest × FilePath))) := do
  let pin? := req.pin?
  let setup ← setup?.getDM (mkModuleSetup mod presetup)
  let mut selectedArts := setup.importArts
  let mut importArts := setup.importArts.filter fun _ a => a.origin? == some .toolchain
  let mut importPaths : Array (FilePath × String) := #[]
  let mut importDigests : Array (FilePath × String × RemoteExec.RecordOutput) := #[]
  let mut importPackages : Std.HashSet String := {}
  for (n, a) in setup.importArts do
    if a.origin? == some .toolchain then continue
    let some imp ← findModule? n | continue
    let service ← match ← imp.serviceFor s with
      | .ok service => pure service
      | .error e => return .error e
    let a := (service.promoted?.map (·.importArtifacts a)).getD a
    selectedArts := selectedArts.insert n a
    let row := rewriteImportArt imp a service.record?
    importArts := importArts.insert n {row.arts with origin? := a.origin?}
    importPaths := importPaths ++ row.files
    importDigests := importDigests ++ row.digests
    let pkgName := remotePackageName imp.pkg
    if pkgName != remotePackageName mod.pkg then importPackages := importPackages.insert pkgName
  let newSetup : ModuleSetup := {setup with
    importArts
    dynlibs := head.dynlibs.map FilePath.mk
    plugins := head.plugins.map fun p => Lean.Plugin.ofFilePath (FilePath.mk p)}
  let setupJson := (toJson newSetup).compress
  let srcRel := remoteNeutralSrcPath mod
  let some sourceArg := pathBelow? mod.pkg.dir.normalize presetup.srcFile.normalize
    | return .error (.failed s!"{mod.name}: source {presetup.srcFile} is outside its package root")
  let aliases := if sourceArg == srcRel then #[] else #[(sourceArg, srcRel)]
  let srcRels := #[srcRel] ++ aliases.map (·.1)
  let setupRel := (Lean.modToFilePath "setup" mod.name "json").toString
  -- Lake's static launcher: the pin's, so the compile runs the launcher its identity names, else this build's; with none
  -- Lake sends no compile, and nothing stands in for it (`remoteLauncher`)
  let launcher ← match pin? with
    | some pin => pure pin.launcher
    | none => match ← remoteLauncher s with
      | .ok l => pure l
      | .error e => return .error (.failed s!"{mod.name}: {e}")
  let sidecars := #[remoteLibPath mod "messages", remoteLibPath mod "digests.json"]
  let oleanRel := remoteLibPath mod "olean"
  let ileanRel := remoteLibPath mod "ilean"
  let cRel := remoteIrPath mod "c"
  let bcRel := remoteIrPath mod "bc"
  let hasLLVM := Lean.Internal.hasLLVMBackend ()
  -- As `compileLeanModule` (`Build/Actions.lean`): code generation is postponed only for a module.
  let postpone := presetup.isModule && presetup.postponeCompile
  let mut argv := #[s!"{head.sysroot}/bin/lean"]
  -- The pinned runtime, before every other option: in the action digest, and checked before any code runs
  if let some pin := pin? then
    argv := argv.push s!"--require-runtime={pin.runtime.hex}"
  argv := argv ++ mod.weakLeanArgs ++ mod.leanArgs
  argv := argv.push (mod.sourceName presetup.srcFile).toString
  argv := argv ++ #["-o", oleanRel, "-i", ileanRel]
  unless postpone do
    argv := argv ++ #["-c", cRel]
  if hasLLVM then
    argv := argv ++ #["-b", bcRel]
  -- Every compile writes its read record, as a local one does (`Module.buildLean`): at a fixed name in the input root, a
  -- declared output (`serviceReadsName`). The record leaves out the header's loads of the import artifacts the
  -- request hands (`--reads-handed`, the setup's `importArts`): the action's input digests hold their bytes, and Lake
  -- keys such a load by its name (`ModuleReads.classify`)
  argv := argv ++ #["--setup", setupRel, "--json", s!"--reads={serviceReadsName}", "--reads-handed"]
  -- Its question records too, as a local compile's (`Module.buildLean`), bound to the identity of the compile this
  -- machine would run on the pinned runtime through this launcher (`Module.usageSpec`): the service's setup differs
  -- from it in paths only, which the identity leaves out; a compile whose COMPILE.json the build cannot make writes none
  let spec? := (← mod.usageSpec presetup {setup with importArts := selectedArts} head.digestInputs
    pin?).toOption.map ({· with launcher? := some launcher.sha256})
  let qRels := #["qtrace", "qcontrib", "qtimes"].map (remoteLibPath mod)
  if let some spec := spec? then
    argv := argv ++ #[s!"--qtrace={qRels[0]!}", s!"--qcontrib={qRels[1]!}", s!"--qtimes={qRels[2]!}",
      s!"--qtrace-identity={(Lake.Usage.compileIdentity spec).hex}"]
  let mut outs := #[oleanRel, ileanRel] ++ sidecars
  if presetup.isModule then
    outs := outs ++ #[remoteLibPath mod "olean.server", remoteLibPath mod "olean.private"]
    unless postpone do
      outs := outs ++ #[remoteLibPath mod "ir.sig", remoteLibPath mod "ir"]
  unless postpone do
    outs := outs.push cRel
  if hasLLVM then
    outs := outs.push bcRel
  outs := outs.push serviceReadsName
  if spec?.isSome then
    outs := outs ++ qRels
  outs := outs.qsort (fun a b => compare a b == .lt)
  -- The files of the library's `needs` under the package's directory that compile-time code may read, exactly as the
  -- key took them (`ModulePreSetup.neededFiles`: one absent then is not staged), at their paths relative to that
  -- directory, as the source is: a read of one by the name a local compile uses (`lean` runs in the package's
  -- directory) finds it in the input root
  let needed := presetup.neededFiles.filterMap fun (p, h?) =>
    let rel := remoteSrcPath mod p
    if h?.isNone || (FilePath.mk rel).isAbsolute || rel.startsWith ".." || srcRels.contains rel
      then none else some (p, rel)
  let inputs := #[(presetup.srcFile, srcRel)] ++ importPaths ++ needed
  let inputDirs := presetup.neededListings.filterMap fun (p, names?) =>
    if names?.isNone then none else pathBelow? mod.pkg.dir.normalize p.normalize
  let digestInputs := importDigests ++ head.digestInputs
  let names := (inputs ++ head.inputFiles).map (·.2) ++ digestInputs.map (·.2.1) ++
    aliases.map (·.1) ++ inputDirs ++ #[setupRel, RemoteExec.launcherRel] ++ outs
  let plain ← match checkInputRootNames mod.name.toString names with
    | .error e => return .error e
    | .ok plain => pure plain
  let inputsJson := #[launcher.inputJson] ++ inputs.map (fun (path, rel) => remoteInputByPath rel path) ++
    head.inputFiles.map (fun (path, rel) =>
      Json.mkObj [("rel", rel), ("path", path.toString), ("executable", toJson false)]) ++
    digestInputs.map fun (_, rel, o) =>
      if let some (_, localPath) := byPath.find? (·.1 == o.digest) then
        -- Repairing a missing CAS blob must preserve the virtual input's mode and Action key.
        Json.mkObj [("rel", rel), ("path", localPath.toString), ("executable", toJson false),
          ("expectedDigest", toJson o.digest)]
      else
        remoteInputByDigest rel o
  -- What the request hands the action, by its name in the input root (`Module.serviceReads`)
  if let some ref := inputs? then
    let handed : ServiceHanded := {
      names := (inputs ++ head.inputFiles).map (fun (path, rel) => (rel, path)) ++
        #[(RemoteExec.launcherRel, launcher.path)] ++
        digestInputs.map (fun (path, rel, _) => (rel, path)) ++ #[(setupRel, mod.setupFile)] ++
        aliases.map (fun (rel, _) => (rel, presetup.srcFile)) ++
        mod.remoteOutputFiles.toArray.map (fun (rel, _, path) => (rel, path))
      imports := importPaths.map (·.2) ++ importDigests.map (·.2.1)
      sources := srcRels
      outputs := outs
      sysroot := head.sysroot
      plain := plain && mod.remoteOutputFiles.toArray.all fun (rel, _, _) => inputRootNameKind rel == .plain
    }
    let digestLibs := head.digestInputs.map (·.1)
    let byPath := {presetup with libFiles := presetup.libFiles.filter (!digestLibs.contains ·.1)}
    ref.set {handed, spec?, digestLibs, changed? := ← byPath.handedChanged?}
  let files := #[Json.mkObj [("rel", setupRel), ("contents", setupJson)]]
  let leanPath := String.intercalate ":" <| s!"lib/{remotePackageName mod.pkg}" ::
    (importPackages.toArray.qsort (· < ·)).toList.map ("lib/" ++ ·)
  -- The one declared environment (`remoteLeanEnv`) with `LEAN_PATH`, set by the shared launcher around the assembled
  -- command: the worker's own variables never reach the compile, and the request passes no variable any other way
  let env := #[("LEAN_PATH", leanPath)] ++ (← remoteLeanEnv head.sysroot)
  let fields : List (String × Json) := [
    ("argv", (toJson (RemoteExec.launch env (some (sidecars[0]!, sidecars[1]!)) argv) : Json)),
    ("env", Json.mkObj []),
    ("inputAliases", toJson aliases),
    ("inputDirs", toJson inputDirs),
    ("outputs", (toJson outs : Json)),
    ("discardOutputs", toJson sidecars),
    ("platform", s.platformJson mod.name.toString),
    ("timeoutSecs", (toJson s.cfg.timeoutSecs : Json)),
    ("mnemonic", "LeanModule"),
    ("target", mod.name.toString)]
  let params := Json.mkObj (("inputs", Json.arr inputsJson) :: ("files", Json.arr files) :: fields)
  checkPromotionCanceled
  return .ok (params, digestInputs.map fun (file, _, o) => (o.digest, file))

/--
Runs the action of `record` again to recover the lost blob `digest`, with the runtime requirement `req` of the compile
that made the record: the same request, so the same action, whose outputs must be the record's. A pinned replay that
ran under another runtime than its pin (exit 78) says nothing about the record: it runs again, past the action cache,
up to `runtimeProbeAttempts` times in all (a refusal may cost reuse, never a build); refused every time, the record
stays and the replay fails as a refusal. An unpinned one (the record of a compile after the runtime bound) neither
reads nor fills the action cache, as that compile did not. A replay with other outputs retires the record.
-/
partial def Module.replayServiceRecord (mod : Module) (s : RemoteSession) (record : RemoteExec.Record)
    (presetup : JobM ModulePreSetup) (req : RuntimeRequirement) (digest : RemoteExec.Digest)
    (line? : Option ModuleLine := none) : JobM (Except PromotionError Unit) := do
  let presetup ← presetup
  let runOnce : JobM (Except PromotionError RemoteExec.RunResult) := do
    let (epoch, answer) ← match ← runRetryingLost s (fun lost => ofJobK (JobK.lift do
        return (← mod.serviceRequest presetup s none req (byPath := lost)).map fun (params, inputs) =>
          let params := params.setObjVal! "skipCacheLookup" (true : Json)
          (if req.records then params else params.setObjVal! "doNotCache" (true : Json), inputs))) with
      | .ok answer => pure answer
      | .error e => return .error e
    match answer with
    | .ok result =>
      recordRemoteModule result.cached
      return .ok result
    | .error e =>
      unless e.code == .unavailable do
        if let some line := line? then line.outcome.set (.ofError e)
      if e.code == .timeout then recordRemoteModule false
      return .error (.ofError e epoch s!"rebuilding {mod.name}: {e.message}")
  let mut result? : Option RemoteExec.RunResult := none
  for _ in [0:runtimeProbeAttempts] do
    let r ← match ← runOnce with
      | .ok r => pure r
      | .error e => return .error e
    result? := some r
    unless req.pin?.isSome && r.exitCode == 78 do break
  let some result := result? | return .error (.failed s!"{mod.name}: recovering {digest}: no replay ran")
  if req.pin?.isSome && result.exitCode == 78 then
    return .error (.runtime s!"{mod.name}: recovering {digest}: its original action ran under another runtime than \
      the one it requires (exit code 78) in {runtimeProbeAttempts} attempts; the record stays")
  let run := RemoteOutcome.ofRun result
    (result.outputs.filterMap fun r => (mod.remoteOutputFiles.find? (·.1 == r.rel)).map fun (_, ext, _) =>
      (ext, r.digest))
  if let some line := line? then line.outcome.set (run.asError "materialize")
  let replayed := (mod.resultRecord presetup result).toOption
  unless result.exitCode == 0 && replayed.any (sameServiceOutputs record) do
    mod.retireRecord record
    return .error (.failed s!"{mod.name}: cannot recover {digest} from its original build-service action; \
      run `lake build +{mod.name}`")
  if let some line := line? then line.rerun.set (some run)
  return .ok ()

/--
Registers the producers of the blobs of `record` (`registerModuleBlobProducers`): a held keep's, or a replay of the
record's action with `req`, the runtime requirement of the compile that made it (its pin, which the replay sends again,
so that the replay is that action).
-/
partial def Module.registerServiceReplay (mod : Module) (s : RemoteSession) (record : RemoteExec.Record)
    (presetup : JobM ModulePreSetup) (req : RuntimeRequirement) (arts? : Option ModuleOutputArtifacts := none) :
    JobM Unit := do
  let readable ← mod.pkg.isArtifactCacheReadable
  let paths := (mod.serviceFiles record).flatMap fun (ext, file, out) =>
    let art? := arts?.bind (·.find? ext)
    let descr? := if readable then art?.map (·.descr) else none
    let files := #[(file, out.digest, descr?)]
    match art? with
    | some art => if art.path == file then files else files.push (art.path, out.digest, descr?)
    | none => files
  let replay : BlobReplay := match arts?.bind (·.heldEntry?) with
    | some name => mod.heldKeepReplay record name
    | none => {action := record.action, run := fun digest => mod.replayServiceRecord s record presetup req digest}
  registerModuleBlobProducers paths replay

end

/-- The outputs of a module that a service action made (`Module.buildRemote`): their artifacts, the
service's record of them, the module's line, and the trace of the module's inputs after the request promoted them
(`Module.retrace`). -/
structure RemoteBuild where
  arts : ModuleOutputArtifacts
  record : RemoteExec.Record
  outcome : RemoteOutcome
  depTrace : BuildTrace
  /-- The right to record this result (`Recordable`): only a pinned compile's has it. -/
  recordable? : Option Recordable

instance : ToOutputJson RemoteBuild := ⟨(ToOutputJson.toOutputJson ·.arts)⟩

/--
The build action of `fetchRemote`: `run` the module's action, replay Lean's output and fail on a bad
exit, as a local compile does, then materialize the outputs and hash them, and compute the module's trace
again from its inputs after their promotion (`Module.finishRemoteArtifacts`). The request's imports and
plugins that have no service record are promoted first, and an input that the service lost is made
again or sent by path (`runRetryingLost`). A request that answers `UNAVAILABLE`, or a promotion whose request does,
leaves through `remoteUnavailable`. The service's result counts once, when it is the
module's: before Lean's output fails the module (a compile that failed on the service was executed
there), once the outputs are here, or before `materialize` fails for another reason; not when the
fallback is about to compile the module instead, or the module sends its request again
(`retryWhileUnavailable`). Each step sets the line the module writes if it fails there (`outcome`).

`req` is what the compile requires of its runtime (`RuntimeRequirement`), with no default. Pinned, the compile requires
the build's pinned runtime (`Module.remoteRunRequest`): a compile that exits with 78 (`lean --require-runtime`'s code for
another runtime, or the code's own), or whose returned question trace names another runtime or is missing
(`traceRunsUnder`), leaves with nothing published (`ServiceAttempt.repin?`), and the job pins again and decides the
module again (`Module.fetchRemote`). Unpinned (the compile after the runtime bound), the request neither reads nor fills
the action cache, and the result has no right to be recorded (`RemoteBuild.recordable?`): no store entry, no saved trace
and no Lake cache entry (`untraced`). A retry after a refused compile sends its request past the action cache
(`skipCache`), where a failed result of the same action may sit.

The outputs, records and trace are published as one unit, as a local compile's are (`Module.buildLean`): once the run
returned, the action takes the module's publication lock (`Module.lockPublication`) into `lock`, which the caller
releases after `buildAction` has written the trace; the old trace goes first (on a successful run), then the old
outputs and records, and the new ones are written: a kill at any point leaves no trace that describes other outputs.
-/
def Module.buildRemote (mod : Module) (presetup : ModulePreSetup) (s : RemoteSession)
    (outcome : IO.Ref RemoteOutcome) (attempt : ServiceAttempt) (setup? : Option ModuleSetup)
    (lock : IO.Ref (Option IO.FS.Handle)) (req : RuntimeRequirement) (skipCache := false) :
    JobK ρ RemoteBuild := do
  let pin? := req.pin?
  let grant? := req.recordable?
  let noCache := grant?.isNone
  let pos ← getLogPos
  outcome.set (.error "request")
  let request ← IO.mkRef ({} : ModuleRequestInputs)
  let runRequest (skip : Bool) : JobK ρ (Nat × Except RemoteExec.Error RemoteExec.RunResult) := do
    let answer ← runRetryingLost s (fun byPath => ofJobK (JobK.lift do
      let answer ← mod.serviceRequest presetup s setup? req (inputs? := some request) byPath
      -- With `noCache` (the unpinned compile after the runtime bound) the compile neither reads nor fills the action
      -- cache (the probe's form)
      let answer := if noCache then
        answer.map fun (params, inputs) =>
          ((params.setObjVal! "skipCacheLookup" (true : Json)).setObjVal! "doNotCache" (true : Json), inputs)
      else answer
      return if skip then
        answer.map fun (params, inputs) => (params.setObjVal! "skipCacheLookup" (true : Json), inputs)
      else answer))
    match answer with
    | .ok answer => pure answer
    | .error e => e.leave s outcome attempt pos
  let (runEpoch, r) ← runRequest skipCache
  let result ← match r with
    | .ok r => pure r
    | .error e => leaveRunError s outcome attempt pos runEpoch mod.name.toString recordRemoteModule e
  -- A compile under another runtime than the pinned one, or one whose own code exited with 78: nothing of it is
  -- published, and the job pins again (`Module.fetchRemote`)
  if let (some _, some repin) := (pin?, attempt.repin?) then
    if result.exitCode == 78 then
      repin.set true
      throw pos
  let counted ← IO.mkRef result.cached
  try
    let record ← match mod.resultRecord presetup result with
      | .ok record => pure record
      | .error why =>
        outcome.set ((RemoteOutcome.ofRun result #[]).asError "undeclared-output")
        error why
    let describe (result : RemoteExec.RunResult) (record : RemoteExec.Record) :=
      RemoteOutcome.ofRun result (record.outputs.toList.toArray.map fun (ext, o) => (ext, o.digest))
    outcome.set (describe result record)
    lock.set (some (← mod.lockPublication))
    let savedTrace ← readTraceFile mod.traceFile
    let retained ← if s.cfg.lazy && result.cached && result.exitCode == 0 then do
        let some old := savedTrace.remote? | pure #[]
        if old.action != record.action || (← mod.recordRejected (some old)) then pure #[] else
          (mod.requiredOutputFiles presetup.isModule presetup.postponeCompile).filterM fun (ext, file) => do
            let some o := old.outputs.get? ext | return false
            let some next := record.outputs.get? ext | return false
            return o.digest == next.digest && o.executable == next.executable && (← file.pathExists)
      else pure #[]
    let clear : IO Unit := do
      removeFileIfExists mod.traceFile
      mod.clearOutputArtifacts (retained.map (·.2))
      removeFileIfExists mod.serviceReadsFile
    if result.exitCode != 0 then
      if let .error e ← clear.toBaseIO then
        logWarning e.toString
      withLogErrorPos <| logLeanOutput result.stdout result.stderr result.exitCode (mod.sourceName presetup.srcFile)
    else
      clear
    outcome.set ((describe result record).asError "materialize")
    let metadata (record : RemoteExec.Record) := (mod.serviceFiles record).filter fun (ext, _, _) =>
      (mod.outputPartFile? ext).isNone
    let fetchMetadata (record : RemoteExec.Record) : JobK ρ (Except RemoteExec.Error RemoteExec.MaterializeResult) := do
      materializeFiles s (← remoteEpoch) ((metadata record).map fun (_, file, o) => (o.digest, file, o.executable))
    let first ← fetchMetadata record
    let (result, record, fetched) ← match first with
      | .error e =>
        let lost := (e.code == .notFound && e.missing.isEmpty) ||
          (metadata record).any (fun (_, _, out) => isLostBlob e out.digest)
        if !lost then pure (result, record, first) else do
          let (epoch, answer) ← runRequest true
          let next ← match answer with
            | .ok next => pure next
            | .error e => leaveRunError s outcome attempt pos epoch mod.name.toString (fun _ => pure ()) e
          -- A replay of a pinned action that ran under another runtime says nothing of the record: the job pins again
          if pin?.isSome && next.exitCode == 78 then
            if let some repin := attempt.repin? then
              repin.set true
              throw pos
            outcome.set (.error "runtime")
            error s!"{mod.name}: the replay of its build-service action ran under another runtime than it requires"
          let some nextRecord := (mod.resultRecord presetup next).toOption
            | error s!"{mod.name}: the build service returned an invalid record on replay"
          counted.set next.cached
          unless next.exitCode == 0 && sameServiceOutputs record nextRecord do
            mod.retireRecord record
            error s!"{mod.name}: the original build-service action returned different outputs on replay"
          pure (next, nextRecord, ← fetchMetadata nextRecord)
      | .ok _ => pure (result, record, first)
    let run := describe result record
    if let .error e := fetched then
      if e.code == .unavailable then remoteUnavailable s outcome attempt pos (← remoteEpoch) e.message
      error s!"materializing {mod.name}'s service records failed: {e.message}"
    -- The returned question trace must name the pinned runtime before anything of the compile is stored or kept; a
    -- compile that was to write one and returned none fails the check too
    if let some pin := pin? then
      let wantsTrace := record.outputs.contains "qtrace" || (← request.get).spec?.isSome
      if result.exitCode == 0 && wantsTrace then
        let ok ← if record.outputs.contains "qtrace" then traceRunsUnder mod.qtraceFile pin else pure false
        unless ok do
          for (_, file, _) in metadata record do
            removeFileIfExists file
          if let some repin := attempt.repin? then
            repin.set true
            throw pos
          outcome.set (run.asError "runtime")
          error s!"{mod.name}: the build service's compile ran under another runtime than the pinned \
            {pin.runtime.hex}, or returned no question trace, so nothing of it is kept"
    withLogErrorPos <| logLeanOutput result.stdout result.stderr result.exitCode (mod.sourceName presetup.srcFile)
    mod.registerServiceReplay s record (pure presetup) req
    let held ← if s.cfg.lazy then do
        let inputHash := ((← mod.retraceInputs presetup s).toOption.map (·.hash)).getD (← getTrace).hash
        match ← mod.heldOutputHashes s record inputHash savedTrace with
        | .ok hashes? => pure (hashes?.getD {})
        | .error e => e.leave s outcome attempt pos
      else pure {}
    let held := retained.foldl (fun hashes (ext, _) => hashes.erase ext) held
    let files := (mod.serviceFiles record).filter fun (ext, _, _) => !(held.contains ext)
    unless ← materializeHeldFiles? s mod.name.toString
        (files.filterMap fun (ext, file, o) =>
          if (mod.outputPartFile? ext).isNone || retained.any (·.1 == ext) then none
          else some (o.digest, file, o.executable))
        (inAction? := some (outcome, attempt, pos)) do
      remoteUnavailable s outcome attempt pos (← remoteEpoch)
        s!"the build service did not supply {mod.name}'s outputs"
    let (checked, _) ← checkServiceOutputs s mod.pkg mod.name.toString files
    outcome.set (run.asError "source-changed")
    mod.checkSourceUnchanged presetup
    outcome.set (run.asError "materialize")
    let inputs ← request.get
    let byPath := {presetup with libFiles := presetup.libFiles.filter (!inputs.digestLibs.contains ·.1)}
    let reads ← mod.withHandedUnchanged byPath inputs.changed? (← mod.serviceReads inputs.handed)
    reads.save mod.readsFile
    let presetup := presetup.withReads reads (← reads.trace? (← usageReadRoots))
    let (arts, depTrace) ← mod.finishRemoteArtifacts presetup s record held checked
    -- A compile with no right to be recorded (one past the runtime bound, made without the pin: `Module.fetchRemote`)
    -- gives this build its outputs only: no store entry (no COMPILE.json binds it), no saved trace, no Lake cache entry
    -- and no publication (`untraced`)
    let arts := (arts.cacheIfKnown reads)
    let arts := if grant?.isNone then {arts with untraced := true} else arts
    let arts ← mod.noteServiceRecords (grant?.bind fun grant => inputs.spec?.map (grant, ·)) reads
      ((← getLog).takeFrom pos) (files.map fun (_, file, o) => (o.digest, file)) arts
    let arts ← if arts.untraced && !held.isEmpty then do
        unless ← mod.fetchRecordedOutputs? record (held.toArray.map (·.1)) arts.descrs (some arts) do
          error s!"{mod.name}: the build service did not supply its untraced outputs"
        let localArts ← mod.computeArtifacts presetup.isModule presetup.postponeCompile (remote? := some record)
        pure {localArts with untraced := true, contribSha256? := arts.contribSha256?}
      else pure arts
    mod.clearRecordRejection s record
    return {arts, record, outcome := run, depTrace, recordable? := grant?}
  finally
    if (← attempt.why.get).isNone then recordRemoteModule (← counted.get)

/--
Whether outputs go to the service, given the record of those that the caller would use and whether they come from an
archive or carry its mark (`SavedTrace.fromArchive`, `fetchFromCache?`): with a record never; else those from an
archive or with its mark, when the build uses the service.
-/
def needServiceRecord (s : RemoteSession) (remote? : Option RemoteExec.Record) (fromArchive : Bool) : JobM Bool := do
  if remote?.isSome then return false
  if fromArchive then buildUsesService s else pure false

def Module.replayHeld? (mod : Module) (presetup : ModulePreSetup) (savedTrace : SavedTrace)
    (record : RemoteExec.Record) : JobM (Option ModuleOutputArtifacts) := do
  let some descrs := savedTrace.moduleOutputDescrs? | return none
  if ← heldEntryRetired descrs.heldEntry? then return none
  let some reads := descrs.reads? | return none
  unless (← readAtRest mod.readsFile reads.hash) matches .same _ do return none
  if let some contrib := descrs.qcontrib? then
    unless (← readAtRest mod.qcontribFile contrib.hash) matches .same _ do return none
  let editingC := !(← getTrustHash) && !(← getNoBuild) && !(← mod.pkg.isArtifactCacheWritable)
  let mut hashes : Std.TreeMap String Hash := {}
  let mut objs := #[]
  for (ext, file) in mod.requiredOutputFiles presetup.isModule presetup.postponeCompile do
    let some d := descrs.find? ext | return none
    unless d.ext == ext && record.outputs.contains ext do return none
    if ← file.pathExists then
      match ← readAtRest file d.hash with
      | .same obj => objs := objs.push (file, obj)
      | .differs => if editingC && ext == "c" then continue else return none
      | .unsettled | .unreadable => return none
    hashes := hashes.insert ext d.hash
  let arts ← mod.computeArtifacts presetup.isModule presetup.postponeCompile (remote? := some record) (held := hashes)
  return some {(arts.withObjs objs) with
    contribSha256? := descrs.contribSha256?
    qtraceSha256? := descrs.qtraceSha256?
    qtrace? := if descrs.qtraceSha256?.isSome then arts.qtrace? else none
    heldEntry? := descrs.heldEntry?
  }

def needsSharedCacheCheck (savedTrace : SavedTrace) (inputHash : Hash) : JobM Bool := do
  return (← getLakeEnv).remoteCache?.isSome && savedTrace.hasInputHash inputHash &&
    savedTrace.remote?.isNone && !savedTrace.fromRemoteCache

/--
Fetch a module's outputs from the build service (contract C5.1): replay an up-to-date trace with no request, once
`atRest` found each output the trace's bytes (`Module.outputsAtRest`), else restore them from the local Lake cache with
no request (`fromCache`). Outputs with no service record go to the service instead of a replay or a restore when
`needServiceRecord` says so. Otherwise `run` the action (`buildRemote`), write the trace and save the outputs to the
local Lake cache when the package writes it (`cacheRemoteOutputs`), both with the service's record and under the hash
of the module's inputs after the request promoted them; its `-o` entry takes that hash too (`serviceInputHashes`).
An untraced result keeps its outputs and service record for this build. The archive and cache need a trace that binds
the promoted inputs.

A service compile's outputs carry its read record in Lake's terms (`Module.serviceReads`). With only handed inputs read,
they are traced and cached under the key of the module's inputs after the request promoted them, with that known
record; a tree that has no record of the module (it never built it) looks the key with an empty record up in the Lake
cache too, after its own: a hit is an exact replay of the same service action, whose key covers every input the action
was given. A compile that read a file of the input root that Lake did not hand it (one the client staged) has a record
that is not known: its key is one no other build computes, so the next build sends the request again, and its outputs
get no Lake cache entry, so no other tree restores them without the service deciding.

Reuse runs only under the key of a pin, `keyPin?` (`fetchService`): the build's fresh pin, or the recorded one of a build
that cannot probe. The module's decision and its compile take a pin each round (`Module.pinnedRuntime`, once per build
and worker selector): a keep takes only an entry of that pin's runtime and launcher, and a compile is sent only under a
fresh pin (`RuntimeRequirement.pinned`), after `useService` settled a session that was not active. A compile that exits
with 78 or returns a trace of another runtime (`Module.buildRemote`) makes the build probe again
(`Module.repinRuntime`), re-key, decide again and send the module again past the action cache, at most
`runtimeProbeAttempts` pinned attempts in all; after the last refusal the module compiles once unpinned, and nothing of
that compile is recorded (`RuntimeRequirement.unpinned`).
-/
def Module.fetchRemote (mod : Module) (presetup : ModulePreSetup) (keyPin? : Option ServiceRuntimePin)
    (s : RemoteSession) (line : ModuleLine) (savedTrace : SavedTrace)
    (fromCache : SavedTrace → (Option RemoteExec.Record → Bool → JobM Bool) → Option (ModulePreSetup × Hash) →
      Bool → JobM (Option ModuleOutputArtifacts))
    (stamp : ModuleOutputDescrs → JobM Unit)
    (atRest : SavedTrace → JobM (Option (Array (FilePath × FileObj)))) : JobK ρ (Option ModuleOutputArtifacts) := do
  let depTrace ← getTrace
  let inputHash := depTrace.hash
  -- A replay or a restore that fails did not bring the outputs into the tree
  line.outcome.set (.error "materialize")
  -- Reuse (the shared cache, the saved trace's replay, the Lake cache restore) runs only under the key of a pin
  -- (`fetchService`); a service-mode module is never reused under the local key
  let noRestore ← getNoRestore
  let reuse : JobK ρ (Option ModuleOutputArtifacts) := do
    let some keyPin := keyPin? | return none
    let req : RuntimeRequirement := .pinned keyPin
    let shared ← if noRestore then pure false else needsSharedCacheCheck savedTrace inputHash
    if shared then
      if let some arts ← fromCache .missing (fun _ _ => pure false) none true then
        line.outcome.set ((← line.found.get).getD (.ofRecord "bucket" none))
        return some arts
    let savedTrace ← if shared then usableTrace mod (← readTraceFile mod.traceFile) else pure savedTrace
    -- The outputs are checked before the saved log is replayed, so a module that is rebuilt because
    -- an output went missing does not print its messages twice.
    let outputsHere ← mod.checkArtifactsExist presetup.isModule presetup.postponeCompile
    let traced := match savedTrace with
      | .ok data => data.depHash == inputHash
      | _ => false
    let needRecord (record? : Option RemoteExec.Record) (fromArchive : Bool) : JobM Bool := do
      if ← mod.recordRejected record? then return true
      needServiceRecord s record? fromArchive
    let finishRestore (arts : ModuleOutputArtifacts) : JobK ρ (Option ModuleOutputArtifacts) := do
      if let some record := arts.remote? then
        let replay : BlobReplay := {
          action := record.action
          run := fun digest => mod.replayServiceRecord s record (pure presetup) req digest (some line)
        }
        mod.registerServiceReplay s record (pure presetup) req (some arts)
        unless s.cfg.lazy do
          let exts := (mod.requiredOutputFiles presetup.isModule presetup.postponeCompile).map (·.1)
          unless ← mod.fetchRecordedOutputs? record exts arts.descrs (some arts) (replay? := some replay) do
            return none
      let found := (← line.found.get).getD (.ofRecord "local-cache" arts.remote?)
      line.outcome.set ((← line.rerun.get).getD found)
      return some arts
    let restore : JobK ρ (Option ModuleOutputArtifacts) := do
      line.found.set none
      if let some arts ← fromCache savedTrace needRecord none false then return ← finishRestore arts
      -- With no record of the module here, the key of a service compile of its inputs that read only what the request
      -- handed it, which a Lake cache entry of another tree's service build has
      unless (← mod.readsFile.pathExists) do
        let handedOnly := presetup.withReads {} none
        let handedTrace ← mod.retrace handedOnly s
        line.found.set none
        if let some arts ← fromCache savedTrace needRecord (some (handedOnly, handedTrace.hash)) false then
          setTrace handedTrace
          (← moduleBuildState).publication.atomically (m := BaseIO) <|
            modify fun state => {state with hashes := state.hashes.insert mod.name handedTrace.hash}
          return ← finishRestore arts
      return none
    let toService ← do
      if !outputsHere || !traced || savedTrace.fromRemoteCache then pure false
      else needRecord savedTrace.remote? savedTrace.fromArchive
    unless toService do
      if traced then
        if let some record := savedTrace.remote? then
          unless ← mod.recordRejected (some record) do
            if let some arts ← mod.replayHeld? presetup savedTrace record then
              unless s.cfg.lazy || noRestore do
                let exts := (mod.requiredOutputFiles presetup.isModule presetup.postponeCompile).map (·.1)
                let replay : BlobReplay :=
                  {
                    action := record.action
                    run := fun digest => mod.replayServiceRecord s record (pure presetup) req digest (some line)
                  }
                unless ← mod.fetchRecordedOutputs? record exts arts.descrs (some arts) (replay? := some replay) do
                  return none
              if ← savedTrace.replayCachedIfUpToDate inputHash then
                mod.registerServiceReplay s record (pure presetup) req (some arts)
                line.outcome.set ((← line.rerun.get).getD (.ofRecord "local-cache" (some record)))
                return some arts
        else if outputsHere then
          if let some objs ← atRest savedTrace then
            if ← savedTrace.replayCachedIfUpToDate inputHash then
              let arts ← mod.computeArtifacts presetup.isModule presetup.postponeCompile
              if let some descrs := savedTrace.moduleOutputDescrs? then stamp descrs
              line.outcome.set (.ofRecord "local-cache" none)
              return some {(arts.withObjs objs) with
                fromRemoteCache := savedTrace.fromRemoteCache
                contribSha256? := savedTrace.moduleOutputDescrs?.bind (·.contribSha256?)
                qtraceSha256? := savedTrace.moduleOutputDescrs?.bind (·.qtraceSha256?)
                heldEntry? := savedTrace.moduleOutputDescrs?.bind (·.heldEntry?)
              }
      unless noRestore do
        if let some arts ← restore then return some arts
    return none
  if let some arts ← reuse then return some arts
  -- The runtime the build requires of the module's compile on the service (`ServiceRuntimePin`). Each round takes a
  -- pin before it decides: a fresh one (`pinThrough`) when the session is active, else the recorded one of a build that
  -- cannot probe (`Module.unprobedPin?`), for a keep only. With no pin the module is not decided: no local-runtime
  -- decision runs for a service-mode module. A compile is sent only under a fresh pin: a round whose session is not
  -- active lets `useService` settle it (it waits, rechecks or fails as the fallback says), then probes, re-keys and
  -- decides again. A compile that exits with 78 or returns a trace of another runtime (`Module.buildRemote`) makes the
  -- build probe again (`Module.repinRuntime`), at most `runtimeProbeAttempts` pinned attempts in all
  let noBuild ← getNoBuild
  -- A probe the service did not answer leaves as a request does (`remoteUnavailable`): `wait` waits for the service and
  -- probes again, `fail` asks the service once more
  let pinThrough (stale? : Option Nat) : JobK ρ (Option (Except String ServiceRuntimePin)) :=
    retryWhileUnavailable s line.outcome fun attempt => do
      let pos ← getLogPos
      let r ← match stale? with
        | some e => mod.repinRuntime s e
        | none => mod.pinnedRuntime s
      match r with
      | .ok pin => return .ok pin
      | .error (.unavailable epoch why) => remoteUnavailable s line.outcome attempt pos epoch why
      | .error (.failed why) | .error (.runtime why) => return .error why
  -- One build action of the module on the service, with the key `presetup` makes and the runtime requirement `req`
  -- (`RuntimeRequirement`): only a result with the right to be recorded (`RemoteBuild.recordable?`, a pinned
  -- compile's) gets a saved trace and a Lake cache mapping
  let build (presetup : ModulePreSetup) (req : RuntimeRequirement) (repin? : Option (IO.Ref Bool))
      (skipCache : Bool) : JobK ρ (Option RemoteBuild) := do
    let depTrace ← getTrace
    retryWhileUnavailable s line.outcome (repin? := repin?) fun attempt => do
      let lock ← IO.mkRef (none : Option IO.FS.Handle)
      try
        let b ← Internal.buildActionK depTrace mod.traceFile
          (mod.buildRemote presetup s line.outcome attempt none lock req (skipCache := skipCache))
          (localHash? := some presetup.localTrace.hash)
          (remote? := (some ·.record)) (finalTrace := (·.depTrace))
          (saveTrace := fun b => b.recordable?.isSome && !b.arts.untraced)
        let some grant := b.recordable? | return b
        if b.arts.untraced then return b
        let arts ← mod.cacheRemoteOutputs grant presetup b.depTrace.hash b.arts b.record
        return {b with arts}
      finally
        if let some h ← lock.swap none then discard <| h.unlock.toBaseIO
  let repin ← IO.mkRef false
  let mut stale? : Option Nat := none
  let mut attemptsLeft := runtimeProbeAttempts
  let mut settled := false
  let mut built? : Option (RemoteBuild × ServiceRuntimePin) := none
  let mut presetup := presetup
  repeat
    let active := settled || (!noBuild && (← buildUsesService s))
    let mut pin? : Option ServiceRuntimePin := none
    if active then
      match ← pinThrough stale? with
      | none => return none
      | some (.ok pin) => pin? := some pin
      | some (.error e) =>
        line.outcome.set (.error "runtime")
        error s!"{mod.name}: the build pinned no runtime of the build service's workers: {e}"
    else
      pin? ← mod.unprobedPin? s
    -- The module's key under this pin and its launcher, as the compile's identity binds them
    if let some pin := pin? then
      presetup := presetup.withRuntime (some pin.runtime.hex) (some pin.launcher.sha256.hex)
      setTrace (s.mixTimeout presetup.trace)
      let depTrace ← getTrace
      -- The decision runs before the request (`Module.decideModule`): a kept module sends none, and keeps the pin it
      -- was decided under as its provenance
      unless noBuild do
        if let .kept arts keep parts ← mod.decideModule presetup depTrace pin? then
          line.outcome.set (.ofRecord "kept" none)
          recordRemoteKept
          if let some record := arts.remote? then
            mod.registerServiceReplay s record (pure presetup) (.pinned pin) (some arts)
          return some (← mod.publishKept presetup depTrace arts keep parts)
    -- `buildAction` fails before any request under `--no-build`
    if noBuild then
      line.outcome.set (.error "no-build")
      discard <| build presetup (.unpinned "--no-build sends no request") none false
      return none
    unless active do
      -- The session is not active: settle it, then probe, re-key and decide again; a recorded pin never vouches for a
      -- fresh compile
      unless (← useService s line.outcome) do return none
      settled := true
      continue
    let some pin := pin? | return none
    repin.set false
    if let some b ← build presetup (.pinned pin) (some repin) stale?.isSome then
      built? := some (b, pin)
      break
    unless (← repin.get) do return none
    -- The compile ran under another runtime than the pin, or its own code exited with 78: the build probes again, and
    -- the module, which has not finished, is decided again under the new pin
    stale? := some pin.epoch
    attemptsLeft := attemptsLeft - 1
    if attemptsLeft == 0 then break
  -- A refusal may cost reuse, never a build: still refused after the bound, the module compiles once more without the
  -- runtime pin (`RuntimeRequirement.unpinned`), with the action cache neither read nor filled, and the build uses its
  -- outputs but records none of them (no store entry, no saved trace, no Lake cache entry, no `-o` entry). Its previous
  -- saved trace goes first, and its job's trace is the key of no measured runtime (`withRuntime none`, a value no other
  -- process has), so nothing of it matches what a later build finds: the next build compiles it again. An importer's
  -- records bind the record and outputs it actually returned. That compile's own exit is final
  if built?.isNone && attemptsLeft == 0 then
    logInfo s!"{mod.name}: no worker of the build service ran its compile under the pinned runtime in \
      {runtimeProbeAttempts} attempts, so it compiles once without the runtime pin, and nothing of that compile is \
      recorded (no store entry, no Lake cache entry, no publication): it can be neither kept nor restored"
    removeFileIfExists mod.traceFile
    presetup := presetup.withRuntime none
    setTrace (s.mixTimeout presetup.trace)
    if let some b ← build presetup (.unpinned "the compile after the runtime bound") none true then
      line.outcome.set b.outcome
      return some b.arts
    return none
  let some (b, pin) := built?
    | return none
  line.outcome.set b.outcome
  if b.arts.untraced then return some b.arts
  (← moduleBuildState).publication.atomically (m := BaseIO) <|
    modify fun state => {state with hashes := state.hashes.insert mod.name b.depTrace.hash}
  mod.registerServiceReplay s b.record (pure presetup) (.pinned pin) (some b.arts)
  stamp b.arts.descrs
  return some b.arts

end RemoteExec

def  adjustMTime (arts : ModuleOutputArtifacts) (traceFile : FilePath) : JobM ModuleOutputArtifacts := do
  match (← getMTime traceFile |>.toBaseIO) with
  | .ok mtime =>
    return arts.setMTime mtime
  | .error (.noFileOrDirectory ..) => -- trace file may not exist
    return arts
  | .error e =>
    error s!"failed to retrieve module artifact modification time: {e}"

inductive ModuleFetchState
| complete (arts : ModuleOutputArtifacts)
| incomplete (savedTrace : SavedTrace) (ltar? : Option Artifact)

/--
The artifacts of the module's outputs that `descrs` describes, each at its file in the module's
build directory with the modification time and identity (`Artifact.id?`) that `mtime` and `id` give for its position,
and the descriptions and files in that order.
-/
def Module.outputArtifacts (mod : Module) (descrs : ModuleOutputDescrs) (mtime : Nat → MTime)
    (obj : Nat → Option FileObj := fun _ => none) :
    ModuleOutputArtifacts × Array (ArtifactDescr × FilePath) := Id.run do
  let art (descr : ArtifactDescr) (path : FilePath) : StateM (Array (ArtifactDescr × FilePath)) Artifact :=
    modifyGet fun files =>
      let a : Artifact := {descr, name := path.toString, path, mtime := mtime files.size}
      ({a with id? := (obj files.size).map (·.1), state? := (obj files.size).map (·.2)}, files.push (descr, path))
  StateT.run (s := #[]) do return {
    isModule := descrs.isModule
    olean := ← art descrs.olean mod.oleanFile
    oleanServer? := ← descrs.oleanServer?.mapM (art · mod.oleanServerFile)
    oleanPrivate? := ← descrs.oleanPrivate?.mapM (art · mod.oleanPrivateFile)
    ilean := ← art descrs.ilean mod.ileanFile
    irSig? := ← descrs.irSig?.mapM (art · mod.irSigFile)
    ir? := ← descrs.ir?.mapM (art · mod.irFile)
    c? := ← descrs.c?.mapM (art · mod.cFile)
    bc? := ← descrs.bc?.mapM (art · mod.bcFile)
    ltar? := ← descrs.ltar?.mapM (art · mod.ltarFile)
    reads? := ← descrs.reads?.mapM (art · mod.readsFile)
    qcontrib? := ← descrs.qcontrib?.mapM (art · mod.qcontribFile)
    contribSha256? := descrs.contribSha256?
    qtraceSha256? := descrs.qtraceSha256?
    qtrace? := ← descrs.qtrace?.mapM (art · mod.qtraceFile)
    heldEntry? := descrs.heldEntry?
  }

/--
Whether `descrs` describes the outputs that `Module.computeArtifacts` (for `isModule` and `skipIR`)
reads from the build directory, with their `.hash` files. The trace's own archive is not one of those outputs.
-/
def ModuleOutputDescrs.isComputed (descrs : ModuleOutputDescrs) (isModule skipIR : Bool) : Bool :=
  descrs.isModule == isModule &&
  descrs.oleanServer?.isSome == isModule && descrs.oleanPrivate?.isSome == isModule &&
  descrs.irSig?.isSome == (isModule && !skipIR) && descrs.ir?.isSome == (isModule && !skipIR) &&
  descrs.c?.isSome == !(isModule && skipIR) && descrs.bc?.isSome == Lean.Internal.hasLLVMBackend ()

/-- A file's line of an outputs stamp: its name, device, inode, size, and modification and status-change times. -/
def stampLine (name : String) (m : IO.FS.Metadata) : String :=
  s!"{name} {m.device} {m.inode} {m.byteSize} {m.modified.sec} {m.modified.nsec} {m.statusChanged.sec} \
    {m.statusChanged.nsec}"

/--
`stampLine`, but for a racily clean file (`isRacy`: its status changed within its file system's tick of the stamp) the
status-change seconds are `racy`, so that the line matches no stat and the next check reads the file (git's racily
clean entries): a write within the same tick could leave its stat as stamped.
-/
def stampLineMarked (name : String) (m : IO.FS.Metadata) : BaseIO String := do
  if ← isRacy m then
    return s!"{name} {m.device} {m.inode} {m.byteSize} {m.modified.sec} {m.modified.nsec} racy {m.statusChanged.nsec}"
  return stampLine name m

/-- The lines of an outputs stamp (`stampLine`), by the name each begins with. -/
def stampLines (stamp? : Option String) : Std.HashMap String String :=
  (stamp?.getD "").splitOn "\n" |>.foldl (init := {}) fun m l =>
    match l.splitOn " " with
    | name :: _ :: _ => m.insert name l
    | _ => m

/--
The outputs stamp (`Module.outputsStampFile`) of the module's outputs that `descrs` describes, as
their files in the build directory are now (each file's device, inode, size, and modification and status-change
times: a file put back with its old size and modification time on a reused inode has another status-change time),
and each file's description, path and metadata; or none if `ok` rejects a file or a file cannot be
read. With `hashFiles`, the stamp also records each output's `.hash` file, which
`Module.computeArtifacts` reads, with its status-change time too.
-/
def Module.stampOutputFiles (mod : Module) (descrs : ModuleOutputDescrs)
    (ok : ArtifactDescr → IO.FS.Metadata → JobM Bool) (hashFiles := false) (markRacy := false) :
    JobM (Option (String × Array (ArtifactDescr × FilePath × IO.FS.Metadata))) := do
  let line (name : String) (m : IO.FS.Metadata) : BaseIO String :=
    if markRacy then stampLineMarked name m else pure (stampLine name m)
  let mut stamp := ""
  let mut files := #[]
  for (descr, path) in (mod.outputArtifacts descrs fun _ => default).2 do
    let .ok m ← path.metadata.toBaseIO | return none
    unless (← ok descr m) do return none
    stamp := stamp ++ (← line descr.relPath.toString m) ++ "\n"
    if hashFiles then
      let .ok h ← (FilePath.mk (path.toString ++ ".hash")).metadata.toBaseIO | return none
      stamp := stamp ++ (← line s!"{descr.relPath}.hash" h) ++ "\n"
    files := files.push (descr, path, m)
  return some (stamp, files)

/--
Whether the `.hash` files of the outputs `files` (`Module.stampOutputFiles`), which
`Module.computeArtifacts` would read, give the hashes that the trace gives.
-/
def hashFilesHold (files : Array (ArtifactDescr × FilePath × IO.FS.Metadata)) : BaseIO Bool :=
  files.allM fun (descr, path, _) => do
    return (← Hash.load? (FilePath.mk (path.toString ++ ".hash"))) == some descr.hash

/-- Whether the file whose metadata is `m` is the artifact cache's entry of `descr` (the same device and inode). -/
def isCacheEntry (cache : Cache) (descr : ArtifactDescr) (m : IO.FS.Metadata) : BaseIO Bool := do
  let .ok e ← (cache.artifactDir / descr.relPath).metadata.toBaseIO | return false
  return m.device == e.device && m.inode == e.inode

/--
Makes the output `file` the artifact cache's entry of `descr` when it is not, as `restoreArtifact` relinks a
file: it hard-links the entry at a temporary name, then renames that link to `file` if `file` and then the
link hash to `descr.hash`. Otherwise, and on any error, `file` stays as it is; a failed rename is logged at the
verbose level.
-/
def linkCacheEntry (cache : Cache) (descr : ArtifactDescr) (file : FilePath) : JobM Unit := do
  let entry := cache.artifactDir / descr.relPath
  unless (← (file.isSameFile entry).toBaseIO) matches .ok false do return
  let tmp := file.addExtension "relink"
  let link : IO Unit := do
    removeFileIfExists tmp
    IO.FS.hardLink entry tmp
  let .ok _ ← link.toBaseIO | return
  let hashes (path : FilePath) : BaseIO Bool := do
    return (← (computeBinFileHash path).toBaseIO).toOption == some descr.hash
  -- The link, not the entry's path: another process may replace the entry after the link
  let holds ← withBuildSlot do
    if (← hashes file) then hashes tmp else pure false
  if holds then
    match (← (IO.FS.rename tmp file).toBaseIO) with
    | .ok _ => return
    | .error e => logVerbose s!"could not relink {file} to its cache entry, keeping the file: {e}"
  discard <| (removeFileIfExists tmp).toBaseIO

/--
`Module.unchangedOutputs?`'s check of the outputs alone, where it cannot take the module (a `.hash` file is missing, or
an output has one link): each output whose stat is not its stamp's line, or that is racily clean, is read again, and
other bytes than the trace's are never left to the full path's restore, which takes an output that is its cache entry's
link as it is (Verification v44's betweenown row): the entry leaves the cache, and the file is removed. An output with
no stamp line is left to that restore.
-/
def Module.dropRewrittenOutputs (mod : Module) (descrs : ModuleOutputDescrs) (stamp? : Option String) :
    JobM Unit := do
  let old := stampLines stamp?
  if old.isEmpty then return
  let cache ← getLakeCache
  for (descr, path) in (mod.outputArtifacts descrs fun _ => default).2 do
    let .ok m ← path.metadata.toBaseIO | continue
    let some line := old.get? descr.relPath.toString | continue
    if line == stampLine descr.relPath.toString m && !(← isRacy m) then continue
    unless (← readAtRest path descr.hash) matches .differs do continue
    -- Under `--no-build` the build writes nothing: the output stays as it is found (`Workspace.tryNoBuild`)
    if (← getNoBuild) then
      logWarning s!"{mod.name}: its output '{path}' does not hold the bytes its trace records"
      continue
    if ← isCacheEntry cache descr m then
      let what ← quarantineEntry {descr, name := path.toString, path := cache.artifactDir / descr.relPath, mtime := 0}
      logWarning s!"{mod.name}: its output '{path}' does not hold the bytes its trace records; its cache entry, \
        which it is a link of: {what}"
    else
      logWarning s!"{mod.name}: its output '{path}' does not hold the bytes its trace records"
    removeFileIfExists path

/--
The module's outputs at their files in its build directory, found without the full path's restore
from the artifact cache: its saved trace describes them for `inputHash`, each file has a second link,
and each is unchanged since a build found it to be the cache's entry (it has the identity that the
module's outputs stamp, in `Module.outputsStampFile`, records) or, where the stamp records other
identities or none (as in a copy of the tree and its cache), is the cache's entry now; its stamp is
then set again, unless under `--no-build`. The module's cache mapping must exist, so that a cache
that lost it, or was removed, gets it again on the full path. Replays the trace's log and takes a
local archive that the trace does not name, as the full path does. Not under `--rehash`, nor in a
build that records the package's outputs (`-o`), which needs the entries.

With `hashFiles` (service mode), the trace's archive is left out: the stamp covers only the files that
a replay of service mode reads, and the archive is the verified local one, as `computeArtifacts`
takes it. The stamp then also covers each output's `.hash` file (`stampOutputFiles`), whose content a
new stamp checks against the trace (`hashFilesHold`). `admit` runs last, before anything is stamped or
replayed; when it answers `false`, the call returns `none` with no effect.
-/
def Module.unchangedOutputs? (mod : Module) (savedTrace : SavedTrace) (inputHash : Hash) (hashFiles := false)
    (admit : JobM Bool := pure true) : JobM (Option ModuleOutputArtifacts) := do
  unless (← getTrustHash) do return none
  if (← Internal.getOutputsRef? mod.pkg).isSome then return none
  let .ok data := savedTrace | return none
  unless data.depHash == inputHash do return none
  let some descrs := savedTrace.moduleOutputDescrs? | return none
  let descrs := if hashFiles then {descrs with ltar? := none} else descrs
  let stamp? ← (← getStamps).find? mod.outputsStampFile mod.name.toString
  let some (now, files) ← mod.stampOutputFiles descrs (fun _ m => pure (m.numLinks ≥ 2)) hashFiles | do
    mod.dropRewrittenOutputs descrs stamp?
    return none
  let cache ← getLakeCache
  unless (← (cache.outputsFile mod.pkg.cacheScope inputHash).pathExists) do return none
  let restamp := stamp? != some now
  -- Each file's object as the stamp stored it with the trace's hash, or as Lake reads it again
  let mut objs : Array (Option FileObj) := files.map fun (_, _, m) => some ((m.device, m.inode), stateOf m)
  if restamp then
    let old := stampLines stamp?
    for h : i in [0:files.size] do
      let (descr, path, m) := files[i]
      -- A racily clean file (`isRacy`) may have changed within its tick since the stamp, with no change of its stat
      if old.get? descr.relPath.toString == some (stampLine descr.relPath.toString m) && !(← isRacy m) then continue
      -- Not the object the stamp stored (a link or an unlink since, a rewrite, or no stamp), or racily clean: Lake
      -- reads its bytes again, as git's index does for a file whose stat changed
      let reads ← IO.mkRef 0
      let start ← IO.monoNanosNow
      let atRest ← readAtRest path descr.hash (reads? := some reads)
      let took := s!"{← reads.get} reads, {((← IO.monoNanosNow) - start) / 1000000} ms"
      if atRest matches .unsettled | .unreadable then return none
      let some obj := (match atRest with | .same o => some o | _ => none) | do
        -- Other bytes than the trace's: never adopted. Where the file is the cache entry (an output restored as a
        -- link of it), the entry holds them too, so it leaves the cache and no tree restores it; the module then
        -- compiles, or is fetched again. Under `--no-build` the build writes nothing: the output stays as it is found
        if (← getNoBuild) then
          logWarning s!"{mod.name}: its output '{path}' does not hold the bytes its trace records"
          return none
        if ← isCacheEntry cache descr m then
          let what ← quarantineEntry
            {descr, name := path.toString, path := cache.artifactDir / descr.relPath, mtime := 0}
          logWarning s!"{mod.name}: its output '{path}' does not hold the bytes its trace records; its cache entry, \
            which it is a link of: {what}"
        else
          logWarning s!"{mod.name}: its output '{path}' does not hold the bytes its trace records"
        removeFileIfExists path
        return none
      -- The object read must be the one stamped now, and the cache entry its trace names (the same device and inode);
      -- any other file takes the full path
      unless obj == ((m.device, m.inode), stateOf m) && (← isCacheEntry cache descr m) do return none
      logVerbose s!"{mod.name}: its output '{path}' changed status since its stamp, so Lake hashed it again: its \
        bytes are the ones its trace records ({took})"
      objs := objs.set! i (some obj)
    -- Read after the identities above, so that a later change of a `.hash` file shows in the next check
    if hashFiles then
      unless (← hashFilesHold files) do return none
  unless (← admit) do return none
  if restamp then
    unless (← getNoBuild) do
      setStamp mod.outputsStampFile mod.name.toString now
  -- The trace is current (checked above), so this replays its log
  discard <| savedTrace.replayCachedIfUpToDate inputHash
  -- Each file is the cache entry its trace names, whose bytes are the hash's (the stamp's object, or read again)
  let arts := (mod.outputArtifacts descrs (fun i => files[i]?.map (·.2.2.modified) |>.getD default)
    (fun i => objs[i]?.join)).1
  if arts.ltar?.isNone then
    if let some ltar ← mod.verifiedLocalLtar? then
      return some {arts with ltar? := some ltar}
  return some arts

/--
Records the module's outputs that `descrs` describes in its outputs stamp (in `Module.outputsStampFile`,
set for a later write of the stamp queue: `setStamp`) when each build-directory file is the artifact
cache's entry (the same device and inode). Otherwise, and under `--no-build`, it records no stamp for
the module.

With `hashFiles` (service mode), the archive of `descrs` is left out, as `unchangedOutputs?` leaves it
out, and each output that is not the artifact cache's entry is first made that entry where both have
the hash that `descrs` gives (`linkCacheEntry`). The stamp then also records each output's `.hash` file
(`stampOutputFiles`); none is recorded unless each holds the hash that `descrs` gives (`hashFilesHold`).
-/
def Module.stampOutputDescrs (mod : Module) (descrs : ModuleOutputDescrs) (hashFiles := false) :
    JobM Unit := do
  if (← getNoBuild) then return
  let descrs := if hashFiles then {descrs with ltar? := none} else descrs
  let cache ← getLakeCache
  if hashFiles then
    for (descr, path) in (mod.outputArtifacts descrs fun _ => default).2 do
      linkCacheEntry cache descr path
  -- A racily clean file (`isRacy`, e.g. just restored) could change within its tick with no change of its stat: its
  -- line matches no stat (`stampLineMarked`), and the next check reads it
  let some (stamp, files) ←
      mod.stampOutputFiles descrs (fun descr m => isCacheEntry cache descr m) hashFiles (markRacy := true)
    | return
  if hashFiles then
    unless (← hashFilesHold files) do return
  setStamp mod.outputsStampFile mod.name.toString stamp

/--
Records the module's outputs that its trace describes (those that `unchangedOutputs?` compares) with
`Module.stampOutputDescrs`.

`savedTrace` is the trace that the build read before its cache fetch for `inputHash`. When it is
current for `inputHash`, its descriptions are the stamp's: the fetch then writes no trace unless it
unpacks an archive, and a stamp of other descriptions only fails to match later. Otherwise the trace
file is read again.
-/
def Module.stampOutputs (mod : Module) (savedTrace : SavedTrace) (inputHash : Hash) : JobM Unit := do
  if (← getNoBuild) then return
  let current := match savedTrace with | .ok data => data.depHash == inputHash | _ => false
  let trace ← if current then pure savedTrace else readTraceFile mod.traceFile
  let some descrs := trace.moduleOutputDescrs? | return
  mod.stampOutputDescrs descrs

/--
With no writable artifact cache, and in service mode (`Module.fetchRemote`), whether the module's outputs at their files
in its build directory are still the ones its current trace (`savedTrace`) describes, by its outputs stamp
(`Module.outputsStampFile`), which keeps (stat, hash)
pairs as git's index does: each line is the stat of an object read at rest with the trace's hash. A file whose stat is
not its line's (or that has none, or is racily clean, `isRacy`) is read again (`readAtRest`): the trace's bytes are kept
and stamped, so that the next build reads none; other bytes are never replayed: the file and its `.hash` file are
removed, and the module compiles; where the file is the entry of a cache the package writes (an output restored as a
link of it), the entry holds them too, so it leaves the cache and no tree restores it, as `Module.unchangedOutputs?`
does. Each output's `.hash` file, which `Module.computeArtifacts` trusts, must give the
trace's hash; a missing one (as a restore from a cache that the package does not write leaves) is written from the
trace once the output's bytes are read. A stat of each output and of its `.hash` file on each replay, and a read of
each output whose stat changed, once after the compile that wrote it too. With `--rehash`, each output is read. A
trace that describes no outputs (an older Lake's) is taken as it is. Returns `none` where the module must compile, else
each output's object, read at rest with the trace's hash (the stamp's, or the one read again), which the replayed
artifacts carry (`ModuleOutputArtifacts.withObjs`), so that an importer's compile reads none of them.
-/
def Module.outputsAtRest (mod : Module) (savedTrace : SavedTrace) : JobM (Option (Array (FilePath × FileObj))) := do
  -- A trace of an older Lake describes no outputs, so nothing is checked against it (as before)
  let some descrs := savedTrace.moduleOutputDescrs? | return some #[]
  let descrs := {descrs with ltar? := none}
  if ← getNoRestore then
    let mut objs := #[]
    for (descr, path) in (mod.outputArtifacts descrs fun _ => default).2 do
      let .same obj ← readAtRest path descr.hash | return none
      objs := objs.push (path, obj)
    return some objs
  let reject (descr : ArtifactDescr) (path : FilePath) : JobM Unit := do
    -- Under `--no-build` the build writes nothing: the output stays as it is found, and the module needs a build
    if (← getNoBuild) then
      logWarning s!"{mod.name}: its output '{path}' does not hold the bytes its trace records"
      return
    let cache ← getLakeCache
    let entry? : Option String ← id do
      unless (← mod.pkg.isArtifactCacheWritable) do return none
      let .ok m ← path.metadata.toBaseIO | return none
      unless (← isCacheEntry cache descr m) do return none
      some <$> quarantineEntry {descr, name := path.toString, path := cache.artifactDir / descr.relPath, mtime := 0}
    match entry? with
    | some what => logWarning s!"{mod.name}: its output '{path}' does not hold the bytes its trace records; its cache \
        entry, which it is a link of: {what}; removed it, so the module compiles"
    | none => logWarning s!"{mod.name}: its output '{path}' does not hold the bytes its trace records; removed it, so \
        the module compiles"
    removeFileIfExists path
    clearFileHash path
  let mut files? ← mod.stampOutputFiles descrs (fun _ _ => pure true) (hashFiles := true)
  if files?.isNone then
    -- A restore that wrote no `.hash` files (from a cache that the package does not write): each such output is read,
    -- and its `.hash` file written from the trace where its bytes are the trace's
    for (descr, path) in (mod.outputArtifacts descrs fun _ => default).2 do
      if ← (FilePath.mk (path.toString ++ ".hash")).pathExists then continue
      match ← readAtRest path descr.hash with
      | .same _ => writeFileHash path descr.hash
      | .differs =>
        reject descr path
        return none
      | .unreadable | .unsettled => return none
    files? ← mod.stampOutputFiles descrs (fun _ _ => pure true) (hashFiles := true)
  let some (now, files) := files? | return none
  let stamp? ← (← getStamps).find? mod.outputsStampFile mod.name.toString
  let old := if (← getTrustHash) then stampLines stamp? else {}
  let mut stamp := true
  let mut objs := #[]
  for (descr, path, m) in files do
    if old.get? descr.relPath.toString == some (stampLine descr.relPath.toString m) && !(← isRacy m) then
      objs := objs.push (path, ((m.device, m.inode), stateOf m))
      continue
    let reads ← IO.mkRef 0
    let start ← IO.monoNanosNow
    let atRest ← readAtRest path descr.hash (reads? := some reads)
    let took := s!"{← reads.get} reads, {((← IO.monoNanosNow) - start) / 1000000} ms"
    match atRest with
    | .same obj =>
      objs := objs.push (path, obj)
      -- The stamp holds the stat taken before the read: only where it is the object read
      unless obj == ((m.device, m.inode), stateOf m) do stamp := false
      logVerbose s!"{mod.name}: its output '{path}' has another stat than its stamp's, so Lake read it again: its \
        bytes are the ones its trace records ({took})"
    | .differs =>
      reject descr path
      return none
    | .unreadable | .unsettled => return none
  unless (← hashFilesHold files) do return none
  if stamp && !(← getNoBuild) then
    setStamp mod.outputsStampFile mod.name.toString now
  return some objs

/--
Recursively build a Lean module.
Fetch its dependencies and then elaborate the Lean source file, producing
all possible artifacts (e.g., `.olean`, `.ilean`, `.c`, `.bc`).
-/
def Module.recBuildElabArts (mod : Module) : FetchM (Job ModuleOutputArtifacts) := do
  /-
  Remark: `withRegisterJob` must register `presetupJob` to display module builds
  in the job monitor. However, it must also include the fetching of the job to
  ensure all logs end up under its caption in the job monitor.
  -/
  withRegisterJob mod.name.toString do
  let presetupJob ← mod.presetup.fetch
  let moduleTimes? ← getModuleTimes?
  let prio := moduleTimes?.map (·.prio mod.name) |>.getD Task.Priority.default
  -- In service mode, the job writes one line to `LAKE_REMOTE_EXEC_LOG`, on every path (`ModuleLine`)
  let line? ← (← getLakeEnv).remoteExec?.mapM (ModuleLine.new ·.log?)
  -- While another build holds the claim of the module's input, the job waits without a thread,
  -- and then fetches again (see `runWithClaimWaits`)
  let job ← presetupJob.bindM (prio := prio) fun presetup => do
    setTrace presetup.trace
    -- Its presetup read the source, so the record keeps this module's line without checking it.
    if let some mt := moduleTimes? then mt.markSeen mod.name
    if let some line := line? then
      line.start.set (some (← RemoteLogStart.now))
    runWithClaimWaits fun sawDone => do
      let before := (← getThe JobState).buildTime
      let compiled ← trackBuilds
      match ← fetchCore presetup sawDone line? with
      | .done arts =>
        if let some mt := moduleTimes? then
          -- Only a compile (a `.build` action) records its time: a skip and a cache restore record nothing.
          let ms := (← getThe JobState).buildTime - before
          if (← compiled) && ms > 0 then
            let imports := presetup.directImports.filterMap (·.module?.map (·.name))
            mt.record {name := mod.name, ms, imports}
        mod.noteContrib arts
        return .done (← adjustMTime arts mod.traceFile)
      | .wait wait => return .wait wait
  if let some line := line?.filter (·.log?.isSome) then mod.writeUnwrittenLine line job else return job
where
  /- Restores the module's outputs from the Lake cache, unless `needRecord` (`Module.fetchRemote`'s rule) answers
  `true` for the hit's service record and whether it is an archive or has the mark (`CacheHit.fromArchive`; an archive
  hit has no record): then it restores nothing, so that the caller builds the module. The trace of a restored entry,
  and the entry of an unpacked archive, keep the mark of the entry or of the unpacked trace (`Module.unpackLtar`). -/
  fetchFromCache? presetup savedTrace restoreAll (line? : Option ModuleLine) (inputHash? : Option Hash := none)
      (remoteRead := true) (needRecord : Option RemoteExec.Record → Bool → JobM Bool := fun _ _ => pure false)
      (remoteOnly := false) :
      JobM ModuleFetchState := do
    let inputHash := inputHash?.getD (← getTrace).hash
    -- A toolchain that is not admitted turns off every reuse route (`usageAdmission`)
    if (← usageAdmission).isSome then return .incomplete savedTrace none
    -- An entry's key covers every input of its compile, so a hit is an exact replay. Outside service mode (`line?`
    -- none), a module whose read record is not known restores nothing: such a record is lost, or the record of a
    -- service compile that read files the client staged, which no tree receives without the service deciding. In
    -- service mode the hit is the same service action (`Module.fetchRemote`).
    unless presetup.readsKnown || line?.isSome do return .incomplete savedTrace none
    -- An archive of this input that this process could not unpack is not tried again.
    if (← rejectedArchives.atomically (return (← get).contains (mod.archiveKey inputHash)) : Bool) then
      return .incomplete savedTrace none
    let plain := (← getLakeEnv).remoteExec?.isNone
    let rejected ← mod.recordRejected savedTrace.remote?
    let savedTrace := if rejected || (plain && savedTrace.remote?.isSome) then SavedTrace.missing else savedTrace
    let shared : JobM (Option (CacheHit ModuleOutputs)) :=
      getArtifactsUsingCache? inputHash mod.pkg mod.name.toString (some presetup.srcHash)
        (remoteRead := remoteRead) (localRead := false)
    let hit? ← if remoteOnly then shared else
      getArtifacts? inputHash savedTrace mod.pkg mod.name.toString (some presetup.srcHash) remoteRead
    let acceptable (hit : CacheHit ModuleOutputs) : JobM Bool := do
      if (plain && hit.remote?.isSome) || (← mod.recordRejected hit.remote?) then return false
      if let .arts arts := hit.arts then
        unless ← heldKeepUsable arts.heldEntry? hit.usageKeep? hit.remote? do return false
        if let some why ← mod.storedTraceRefusal? arts.qtraceSha256? (arts.qtrace?.map (·.path)) then
          logVerbose s!"{mod.name}: the outputs Lake's cache holds for its input are not reused: {why}"
          return false
      if hit.fromRemoteCache || hit.fromRemoteRestore then return true
      let archive := hit.arts matches .ltar ..
      return !(← needRecord (if archive then none else hit.remote?) (archive || hit.fromArchive))
    let hit? ← match hit? with
      | some hit => do
        if !(← acceptable hit) then
          if remoteOnly then pure none else shared
        else if line?.isSome && !remoteOnly && !savedTrace.hasInputHash inputHash &&
            hit.remote?.isNone && !hit.fromRemoteCache && !hit.fromRemoteRestore then
          pure ((← shared) <|> some hit)
        else pure (some hit)
      | none => pure none
    let some hit := hit? | return .incomplete savedTrace none
    unless ← acceptable hit do return .incomplete savedTrace none
    let checked := (hit.fromRemoteCache || hit.fromRemoteRestore) && hit.remote?.isNone
    -- Under the publication lock, as a compile publishes: no other build's outputs or trace mix with these
    mod.withPublicationLock do
    match hit.arts with
    | .ltar ltar =>
      updateAction .unpack
      -- The archive's outputs, and its trace, replace the module's: the `.hash` files of the old
      removeFileIfExists mod.traceFile
      mod.clearOutputArtifacts
      mod.clearOutputHashes
      -- A cached archive whose digests match but which does not unpack is a cache miss: the
      -- module compiles, and this process does not restore that archive again. A hard link made
      -- now names the exact file that the unpack reads, whatever another process later puts at
      -- the entry's name (see `Module.rejectArchive`). Only an archive in the cache's artifacts
      -- can be taken out of the cache, and only a cache this package writes gets a link (by
      -- default the artifact cache is read and not written): any failure leaves no witness, and
      -- the unpack goes on.
      let cache ← getLakeCache
      let witness? ← do
        if (← mod.pkg.isArtifactCacheWritable) &&
            ltar.path.toString.startsWith (cache.artifactDir.toString ++ "/") then
          let make : IO FilePath := do
            let day := witnessDay (← wallClockSecs)
            let witness ← uniqueTmpPath (cache.quarantineDir / s!"witness.{day}")
            createParentDirs witness
            reapWitnesses cache
            IO.FS.hardLink ltar.path witness
            return witness
          pure (← make.toBaseIO).toOption
        else
          pure none
      let unpacked ← mod.tryUnpackLtar ltar.path inputHash hit.commit checked
      if let .error log := unpacked then
        mod.rejectArchive inputHash ltar.path witness? log
        discard <| (removeFileIfExists (witness?.getD "")).toBaseIO
        return .incomplete .missing none
      discard <| (removeFileIfExists (witness?.getD "")).toBaseIO
      if let .ok (.error e) := unpacked then
        removeFileIfExists mod.traceFile
        mod.clearOutputArtifacts
        error s!"{mod.name}: could not install the archived question trace locally: {e}"
      -- Note: This branch implies that only the ltar output is (validly) cached.
      -- Thus, we use only the new trace unpacked from the ltar to resolve further artifacts.
      let savedTrace ← readTraceFile mod.traceFile
      let descrs? := savedTrace.moduleOutputDescrs?
      let current ← heldKeepUsable (descrs?.bind (·.heldEntry?)) savedTrace.usageKeep? savedTrace.remote?
      let refusal? ← if current then
          mod.storedTraceRefusal? (descrs?.bind (·.qtraceSha256?)) (some mod.qtraceFile)
        else pure (some "the archive's held usage entry is unavailable")
      if let some why := refusal? then
        logVerbose s!"{mod.name}: the archive Lake's cache holds for its input is not reused: {why}"
        mod.clearOutputArtifacts
        mod.clearOutputHashes
        removeFileIfExists mod.traceFile
        return .incomplete .missing none
      -- The unpacked outputs are the module's, whether they restore here or the caller replays the
      -- unpacked trace; an archive keeps no service record
      ModuleLine.noteFound line? none hit.fromRemoteCache
      let arts? ← getArtifactsUsingTrace? inputHash savedTrace mod.pkg
      if let some (arts : ModuleOutputArtifacts) := arts? then
        let some arts ← mod.restoreAllArtifacts? {arts with ltar? := some ltar}
            (ltarCommit? := some (hit.commit, inputHash))
          | return .incomplete savedTrace (some ltar)
        savedTrace.log.replay
        if (← mod.pkg.isArtifactCacheWritable) then
          let arts := {(← mod.cacheOutputArtifacts presetup.isModule restoreAll presetup.postponeCompile) with
            contribSha256? := arts.contribSha256?
            qtraceSha256? := arts.qtraceSha256?
            heldEntry? := arts.heldEntry?
          }
          -- Note: Cache service metadata is not preserved on an output update because it would
          -- result in downloading module outputs that are not available on the remote.
          unless arts.cacheSkipped do
            mod.publishMapping <|
              (← getLakeCache).writeOutputs mod.pkg.cacheScope inputHash arts.descrs
                (log := savedTrace.log) (overwrite := true) (fromArchive := savedTrace.fromArchive)
                (usageKeep? := savedTrace.usageKeep?)
          return .complete {arts with fromRemoteCache := checked}
        else
          return .complete {arts with fromRemoteCache := checked}
      else
        let ltar? ← if restoreAll then do
            let ltar? ← restoreArtifact? mod.ltarFile ltar
            if let some restored := ltar? then mod.writeLtarCommit hit.commit inputHash restored.descr.hash
            pure ltar?
          else pure (some ltar)
        return .incomplete savedTrace ltar?
    | .arts arts =>
      -- Normalizing a saved trace's descriptors must preserve its commit and checked-restore mark.
      let fromSavedTrace := hit.fromRemoteRestore || (hit.commit matches .build ..)
      let same := fromSavedTrace ||
        (savedTrace.hasInputHash inputHash &&
          savedTrace.moduleOutputDescrs?.map toJson == some (toJson arts.descrs) &&
          savedTrace.remote?.map toJson == hit.remote?.map toJson &&
          savedTrace.fromRemoteCache == checked)
      unless same do
        removeFileIfExists mod.traceFile
        mod.clearOutputHashes
        mod.clearOutputArtifacts
      let some arts ← mod.restoreAllArtifacts? arts (onlyNeeded := !restoreAll && !checked)
          (ltarCommit? := some (hit.commit, inputHash)) | do
        unless same do mod.clearOutputArtifacts
        return .incomplete (if same then savedTrace else .missing) none
      if same then
        discard <| savedTrace.replayCachedIfUpToDate inputHash
      else
        writeFetchTrace mod.traceFile inputHash (toJson arts.descrs) hit.log
          (if inputHash?.isNone then some presetup.localTrace.hash else none) (remote? := hit.remote?)
          (fromArchive := hit.fromArchive && !checked) (usageKeep? := hit.usageKeep?) (fromRemoteCache := checked)
      ModuleLine.noteFound line? hit.remote? hit.fromRemoteCache
      let arts := {arts with fromRemoteCache := checked}
      -- Reuse a previously packed ltar if one exists and still is the one packed
      if arts.ltar?.isNone then
        if let some ltar ← mod.verifiedLocalLtar? then
          return .complete {arts with ltar? := some ltar}
      return .complete arts
  fromLocalCache (presetup : ModulePreSetup) (line : ModuleLine) (savedTrace : SavedTrace)
      (needRecord : Option RemoteExec.Record → Bool → JobM Bool)
      (other? : Option (ModulePreSetup × Hash)) (remoteOnly : Bool) : JobM (Option ModuleOutputArtifacts) := do
    -- `other?`: the pre-setup and input hash of the key of a service compile (`Module.fetchRemote`)
    let (presetup, inputHash?) := match other? with
      | some (p, h) => (p, some h)
      | none => (presetup, none)
    let restore? : Option Bool ←
      if (← mod.pkg.isArtifactCacheWritable) then some <$> mod.pkg.restoreAllArtifacts
      else if (← mod.pkg.isArtifactCacheReadable) then pure (some true)
      else pure none
    let some restore := restore? | return none
    match ← fetchFromCache? presetup savedTrace restore (some line)
        (needRecord := needRecord) (inputHash? := inputHash?) (remoteOnly := remoteOnly) with
    | .complete arts => return some arts
    | .incomplete savedTrace ltar? =>
      -- An archive can contain every output without separate cache entries. Its trace and bytes
      -- must still verify before those unpacked outputs can be reused.
      let .ok data := savedTrace | return none
      unless ← usageKeepCurrent data.usageKeep? do return none
      let name? := savedTrace.moduleOutputDescrs?.bind (·.heldEntry?)
      unless ← heldKeepUsable name? data.usageKeep? data.remote? do return none
      unless savedTrace.fromRemoteCache || (ltar?.isSome && !(← needRecord data.remote? data.fromArchive)) do
        return none
      let inputHash := inputHash?.getD (← getTrace).hash
      unless data.depHash == inputHash do return none
      let writable ← mod.pkg.isArtifactCacheWritable
      let cacheWith? := if writable then some restore else none
      let some arts ← mod.keepOutputs? presetup.isModule presetup.postponeCompile
          savedTrace cacheWith?
        | do
          -- Rejected outputs cannot keep the unpack's trace, which can carry the checked-restore mark.
          removeFileIfExists mod.traceFile
          mod.clearOutputArtifacts
          return none
      line.outcome.set (.error "source-changed")
      mod.checkSourceUnchanged presetup
      line.outcome.set (.error "materialize")
      data.log.replay
      let arts := {arts with ltar?}
      if writable then
        unless arts.cacheSkipped do
          mod.publishMapping <|
            (← getLakeCache).writeOutputs mod.pkg.cacheScope inputHash arts.descrs (log := data.log)
              (fromArchive := data.fromArchive) (usageKeep? := data.usageKeep?)
      return some {arts with fromRemoteCache := savedTrace.fromRemoteCache}
  /- In service mode (`line?`), fetches through the service, and writes the job's line when the job is
  done or fails here; a run that waits for a claim writes none. -/
  fetchCore (presetup : ModulePreSetup) (sawDone : Bool) (line? : Option ModuleLine) :
      JobK ModuleOutputArtifacts (ClaimLoop ModuleOutputArtifacts) := do
    let some line := line? | JobK.lift (fetchLocal presetup sawDone none)
    let some s ← remoteSession? | JobK.lift (fetchLocal presetup sawDone none)
    modifyTrace s.mixTimeout
    withRemoteLine mod.name.toString (line.write mod) line.outcome
      (fetchService presetup sawDone s line) (done := (· matches .done _))
  fetchService (presetup : ModulePreSetup) (sawDone : Bool) (s : RemoteSession) (line : ModuleLine) :
      JobK ModuleOutputArtifacts (ClaimLoop ModuleOutputArtifacts) := do
    line.outcome.set (.error "setup")
    let savedTrace ← usableTrace mod (← readTraceFile mod.traceFile)
    -- A toolchain that is not admitted turns off every reuse route, the service's action cache included: the module
    -- compiles here, where the fallback allows it (`localUnadmitted`)
    match ← usageAdmission with
    | none =>
      -- The key a compile on the service is made under: the build's pinned runtime and its launcher
      -- (`Module.pinnedRuntime`), as the compile's identity binds them, so that no saved trace or Lake cache entry made
      -- under another runtime or through another launcher is replayed or restored. A build that can probe probes here,
      -- before every reuse route (the saved trace's replay, the Lake cache restore, the decision). A build that cannot
      -- (under `--no-build`, or whose service could not be reached, at the session or at this probe) keys under the last
      -- pin this Lake cache recorded for this service (`Module.unprobedPin?`), so that it stamps, restores and keeps
      -- what the service builds of that pin made, which keep that pin as their provenance. With no pin (no record, or a
      -- probe that was refused or answered wrongly) no reuse route runs here: a service-mode module is never reused under
      -- the local key, under which no service compile was made, and `Module.fetchRemote` pins before it reuses anything
      let inUse ← if (← getNoBuild) then pure false else buildUsesService s
      let pin? ← if inUse then
          match ← mod.pinnedRuntime s with
          | .ok pin => pure (some pin)
          | .error (.unavailable ..) => mod.recordedPin? s true
          | .error _ => pure none
        else mod.unprobedPin? s
      let presetup ← match pin? with
        | some pin => do
          let keyed := presetup.withRuntime (some pin.runtime.hex) (some pin.launcher.sha256.hex)
          setTrace (s.mixTimeout keyed.trace)
          pure keyed
        | none => pure presetup
      let stamps ← usesOutputsStamp
      if stamps && pin?.isSome then
        -- A replay that fails did not bring the outputs into the tree
        line.outcome.set (.error "materialize")
        if let some arts ← stampedOutputs? presetup s savedTrace then
          if let (some record, some pin) := (savedTrace.remote?, pin?) then
            mod.registerServiceReplay s record (pure presetup) (.pinned pin) (some arts)
          line.outcome.set (.ofRecord "stamp" savedTrace.remote?)
          return .done {arts with remote? := savedTrace.remote?, fromRemoteCache := savedTrace.fromRemoteCache}
      if let some arts ← mod.fetchRemote presetup pin? s line savedTrace
          (fun t needRecord other? remoteOnly => fromLocalCache presetup line t needRecord other? remoteOnly)
          (fun descrs => do if stamps then mod.stampOutputDescrs descrs (hashFiles := true)) mod.outputsAtRest then
        return .done arts
    | some (file, why) =>
      unless (← getNoBuild) do
        localUnadmitted s line.outcome s!"{mod.name}: the toolchain is not admitted ({file}: {why}): no cache and \
          no build service may give its outputs, and LAKE_REMOTE_EXEC_FALLBACK does not let it compile on this machine"
    let result ← fallbackResult
    -- A fallback compile that fails gives the line no exit code
    line.outcome.set {result}
    line.found.set none
    let compiled ← trackBuilds
    let r ← fetchLocal presetup sawDone (some line)
    if r matches .done _ then
      if (← compiled) then
        recordRemoteLocal
        line.outcome.set {result, exitCode? := some 0}
      else
        let found := (← line.found.get).getD (.ofRecord "local-cache" none)
        if found.result == "kept" then recordRemoteKept
        line.outcome.set found
    return r
  /- Whether the build stamps the module's outputs and checks their stamp, on the condition on which
  `fetchLocal` does (`Module.unchangedOutputs?`, `Module.stampOutputs`): the package writes the
  artifact cache and restores every artifact. -/
  usesOutputsStamp : JobM Bool := do
    if ← getNoRestore then return false
    return (← mod.pkg.isArtifactCacheWritable) && (← mod.pkg.restoreAllArtifacts)
  /- The outputs-stamp check of `fetchLocal` (`Module.unchangedOutputs?`) in service mode, before
  `Module.fetchRemote`, for outputs that its replay would take as they are (the outputs that
  `Module.computeArtifacts` gives, with the `.hash` files it reads) and that `needServiceRecord` sends
  to no service. -/
  stampedOutputs? (presetup : ModulePreSetup) (s : RemoteSession) (savedTrace : SavedTrace) :
      JobM (Option ModuleOutputArtifacts) := do
    let some descrs := savedTrace.moduleOutputDescrs? | return none
    if ← mod.recordRejected savedTrace.remote? then return none
    if (← getLakeEnv).remoteCache?.isSome && savedTrace.remote?.isNone && !savedTrace.fromRemoteCache then
      return none
    unless descrs.isComputed presetup.isModule presetup.postponeCompile do return none
    let admit : JobM Bool := do
      return !(← needServiceRecord s savedTrace.remote? savedTrace.fromArchive)
    mod.unchangedOutputs? savedTrace (← getTrace).hash (hashFiles := true) (admit := admit)
  fetchLocal (presetup : ModulePreSetup) (sawDone : Bool) (line? : Option ModuleLine) :
      JobM (ClaimLoop ModuleOutputArtifacts) := do
    -- Whether this call compiles the module (not an earlier action of the job it continues)
    let compiledHere ← trackBuilds
    let depTrace ← getTrace
    have : GetMTime Module := ⟨(·.getMTime presetup.isModule presetup.postponeCompile)⟩
    have : CheckExists Module := ⟨(·.checkExists presetup.isModule presetup.postponeCompile)⟩
    let savedTrace ← usableTrace mod (← readTraceFile mod.traceFile)
    if (← mod.pkg.isArtifactCacheWritable) && !(← getNoRestore) then
      let restore ← mod.pkg.restoreAllArtifacts
      if restore then
        if let some arts ← mod.unchangedOutputs? savedTrace depTrace.hash then
          ModuleLine.noteReplay line? savedTrace.remote?
          return .done arts
      match (← fetchFromCache? presetup savedTrace restore line?) with
      | .complete arts =>
        if restore then mod.stampOutputs savedTrace depTrace.hash
        return .done arts
      | .incomplete savedTrace ltar? =>
        let logPos ← getLogPos
        let status ← savedTrace.replayIfUpToDate' (oldTrace := presetup.srcMTime) mod depTrace
        let replayEnd ← getLogPos
        -- The input lock while `withLock` holds it
        let held ← IO.mkRef (none : Option InputLock)
        /-
        Runs `build`, which may compile or unpack the outputs, with the trace and archive to go on
        with, holding the input lock unless it is off (`acquireInputLock?`). Under the lock the local
        cache is read again: another Lake process may have cached the outputs meanwhile, and their
        restore replaces the replay above (what was logged after the replay stays).
        -/
        let withLock (build : SavedTrace → Option Artifact → JobM (ClaimLoop ModuleOutputArtifacts)) :
            JobM (ClaimLoop ModuleOutputArtifacts) := do
          let some lock ← acquireInputLock? mod.pkg.cacheScope depTrace.hash
            | build savedTrace ltar?
          held.set (some lock)
          try
            match (← fetchFromCache? presetup savedTrace restore line? (remoteRead := false)) with
            | .complete arts =>
              modifyThe Log fun log => log.dropFrom logPos ++ log.takeFrom replayEnd
              if restore then mod.stampOutputs savedTrace depTrace.hash
              return .done arts
            | .incomplete savedTrace ltar? => build savedTrace ltar?
          finally
            if let some lock ← held.swap none then lock.releasePublishing
        -- Maps the input to the cached outputs `arts`
        let cacheOutputs (arts : ModuleOutputArtifacts) (ltar? : Option Artifact)
            (claim? : Option HeldClaim) : JobM (ClaimLoop ModuleOutputArtifacts) := do
          -- The trace holds the log of the action that produced the outputs (their replay, restore
          -- by input hash, unpack or build), and their archive mark
          let current ← readTraceFile mod.traceFile
          let arts := {arts with
            ltar? := arts.ltar? <|> ltar?
            heldEntry? := current.moduleOutputDescrs?.bind (·.heldEntry?)
          }
          let log := current.log
          -- Queued before the local mapping is written: a build that finds the mapping never
          -- compiles (or queues) this input. After a crash between the two, the next build
          -- restores the outputs through the trace without queueing them, so they stay queued once.
          -- A queue line or a mapping would name artifacts that the cache does not hold. The supersede
          -- rule (`Cache.writeOutputsCore`) keeps accepted outputs until a source compile replaces them.
          -- Outputs of a compile whose read record is not the one the key covers (`Module.buildLean`) get no mapping
          -- and no queue line: the key does not describe them
          let keyed := (← ModuleReads.load mod.readsFile (fresh := false)).known
          unless arts.cacheSkipped || !keyed do
            if (← compiledHere) then
              -- `lake cache push` packs the per-file outputs into the archive it uploads
              queueCompiledOutputs claim? mod.pkg depTrace.hash mod.name.toString
                (some presetup.srcHash) (toJson {arts.descrs with ltar? := none}) log
                (publish := (← localRuntimeDigest).isSome)
            mod.publishMapping <|
              (← getLakeCache).writeOutputs mod.pkg.cacheScope depTrace.hash arts.descrs (log := log)
                (fromArchive := current.fromArchive) (usageKeep? := current.usageKeep?)
          return .done arts
        let uncacheable (ltar? : Option Artifact) : JobM (ClaimLoop ModuleOutputArtifacts) := do
          let arts ← mod.computeArtifacts presetup.isModule presetup.postponeCompile
          return .done {arts with ltar? := arts.ltar? <|> ltar?}
        if !status.isUpToDate then
          -- The decision runs first (`Module.decideModule`): a kept module claims nothing, and publishes its outputs by
          -- input hash with its control generation, which a build of another generation takes as stale. Before it
          -- compiles, a build that writes the shared remote cache claims the input. While another build holds the claim,
          -- the job waits, then fetches again. `withLock` releases the input lock before the wait: the run after it
          -- takes the lock again.
          withLock fun _ ltar? => do
            let spec? ← match ← decideLocal presetup depTrace line? with
              | .kept arts keep parts =>
                -- A keep publishes its outputs by input hash, with its store and generation (`Module.publishKept`)
                let arts := {arts with ltar? := arts.ltar? <|> ltar?}
                return .done (← mod.publishKept presetup depTrace arts keep parts)
              | .compile spec? => pure spec?
            match ← claimInput mod.pkg depTrace.hash sawDone with
            | .wait wait => return .wait wait
            | .compile claim? =>
              withClaim claim? do
                let arts ← buildLocal presetup (some restore) spec?
                cacheOutputs arts ltar? claim?
        else
          -- Whether the build directory holds the outputs the saved trace describes
          let exist ← mod.checkArtifactsExist presetup.isModule presetup.postponeCompile
          if exist then
            ModuleLine.noteReplay line? savedTrace.remote?
            let kept? ← withClaim none do
              unless status.isCacheable do return some (← uncacheable ltar?)
              let some arts ← mod.keepOutputs? presetup.isModule presetup.postponeCompile
                  savedTrace (cacheWith? := some restore)
                | return none
              -- Outputs a keep restored get no Lake cache mapping: only a compile's outputs are found by input hash,
              -- so that no cache route reuses them without the decision
              if savedTrace.usageKeep?.isSome then return some (.done {arts with ltar? := arts.ltar? <|> ltar?})
              some <$> cacheOutputs arts ltar? none
            if let some r := kept? then return r
          -- The unpack or rebuild and the caching count as a running compile (`withClaim`); the
          -- wait for the input lock does not
          withLock fun _ ltar? => withClaim none do
            -- Restoring from the archive stamps the trace with the current input hash, so only
            -- missing outputs after a verified hash match are restored
            let contribSha? ← if !exist && status == .hashUpToDate then
              if (← unpackLocalLtar depTrace.hash) then
                -- the archive restores the outputs its trace records, the contribution record's SHA-256 among them
                pure ((← readTraceFile mod.traceFile).moduleOutputDescrs? >>= (·.contribSha256?))
              else (·.contribSha256?) <$> mod.buildLean presetup
            else
              -- Rebuilds outputs that exist, which `keepOutputs?` rejected, and missing ones after
              -- an mtime-only match, which leaves the hash unconfirmed
              (·.contribSha256?) <$> mod.buildLean presetup
            if status.isCacheable then
              cacheOutputs (← mod.cacheCompiledArtifacts presetup contribSha? restore) ltar? none
            else
              uncacheable ltar?
    else .done <$> do
      let status ← savedTrace.replayIfUpToDate' (oldTrace := presetup.srcMTime) mod depTrace
      if status.isUpToDate then
        if (← mod.checkArtifactsExist presetup.isModule presetup.postponeCompile) then
          -- Replayed on its trusted hashes only while its outputs are the trace's (else they are removed)
          if let some objs ← mod.outputsAtRest savedTrace then
            ModuleLine.noteReplay line? savedTrace.remote?
            let arts ← mod.computeArtifacts presetup.isModule presetup.postponeCompile
            return arts.withObjs objs
        -- As above: restore on a hash match and rebuild on a mtime match.
        if status == .hashUpToDate then
          unless (← unpackLocalLtar depTrace.hash) do
            discard <| mod.buildLean presetup
        else
          discard <| mod.buildLean presetup
        mod.computeArtifacts presetup.isModule presetup.postponeCompile
      else
        if (← mod.pkg.isArtifactCacheReadable) && !(← getNoRestore) then
          match (← fetchFromCache? presetup savedTrace true line?) with
          | .complete arts =>
              return arts
          | .incomplete savedTrace ltar? =>
            if (← savedTrace.replayIfUpToDate (oldTrace := presetup.srcMTime) mod depTrace) then
              if let some objs ← mod.outputsAtRest savedTrace then
                ModuleLine.noteReplay line? savedTrace.remote?
                let arts ← mod.computeArtifacts presetup.isModule presetup.postponeCompile
                return {arts.withObjs objs with ltar? := arts.ltar? <|> ltar?}
            decideOrBuildLocal presetup depTrace line?
        else
          decideOrBuildLocal presetup depTrace line?
  /-
  The decision of a stale module (`Module.decideModule`), unless the build writes nothing (`--no-build`), where a keep,
  which writes the outputs, needs a build too. In service mode a keep is the line's result (`ModuleLine.noteKept`).
  -/
  decideLocal (presetup : ModulePreSetup) (depTrace : BuildTrace) (line? : Option ModuleLine) :
      JobM DecideOutcome := do
    if (← getNoBuild) then return .compile none
    let outcome ← mod.decideModule presetup depTrace
    if outcome matches .kept .. then ModuleLine.noteKept line? none
    return outcome
  /-
  Compiles a module on this machine (`Module.buildLean`) with the COMPILE.json `spec?` of the decision, with
  `cacheWith?` saving the outputs to the cache.
  -/
  buildLocal (presetup : ModulePreSetup) (cacheWith? : Option Bool) (spec? : Option Lake.Usage.CompileSpec := none) :
      JobM ModuleOutputArtifacts := do
    let arts ← mod.buildLean presetup (spec? := spec?)
    match cacheWith? with
    | some useLocalFile => mod.cacheCompiledArtifacts presetup arts.contribSha256? useLocalFile
    | none => return arts
  /- A stale module outside the artifact cache: kept by the decision, or compiled. -/
  decideOrBuildLocal (presetup : ModulePreSetup) (depTrace : BuildTrace) (line? : Option ModuleLine) :
      JobM ModuleOutputArtifacts := do
    match ← decideLocal presetup depTrace line? with
    | .kept arts .. => return arts
    | .compile spec? => buildLocal presetup none spec?
  -- Unpacks the module's own `.ltar` (stamped with `inputHash`) into the build directory and
  -- returns whether it did. The archive carries its own trace, which vouches only for the archive,
  -- so it must still have the hash recorded when it was packed, and its commit sidecar must bind it for `inputHash`
  -- with a commit that counts (`Module.ltarCommit?`, PC14 r11); if not, it is removed instead (the caller then
  -- rebuilds). The unpacked trace takes the sidecar's commit. The old trace and outputs (but not
  -- the archive) are removed first: leantar skips members that already exist when the trace's
  -- input hash matches, and an unpack that is killed must not leave outputs that are not the
  -- archive's next to its trace. If the unpack fails, the module's outputs, their `.hash` files and its trace are
  -- removed, so that a retry cannot replay a partial result.
  unpackLocalLtar (inputHash : Hash) : JobM Bool := do
    -- Unpacking replaces the outputs, so it counts as a build under `--no-build`.
    if (← getNoBuild) || (← getNoRestore) then return false
    mod.withPublicationLock (unpackLocalArchive inputHash)
  unpackLocalArchive (inputHash : Hash) : JobM Bool := do
    -- No archive (as when the outputs check removed an output that the trace still describes): the module compiles
    unless (← mod.ltarFile.pathExists) do return false
    let digest ← computeFileHash mod.ltarFile
    let expected? ← Hash.load? (mod.ltarFile.toString ++ ".hash")
    unless expected? == some digest do
      logWarning s!"{mod.ltarFile}: does not match the hash recorded when it was packed; rebuilding"
      mod.removeLtar
      return false
    let some commit ← mod.ltarCommit? inputHash digest | do
      logVerbose s!"{mod.ltarFile}: no commit that counts binds it for this input (PC14 r11); rebuilding"
      mod.removeLtar
      return false
    let clearUnpacked : JobM Unit := do
      removeFileIfExists mod.traceFile
      for file in #[mod.oleanFile, mod.oleanServerFile, mod.oleanPrivateFile, mod.ileanFile,
          mod.irSigFile, mod.irFile, mod.cFile, mod.bcFile, mod.readsFile, mod.qcontribFile, mod.qtraceFile] do
        removeOutputFile file
    clearUnpacked
    let unpacked ← try mod.unpackLtar mod.ltarFile inputHash commit catch e =>
      mod.clearOutputArtifacts
      mod.clearOutputHashes
      removeFileIfExists mod.traceFile
      throw e
    if let .error e := unpacked then
      clearUnpacked
      error s!"{mod.name}: could not install the archived question trace locally: {e}"
    let savedTrace ← readTraceFile mod.traceFile
    let descrs? := savedTrace.moduleOutputDescrs?
    let current ← heldKeepUsable (descrs?.bind (·.heldEntry?)) savedTrace.usageKeep? savedTrace.remote?
    let refusal? ← if current then
        mod.storedTraceRefusal? (descrs?.bind (·.qtraceSha256?)) (some mod.qtraceFile)
      else pure (some "the archive's held usage entry is unavailable")
    if let some why := refusal? then
      logVerbose s!"{mod.name}: its local archive is not reused: {why}"
      removeFileIfExists mod.traceFile
      mod.clearOutputArtifacts
      return false
    if let some descrs := descrs? then
      let (arts, _) := mod.outputArtifacts descrs (fun _ => 0)
      discard <| mod.restoreContrib arts
    return true

/-- The `ModuleFacetConfig` for the builtin `elabArtsFacet`. -/
public def Module.elabArtsFacetConfig : ModuleFacetConfig elabArtsFacet :=
  mkFacetJobConfig recBuildElabArts

@[inline] def Module.fetchOLeanCore
  (facet : String) (f : ModuleOutputArtifacts → Option Artifact) (errMsg : String) (mod : Module)
: FetchM (Job FilePath) := do
  (← mod.elabArts.fetch).mapM (sync := true) fun arts => do
      let some art := f arts
        | error errMsg
      /-
      Avoid recompiling unchanged OLean files.
      OLean files transitively include their imports.
      However, imports are pre-resolved by Lake, so they are not included in their trace.
      -/
      newTrace s!"{mod.name.toString}:{facet}"
      addTrace art.trace
      return art.path

/-- The `ModuleFacetConfig` for the builtin `oleanFacet`. -/
public def Module.oleanFacetConfig : ModuleFacetConfig oleanFacet :=
  mkFacetJobConfig <| fetchOLeanCore "olean" (·.olean)
    "No olean generated. This is likely an error in Lean or Lake."

/-- The `ModuleFacetConfig` for the builtin `oleanServerFacet`. -/
public def Module.oleanServerFacetConfig : ModuleFacetConfig oleanServerFacet :=
  mkFacetJobConfig <| fetchOLeanCore "olean.server" (·.oleanServer?) noServerOLeanError

/-- The `ModuleFacetConfig` for the builtin `oleanPrivateFacet`. -/
public def Module.oleanPrivateFacetConfig : ModuleFacetConfig oleanPrivateFacet :=
  mkFacetJobConfig <| fetchOLeanCore "olean.private" (·.oleanPrivate?) noPrivateOLeanError

/-- The `ModuleFacetConfig` for the builtin `ileanFacet`. -/
public def Module.ileanFacetConfig : ModuleFacetConfig ileanFacet :=
  mkFacetJobConfig fun mod => do
    (← mod.elabArts.fetch).mapM (sync := true) fun arts => do
      let art := arts.ilean
      /-
      Avoid recompiling unchanged Ilean files.
      Ilean files are assumed to only incorporate their own content
      and not transitively include their inputs (e.g., imports).
      Lean also produces LF-only Ilean files, so no line ending normalization.
      -/
      newTrace s!"{mod.name.toString}:ilean"
      addTrace art.trace
      return art.path

/--
Recursively fetch the module's code generation artifacts.

Unless code generation was postponed, elaboration already produced them.
Otherwise, `leanir` runs once elaboration (`elabArts`) has produced the `.olean`, under a trace of the module's parts,
the imports that `leanir` loads (`irSigTrace`), and what runs it: the compiler and the core modules whose IR it reads
(`BuildContext.leanTrace`), `leanir`'s own files and runtime (`leanirTrace`), and its configuration (the module's
options and package, which its setup hands it).
-/
def Module.recBuildIRArts (mod : Module) : FetchM (Job ModuleOutputArtifacts) := do
  withRegisterJob s!"{mod.name}:irArts" do
  let elabJob ← mod.elabArts.fetch
  elabJob.mapM fun elabArts => do
    -- Already complete because `elabArts` waits on it
    let presetup ← (← mod.presetup.fetch).await
    -- The setup's trace, which the `elabArts` job's is too before `fetchCore` mixes the timeout rule into it
    setTrace presetup.trace
    -- The hash of the module's trace and Lake cache entry when its job did not build it on the service: the
    -- `elabArts` job's, into which `fetchCore` mixes the timeout rule
    let jobHash := elabJob.getTrace.hash
    unless elabArts.c?.isNone do
      let elabArts ← trackOutputsIfEnabled jobHash elabArts
      return elabArts
    let depTrace := BuildTrace.nil s!"{mod.name} (leanir)"
      |>.mix (← importAllTrace elabArts) |>.mix presetup.irSigTrace
      |>.mix (← getBuildContext).leanTrace |>.mix (← leanirTrace)
      |>.mix (Module.recFetchPreSetup.traceOptions presetup.leanOptions "options")
      |>.mix (pureTrace mod.pkg.id? "Package.id?")
    let upToDate ← buildUnlessUpToDate? (oldTrace := presetup.srcMTime) mod.irFile depTrace mod.irTraceFile do
      createParentDirs mod.irSetupFile
      -- `leanir` imports at the `.exported` level whatever the options (`LeanIR`)
      let irSetup ← mkModuleSetup mod presetup .leanir (atServer := false)
      let irSetup := if let some own := irSetup.importArts.find? mod.name then
          {irSetup with importArts := irSetup.importArts.insert mod.name (elabArts.importArtifacts own)}
        else irSetup
      mod.fetchOutputs #["olean", "olean.server", "olean.private"] (some elabArts)
      fetchImportOutputs irSetup.importArts
      writeSetupFile irSetup mod.irSetupFile
      mod.clearIROutputArtifacts
      compileLeanIR mod.irSetupFile mod.irFile mod.cFile (← getLeanPath) (← getLeanir)
    let arts ← mod.computeIRArtifacts elabArts upToDate
    let arts ← adjustMTime arts mod.irTraceFile
    let arts ← trackOutputsIfEnabled jobHash arts
    return arts
where
  importAllTrace arts := do
    let allArtsTrace := BuildTrace.nil s!"{mod.name}:importAllArts"
    if arts.isModule then
      let some oleanServer := arts.oleanServer?
        | error noServerOLeanError
      let some oleanPrivate := arts.oleanPrivate?
        | error noPrivateOLeanError
      return allArtsTrace.mix
          arts.olean.trace |>.mix oleanServer.trace |>.mix oleanPrivate.trace
    else
      return allArtsTrace.mix arts.olean.trace
  /-
  Records the module's archive in the `-o` outputs file, under the hash of the trace and the Lake
  cache entry that its job's service action wrote (`serviceInputHashes`), else under `jobHash`.
  A later promotion of the module replaces the entry (`Module.promote`). A module whose compile has
  no key gets no entry, as it gets no Lake cache entry (the cache step's rule, by its saved read
  record): `jobHash` is the key every fresh tree computes, so `lake cache put` would publish outputs
  it does not describe. `cacheSkipped` alone does not say so, since a replay or a restore of such
  outputs computes them afresh. Outputs a keep restored (a trace with `usageKeep`) get no entry
  either: a restore by input hash takes no decision, so it would keep them across a change of the
  control's store or generation. A module whose trace does not count gets no archive and no entry,
  with a warning naming it (`Module.packLtar`).
  -/
  trackOutputsIfEnabled (jobHash : Hash) arts : JobM ModuleOutputArtifacts := do
    if arts.untraced || arts.cacheSkipped then return arts
    -- An unmeasured runtime publishes nothing (plan task 4.21): the `-o` file gets no entry
    if (← localRuntimeDigest).isNone then return arts
    if let some ref ← Internal.getOutputsRef? mod.pkg then
      unless (← ModuleReads.load mod.readsFile (fresh := false)).known do return arts
      if (← readTraceFile mod.traceFile).usageKeep?.isSome then return arts
      let hashes ← (← moduleBuildState).publication.atomically (m := BaseIO) (return (← get).hashes)
      let inputHash := (hashes.find? mod.name).getD jobHash
      if arts.ltar?.isNone && (← mod.countingTraceCommit?).isNone then
        logWarning s!"{mod.name}: no `-o` entry: its trace does not count (no commit of a build covers it), so Lake \
          packs no archive of it"
        return arts
      let (arts, ltar) ← id do
        if let some ltar := arts.ltar? then pure (arts, ltar) else
        let ltar ← mod.packLtar arts (fun a exts => mod.fetchOutputs exts (some a))
        pure ({arts with ltar? := some ltar}, ltar)
      ref.insert inputHash (toJson ltar.descr) (mod.platformIndependent.getD false)
      return arts
    return arts

/-- The `ModuleFacetConfig` for the builtin `irArtsFacet`. -/
public def Module.irArtsFacetConfig : ModuleFacetConfig irArtsFacet :=
  mkFacetJobConfig recBuildIRArts

/-- The `ModuleFacetConfig` for the builtin `leanArtsFacet`. -/
public def Module.leanArtsFacetConfig : ModuleFacetConfig leanArtsFacet :=
  mkFacetJobConfig (memoize := false) (·.irArts.fetch)

@[inline] def Module.fetchIRArtCore
  (facet : String) (f : ModuleOutputArtifacts → Option Artifact) (errMsg : String) (mod : Module)
: FetchM (Job FilePath) := do
  (← mod.irArts.fetch).mapM (sync := true) fun arts => do
    let some art := f arts
      | error errMsg
    newTrace s!"{mod.name.toString}:{facet}"
    addTrace art.trace
    return art.path

/-- The `ModuleFacetConfig` for the builtin `irSigFacet`. -/
public def Module.irSigFacetConfig : ModuleFacetConfig irSigFacet :=
  mkFacetJobConfig <| fetchIRArtCore "ir.sig" (·.irSig?) noIRSigError

/-- The `ModuleFacetConfig` for the builtin `irFacet`. -/
public def Module.irFacetConfig : ModuleFacetConfig irFacet :=
  mkFacetJobConfig <| fetchIRArtCore "ir" (·.ir?) noIRError

/-- The `ModuleFacetConfig` for the builtin `cFacet`. -/
public def Module.cFacetConfig : ModuleFacetConfig cFacet :=
  mkFacetJobConfig fun mod => do
    (← mod.irArts.fetch).mapM (sync := true) fun arts => do
      let some art := arts.c?
        | error noCError
      /-
      Avoid recompiling unchanged C files.
      C files are assumed to only incorporate their own content
      and not transitively include their inputs (e.g., imports).
      They do, however, include `lean/lean.h`.
      Lean also produces LF-only C files, so no line ending normalization.
      -/
      newTrace s!"{mod.name.toString}:c"
      addTrace art.trace
      addLeanTrace
      return art.path

/-- The `ModuleFacetConfig` for the builtin `bcFacet`. -/
public def Module.bcFacetConfig : ModuleFacetConfig bcFacet :=
  mkFacetJobConfig fun mod => do
    (← mod.irArts.fetch).mapM (sync := true) fun arts => do
      let some art := arts.bc?
        | error "No LLVM bitcode generated. Ensure your Lean version supports the LLVM backend."
      /-
      Avoid recompiling unchanged bitcode files.
      Bitcode files are assumed to only depend on their content
      and not transitively on their inputs (e.g., imports).
      -/
      newTrace s!"{mod.name.toString}:bc"
      addTrace art.trace
      return art.path

@[inline] def Package.getLeanIncludeDir? (pkg : Package) : JobM (Option (FilePath × BuildTrace)) := do
  if pkg.bootstrap then
    (← getBuildContext).leanIncludeDirs[pkg.wsIdx]?.join.getDM do
        error "failed to fetch trace of the Lean include directory"
  else return none

/-- Gives the module a service record before the service takes its C file (`Module.serviceFor`), and returns its C
file after a promotion of this process. -/
def Module.serviceC? (mod : Module) (s : RemoteSession) (file : FilePath) :
    JobM (Except PromotionError (Option Artifact × Option RemoteExec.RecordOutput)) := do
  let service ← match ← mod.serviceFor s with
    | .ok service => pure service
    | .error e => return .error e
  let c? := service.promoted?.bind (·.c?)
  let out? := service.record?.bind (·.outputs.get? "c")
  if c?.isSome || !(← file.pathExists) then return .ok (c?, out?)
  let some out := out? | return .ok (c?, none)
  let mode ← Lean.ModuleUsage.fileMode file
  let same := (← serviceOutputBytes? file out).isSome &&
    mode.any (fun mode => (mode &&& 0o111 != 0) == out.executable)
  return .ok (c?, if same then some out else none)

def Module.fetchCSource (mod : Module) : JobM Unit := do
  let arts ← (← mod.irArts.fetch).await
  mod.fetchOutputs #["c"] (some arts)

/--
Recursively build the module's object file from its C file produced by `lean`
with `-DLEAN_EXPORTING` set, which exports Lean symbols defined within the C files.
In service mode, `buildModuleO` builds it (`CCompile`).
-/
def Module.recBuildLeanCToOExport (self : Module) : FetchM (Job FilePath) := do
  let suffix := if (← getIsVerbose) then " (with exports)" else ""
  withRegisterJob s!"{self.name}:c.o{suffix}" <| withCurrPackage self.pkg do
  let leancArgs := self.leancArgs ++ #["-DLEAN_EXPORTING"]
  let leanIncludeDir? ← self.pkg.getLeanIncludeDir?
  buildModuleO self "c.o.export" self.coExportFile (← self.c.fetch) self.weakLeancArgs leancArgs
    leanIncludeDir? (srcName? := self.cFile) (promote := self.serviceC?)
    (fetchSource := self.fetchCSource)

/-- The `ModuleFacetConfig` for the builtin `coExportFacet`. -/
public def Module.coExportFacetConfig : ModuleFacetConfig coExportFacet :=
  mkFacetJobConfig Module.recBuildLeanCToOExport

/--
Recursively build the module's object file from its C file produced by `lean`.
This version does not export any Lean symbols.
In service mode, `buildModuleO` builds it (`CCompile`).
-/
def Module.recBuildLeanCToONoExport (self : Module) : FetchM (Job FilePath) := do
  let suffix := if (← getIsVerbose) then " (without exports)" else ""
  withRegisterJob s!"{self.name}:c.o{suffix}" <| withCurrPackage self.pkg do
  let leanIncludeDir? ← self.pkg.getLeanIncludeDir?
  buildModuleO self "c.o.noexport" self.coNoExportFile (← self.c.fetch) self.weakLeancArgs
    self.leancArgs leanIncludeDir? (srcName? := self.cFile) (promote := self.serviceC?)
    (fetchSource := self.fetchCSource)

/-- The `ModuleFacetConfig` for the builtin `coNoExportFacet`. -/
public def Module.coNoExportFacetConfig : ModuleFacetConfig coNoExportFacet :=
  mkFacetJobConfig recBuildLeanCToONoExport

/-- The `ModuleFacetConfig` for the builtin `coFacet`. -/
public def Module.coFacetConfig : ModuleFacetConfig coFacet :=
  mkFacetJobConfig (memoize := false) fun mod =>
    if Platform.isWindows then mod.coNoExport.fetch else mod.coExport.fetch

/-- Recursively build the module's object file from its bitcode file produced by `lean`. -/
def Module.recBuildLeanBcToO (self : Module) : FetchM (Job FilePath) := do
  withRegisterJob s!"{self.name}:bc.o" <| withCurrPackage self.pkg do
  Internal.buildLeanO self.bcoFile (← self.bc.fetch) self.weakLeancArgs self.leancArgs
    (fetchSource := do self.fetchOutputs #["bc"] (some (← (← self.elabArts.fetch).await)))

/-- The `ModuleFacetConfig` for the builtin `bcoFacet`. -/
public def Module.bcoFacetConfig : ModuleFacetConfig bcoFacet :=
  mkFacetJobConfig recBuildLeanBcToO

/-- The `ModuleFacetConfig` for the builtin `oExportFacet`. -/
public def Module.oExportFacetConfig : ModuleFacetConfig oExportFacet :=
  mkFacetJobConfig (memoize := false) fun mod =>
    match mod.backend with
    | .default | .c => mod.coExport.fetch
    | .llvm => mod.bco.fetch

/-- The `ModuleFacetConfig` for the builtin `oNoExportFacet`. -/
public def Module.oNoExportFacetConfig : ModuleFacetConfig oNoExportFacet :=
  mkFacetJobConfig (memoize := false) fun mod =>
    match mod.backend with
    | .default | .c => mod.coNoExport.fetch
    | .llvm => error "the LLVM backend only supports exporting Lean symbols"

/-- The `ModuleFacetConfig` for the builtin `oFacet`. -/
public def Module.oFacetConfig : ModuleFacetConfig oFacet :=
  mkFacetJobConfig (memoize := false) fun mod =>
    match mod.backend with
    | .default | .c => mod.co.fetch
    | .llvm => mod.bco.fetch

def recComputeModuleLinkInfo
  (root : Module) (shouldExport : Bool)
: FetchM (Job ModuleLinkInfo) := do
  /-
  Remark: We must build the root before we fetch the transitive imports
  so that errors in the import block of transitive imports will not kill this
  job before the root is built.
  -/
  let mut objJobs := #[]
  let mut libJobs := #[]
  for facet in root.nativeFacets shouldExport do
    objJobs := objJobs.push <| ← facet.fetch root
  let some imports ← (← root.transImports.fetch).waitUnlessCanceled?
    | error s!"bad imports (see the '{root.name.toString}' job for details)"
  for mod in imports do
    for facet in mod.nativeFacets shouldExport do
      objJobs := objJobs.push <| ← facet.fetch mod
  for link in root.lib.moreLinkObjs do
    objJobs := objJobs.push <| ← link.fetchIn root.pkg
  let libs := imports.foldl (·.insert ·.lib) OrdHashSet.empty |>.toArray
  for lib in libs do
    for link in lib.moreLinkObjs do
      objJobs := objJobs.push <| ← link.fetchIn lib.pkg
    for link in lib.moreLinkLibs do
      libJobs := libJobs.push <| ← link.fetchIn lib.pkg
  for link in root.lib.moreLinkLibs do
    libJobs := libJobs.push <| ← link.fetchIn root.pkg
  let deps := (← (← root.pkg.transDeps.fetch).await).push root.pkg
  for dep in deps do
    for lib in dep.externLibs do
      objJobs := objJobs.push <| ← lib.static.fetch
  let objsJob := Job.collectArray objJobs "Module.moreLinkObjs"
  let libsJob := Job.collectArray libJobs "Module.moreLinkLibs"
  objsJob.bindM (sync := true) fun objs =>
  libsJob.mapM (sync := true) fun libs => do
    addPureTrace root.lib.linkArgs "Module.moreLinkArgs"
    addPureTrace root.lib.weakLinkArgs "Module.weakLinkArgs"
    setTraceCaption s!"{root.name.toString}:linkInfo"
    let args := root.lib.weakLinkArgs ++ root.lib.linkArgs
    return {args, objs, libs}

/-- The `ModuleFacetConfig` for the builtin `linkInfoExportFacet`. -/
public def Module.linkInfoExportFacetConfig : ModuleFacetConfig linkInfoExportFacet :=
  mkFacetJobConfig (buildable := false) <| recComputeModuleLinkInfo (shouldExport := true)

/-- The `ModuleFacetConfig` for the builtin `linkInfoNoExportFacet`. -/
public def Module.linkInfoNoExportFacetConfig : ModuleFacetConfig linkInfoNoExportFacet :=
  mkFacetJobConfig (buildable := false) <| recComputeModuleLinkInfo (shouldExport := false)

/--
Recursively build the shared library of a module
(e.g., for `--load-dynlib` or `--plugin`).
In service mode, `buildNativeSharedLib` decides whether the build service links it (`LinkShared`).
-/
def Module.recBuildDynlib (mod : Module) : FetchM (Job Dynlib) :=
  withRegisterJob s!"{mod.name}:dynlib" <| withCurrPackage mod.pkg do
  /-
  Fetch the module's object files.

  NOTE: The `moreLinkObjs` of the module's library are not included
  here because they would then be linked to the dynlib of each module of the library.
  On Windows, were module dynlibs must be linked with those of their imports, this would
  result in duplicate symbols when one library module imports another of the same library.
  -/
  let objJobs ← (mod.nativeFacets true).mapM (·.fetch mod)
  -- Fetch dependencies' dynlibs
  let libJobs ← id do
    let imps ← (← mod.imports.fetch).await
    let libJobs ← mod.fetchImportLibs imps true true
    let libJobs ← mod.lib.moreLinkLibs.foldlM
      (·.push <$> ·.fetchIn mod.pkg) libJobs
    let libJobs ← mod.pkg.externLibs.foldlM
      (·.push <$> ·.dynlib.fetch) libJobs
    return libJobs
  buildNativeSharedLib .linkShared s!"{mod.name}:dynlib" (some (remoteModulePluginPath mod))
    mod.dynlibName mod.dynlibFile objJobs libJobs mod.weakLinkArgs mod.linkArgs (plugin := true)

/-- The `ModuleFacetConfig` for the builtin `dynlibFacet`. -/
public def Module.dynlibFacetConfig : ModuleFacetConfig dynlibFacet :=
  mkFacetJobConfig recBuildDynlib

/--
A name-configuration map for the initial set of
Lake module facets (e.g., `imports`, `c`, `o`, `dynlib`).
-/
public def Module.initFacetConfigs : DNameMap ModuleFacetConfig :=
  DNameMap.empty
  |>.insert inputFacet inputFacetConfig
  |>.insert leanFacet leanFacetConfig
  |>.insert headerFacet headerFacetConfig
  |>.insert importsFacet importsFacetConfig
  |>.insert transImportsFacet transImportsFacetConfig
  |>.insert precompileImportsFacet precompileImportsFacetConfig
  |>.insert importInfoFacet importInfoFacetConfig
  |>.insert presetupFacet presetupFacetConfig
  |>.insert setupFacet setupFacetConfig
  |>.insert depTraceFacet depTraceFacetConfig
  |>.insert depHashFacet depHashFacetConfig
  |>.insert depsFacet depsFacetConfig
  |>.insert leanArtsFacet leanArtsFacetConfig
  |>.insert elabArtsFacet elabArtsFacetConfig
  |>.insert irArtsFacet irArtsFacetConfig
  |>.insert importArtsFacet importArtsFacetConfig
  |>.insert importAllArtsFacet importAllArtsFacetConfig
  |>.insert exportInfoFacet exportInfoFacetConfig
  |>.insert metaExportInfoFacet metaExportInfoFacetConfig
  |>.insert ltarFacet ltarFacetConfig
  |>.insert oleanFacet oleanFacetConfig
  |>.insert oleanServerFacet oleanServerFacetConfig
  |>.insert oleanPrivateFacet oleanPrivateFacetConfig
  |>.insert ileanFacet ileanFacetConfig
  |>.insert irSigFacet irSigFacetConfig
  |>.insert irFacet irFacetConfig
  |>.insert cFacet cFacetConfig
  |>.insert bcFacet bcFacetConfig
  |>.insert coFacet coFacetConfig
  |>.insert coExportFacet coExportFacetConfig
  |>.insert coNoExportFacet coNoExportFacetConfig
  |>.insert bcoFacet bcoFacetConfig
  |>.insert oFacet oFacetConfig
  |>.insert oExportFacet oExportFacetConfig
  |>.insert oNoExportFacet oNoExportFacetConfig
  |>.insert linkInfoExportFacet linkInfoExportFacetConfig
  |>.insert linkInfoNoExportFacet linkInfoNoExportFacetConfig
  |>.insert dynlibFacet dynlibFacetConfig

@[inherit_doc Module.initFacetConfigs]
public abbrev initModuleFacetConfigs := Module.initFacetConfigs

/-! ## Top-Level Builds
Definitions to support `lake setup-file` and `lake lean` builds.
-/

/--
Computes the module setup of a workspace module being edited by the Lean language server,
building its imports and other dependencies. Used by `lake setup-file`.

Due to its exclusive use as a top-level build, it does not construct a proper trace state.
-/
def setupEditedModule
  (mod : Module) (header : ModuleHeader)
: FetchM (Job ModuleSetup) := do
  let extraDepJob ← mod.lib.extraDep.fetch
  let directImports ← header.imports.mapM fun imp => do
    return ⟨imp, ← findModule? imp.module⟩
  let fileName := (FilePath.join "." mod.relLeanFile).toString
  let localImports := directImports.filterMap (·.module?)
  let impInfoJob ← fetchImportInfo fileName mod.pkg.keyName mod.name header
    (allowNonModules := mod.allowNonModules)
  let precompileImports ←
    if mod.shouldPrecompileImports then
      (← computeTransImportsAux fileName localImports).await
    else
      (← computePrecompileImportsAux fileName localImports).await
  let impLibsJob ← Job.collectArray (traceCaption := "import dynlibs") <$>
    mod.fetchImportLibs precompileImports mod.shouldPrecompile mod.shouldPrecompileImports
  let externLibsJob ← Job.collectArray (traceCaption := "package external libraries") <$>
    if mod.shouldPrecompileImports then mod.pkg.externLibs.mapM (·.dynlib.fetch) else pure #[]
  let dynlibsJob ← mod.dynlibs.fetchIn mod.pkg "module dynlibs"
  let pluginsJob ← mod.plugins.fetchIn mod.pkg "module plugins"
  extraDepJob.bindM (sync := true) fun _ => do
  impInfoJob.bindM (sync := true) fun _ => do
  impLibsJob.bindM (sync := true) fun impLibs => do
  externLibsJob.bindM (sync := true) fun externLibs => do
  dynlibsJob.bindM (sync := true) fun dynlibs => do
  pluginsJob.mapM fun plugins => do
    let {dynlibs, plugins} ← computeModuleDeps impLibs externLibs dynlibs plugins
    let level := importerLevel header.isModule
    let transImpArts ← fetchTransImportArts mod.name directImports level .server
    fetchImportOutputs transImpArts
    fetchNativeLibraries (dynlibs ++ plugins)
    let s : StaticSetup := {name := mod.name, level, package? := mod.pkg.id?, options := mod.serverOptions}
    return s.toSetup transImpArts (dynlibs.map (·.path)) (plugins.map (·.path))

/--
Computes the module setup of Lean code external to the workspace,
building its imports and other dependencies.

This is used by `lake setup-file` to configure modules for the Lean server and by `lake lean`
to build the dependencies of the file and generate the data for `lean --setup`.

Due to its exclusive use as a top-level build, it does not construct a proper trace state.
-/
def setupExternalModule
  (fileName : String) (header : ModuleHeader) (leanOpts : LeanOptions)
: FetchM (Job ModuleSetup) := do
  let root ← getRootPackage
  let extraDepJob ← root.extraDep.fetch
  let imports ← header.imports.mapM fun imp => do
    return ⟨imp, ← findModule? imp.module⟩
  let localImports := imports.filterMap (·.module?)
  let impInfoJob ← fetchImportInfo fileName .anonymous .anonymous header
  let precompileImports ← (← computePrecompileImportsAux fileName localImports).await
  let impLibsJob ← fetchImportLibs precompileImports
  let externLibsJob ← Job.collectArray <$>
    if root.precompileModules then root.externLibs.mapM (·.dynlib.fetch) else pure #[]
  let dynlibsJob ← root.dynlibs.fetchIn root
  let pluginsJob ← root.plugins.fetchIn root
  extraDepJob.bindM (sync := true) fun _ =>
  impInfoJob.bindM (sync := true) fun _ =>
  impLibsJob.bindM (sync := true) fun impLibs =>
  dynlibsJob.bindM (sync := true) fun dynlibs =>
  pluginsJob.bindM (sync := true) fun plugins =>
  externLibsJob.mapM fun externLibs => do
    let {dynlibs, plugins} ← computeModuleDeps impLibs externLibs dynlibs plugins
    let level := importerLevel header.isModule
    let transImpArts ← fetchTransImportArts .anonymous imports level .server
    fetchImportOutputs transImpArts
    fetchNativeLibraries (dynlibs ++ plugins)
    let s : StaticSetup := {name := `_unknown, level, package? := none, options := leanOpts}
    return s.toSetup transImpArts (dynlibs.map (·.path)) (plugins.map (·.path))

/--
Computes the module setup of edited Lean code for the Lean language server,
building its imports and other dependencies. Used by `lake setup-file`.

Due to its exclusive use as a top-level build, it does not construct a proper trace state.
-/
public def setupServerModule
  (fileName : String) (path : FilePath) (header? : Option ModuleHeader)
: FetchM (Job ModuleSetup) :=
  withRegisterJob s!"setup-file {fileName}" do
  let header ← header?.getDM do
    Lean.parseImports' (← IO.FS.readFile path) fileName
  if let some mod ← findModuleBySrc? path then
    logVerbose s!"file identified as module: {mod.name}"
    setupEditedModule mod header
  else
    setupExternalModule fileName header (← getServerOptions)

/--
Computes the arguments required to evaluate the Lean file with `lean`,
building its imports and other dependencies. Used by `lake lean`.

Due to its exclusive use as a top-level build, it does not construct a proper trace state.
-/
public def prepareLeanCommand
  (leanFile : FilePath) (moreArgs : Array String := #[])
: FetchM (Job IO.Process.SpawnArgs) :=
  withRegisterJob s!"prepare lean {leanFile}" do
  let some path ← resolvePath? leanFile
    | error s!"file not found: {leanFile}"
  if let some mod ← findModuleBySrc? path then
    logVerbose s!"file identified as module: {mod.name}"
    -- It keeps no output, so it takes every part of each import, as the server does (`ImportArtsFor.server`)
    (← mod.presetup.fetch).mapM fun presetup => do
      let setup ← mkModuleSetup mod presetup .server
      fetchImportOutputs setup.importArts
      fetchNativeFiles (setup.dynlibs ++ setup.plugins.map (·.path))
      mkSpawnArgs path setup mod.leanArgs
  else
    let header ← Lean.parseImports' (← IO.FS.readFile path) leanFile.toString
    let setupJob ← setupExternalModule leanFile.toString header (← getLeanOptions)
    setupJob.mapM (sync := true) fun setup => do
      mkSpawnArgs path setup (← getLeanArgs)
where
  mkArgs leanFile setup cfgArgs := do
    let args := cfgArgs.push leanFile.toString
    let (h, setupFile) ← IO.FS.createTempFile
    let contents := (toJson setup).compress
    logVerbose s!"module setup: {contents}"
    h.putStr contents
    let args := args ++ #["--setup", setupFile.toString]
    return args
  mkSpawnArgs leanFile setup cfgArgs := do
    let args ← mkArgs leanFile setup cfgArgs
    let spawnArgs : IO.Process.SpawnArgs := {
      args := args ++ moreArgs
      cmd := (← getLean).toString
      env := (← getAugmentedEnv)
    }
    logVerbose (mkCmdLog spawnArgs)
    return spawnArgs
