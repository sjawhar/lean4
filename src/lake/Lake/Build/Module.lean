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
import Lake.Config.UsagePlan
import Lake.Build.UsageCutoff
import Lake.Build.UsageDecide
import Lake.Build.UsagePack
import Lake.Util.BuildSlots
import Lake.Util.Proc
import Lake.Build.Job.Register
import Lake.Build.Common
import Lake.Build.InputLock
import Lake.Build.RemoteExec
import Lake.Build.RemoteCache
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

/-- `UsagePlan.importsAtServerLevel` for the module `mod` with its setup `presetup`. -/
@[inline] def Module.importsAtServer (mod : Module) (presetup : ModulePreSetup) : Bool :=
  UsagePlan.importsAtServerLevel presetup.isModule presetup.leanOptions (mod.weakLeanArgs ++ mod.leanArgs)

/-- The trace of what an importer loads of the imports of `info`: at the `.server` level or not. -/
@[inline] def ModuleImportInfo.importsTrace (info : ModuleImportInfo) (atServer : Bool) : BuildTrace :=
  if atServer then info.serverTrace else info.trace

/--
Fetches the information importers of the module need, including its IR.

Importers need the IR because the language server imports at the `.server` level, where every
import's IR is loaded (see `Lean.importModulesCore`). When code generation is postponed, only
`metaExportInfo` can report it.
-/
-- TODO: Do not always include IR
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
  let keyMetadata? ← if (← getLakeEnv).usageCutoff then sourceKeyMetadata? path else pure none
  let mdata ← match keyMetadata? with
    | some mdata => pure mdata
    | none => path.metadata
  let ident := sourceStampIdentity mdata
  let (hash, header) ← mod.fetchSourceInfo mdata start ident
  let trace := {caption := path.toString, mtime := mdata.modified, hash}
  setTrace trace
  let imports ← header.imports.mapM fun imp => do
    return ⟨imp, (← findModule? imp.module)⟩
  let srcStamp? := if keyMetadata?.isSome then some ident else none
  return {path, header, imports, trace, srcStamp?}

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
        | .ok impSet s => .ok (UsagePlan.importClosureStep impSet imp.module imp.includeSelf transImps) s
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
Computes the transitive dynamic libraries of a module's imports (`UsagePlan.importLibs`).
Modules from the same library are loaded individually, while modules
from other libraries are loaded as part of the whole library.
-/
def Module.fetchImportLibs
  (self : Module) (imps : Array Module)
  (precompileModules : Bool) (precompileImports : Bool)
: FetchM (Array (Job Dynlib)) := do
  let libs := UsagePlan.importLibs (some self.lib.name) imps (·.lib.name) (·.lib.shouldPrecompile)
    precompileModules precompileImports
  libs.mapM fun
    | .module imp => imp.dynlib.fetch
    | .library imp => imp.lib.shared.fetch

/--
Fetches the library dynlibs of a list of non-local imports (`UsagePlan.importLibs`).
Modules are loaded as part of their whole library.
-/
def fetchImportLibs
  (mods : Array Module) : FetchM (Job (Array Dynlib))
:= do
  let libs := UsagePlan.importLibs none mods (·.lib.name) (·.lib.shouldPrecompile) false false
  let jobs ← libs.mapM fun
    | .module imp | .library imp => imp.lib.shared.fetch
  return Job.collectArray jobs "import dynlibs"

/--
Topologically sorts the library dependency tree by name (`UsagePlan.loadOrder`).
Libraries come *after* their dependencies.
-/
def mkLoadOrder (libs : Array Dynlib) : FetchM (Array Dynlib) := do
  match UsagePlan.loadOrder libs (·.name) (·.deps) (·.runtimeOnlyDeps) with
  | .ok order => pure order
  | .error cycle => error s!"library dependency cycle:\n{formatCycle cycle}"

structure ModuleDeps where
  dynlibs : Array Dynlib := #[]
  plugins : Array Dynlib := #[]
  deriving Inhabited, Repr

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
  let impLibs ← mkLoadOrder impLibs
  let lakeShared? ←
    if Platform.isLinux || Platform.isOSX then some <$> (·.sharedDynlib) <$> getLakeInstall else pure none
  /-
  On Linux, dynlibs that use Lake symbols are linked against `libLake_shared.so` (`--as-needed`).
  The runtime linker is not able to find `lib/lean/libLake_shared.so` on disk
  because we do not set `LD_LIBRARY_PATH`,
  and the `DT_RUNPATH` entry on `bin/lean` pointing to `lib/lean`
  is ignored when resolving transitive dependencies.
  So we load `libLake_shared.so` eagerly *in case it might be needed*
  (we don't know whether it is needed because an imported `Lake.*` module
  will not be present in `Module.transImports`).
  TODO: load as dynlib instead of as plugin,
  see https://github.com/leanprover/lean4/pull/14326

  MacOS *can* resolve the dylib but needs a plugin to run initializers,
  see https://github.com/leanprover/lean4/issues/7388
  TODO: remove macOS case once initializers are compiled correctly,
  see https://github.com/leanprover/lean4/issues/14359
  -/
  let (dynlibs, plugins) := UsagePlan.moduleLoadLists impLibs externLibs dynlibs plugins (·.plugin) lakeShared?
  return {dynlibs, plugins}

/--
The build's slot walk (`UsagePlan.walkSlots`), from the build store `snap`: a module's imports are its header's,
resolved (`Module.input`), and its slot comes from its export information (`Module.fetchExportInfo`). A setup hands
of a module-system file's public slot only the parts `UsagePlan.handedSlot` names (`UsagePlan.HandedSlot.rows?`).
-/
@[inline] def exportSlotWalk (snap : BuildStore) : UsagePlan.SlotWalk FetchM Module ModuleImport ImportArtifacts where
  name := (·.name)
  imports mod := do return (← (← fetchFrom snap mod.input).await).imports
  target := (·.module?)
  importAll := (·.importAll)
  isExported := (·.isExported)
  isMeta := (·.isMeta)
  slot mod all := do
    let info ← (← mod.fetchExportInfo snap).await
    return if all then info.allArts else info.arts
  kind arts := UsagePlan.slotKind arts.toArrays
  hand h arts :=
    match h.rows? arts.olean?.toArray arts.oleanServer?.toArray arts.irSig?.toArray arts.irParts with
    | some rows => .ofArrays rows
    | none => arts

/-- The direct imports of the module `self` that the slot walk starts from (`UsagePlan.DirectImport.ofMention?`). -/
def directImportsOf (self : Name) (imports : Array ModuleImport) : Array (UsagePlan.DirectImport Module) :=
  imports.filterMap fun imp => UsagePlan.DirectImport.ofMention? self imp.toImport imp.module?

/--
The artifacts of every module that the module `self`, whose header's resolved imports are `directImports`, loads at
`level`, as a setup for `hand` hands them (`UsagePlan.walkSlots`).
-/
def fetchTransImportArts
  (self : Name) (directImports : Array ModuleImport) (level : UsagePlan.ImporterLevel) (hand : UsagePlan.ImportArtsFor)
: FetchM (NameMap ImportArtifacts) := do
  UsagePlan.walkSlots (exportSlotWalk (← getBuildStoreSnapshot)) level hand (directImportsOf self directImports)

/-- The build's cell of `mod` (`ModuleCell`): the one `fresh` (made by this walk) or `facts` (the build's) holds, else
one made now from the jobs `exportSlotWalk` awaits for `mod`, added to `fresh`. -/
def cellFor (snap : BuildStore) (facts : UsageFacts) (fresh : Std.HashMap Name ModuleCell) (mod : Module) :
    FetchM (ModuleCell × Std.HashMap Name ModuleCell) := do
  if let some c := fresh[mod.name]? then return (c, fresh)
  if let some c := facts.cell? mod.name then return (c, fresh)
  let info ← (← mod.fetchExportInfo snap).await
  let input ← (← fetchFrom snap mod.input).await
  let c : ModuleCell := {
    allArts := info.allArts
    children := input.imports.filterMap (·.module?)
    outside := input.imports.filterMap fun i => if i.module?.isNone then some i.module else none
    edges := input.imports.map .ofModuleImport
    findable := (← findModule? mod.name).isSome
  }
  return (c, fresh.insert mod.name c)

/-- The cell of `mod` (`cellFor`), made at most once in a walk, which keeps the cells it made. -/
def cellIn (snap : BuildStore) (facts : UsageFacts) (mod : Module) :
    StateT (Std.HashMap Name ModuleCell) FetchM ModuleCell := do
  let (c, fresh) ← cellFor snap facts (← get) mod
  set fresh
  return c

/--
The slot walk (`UsagePlan.walkSlots`) of an importer that is not a module-system file, over cells (`cellIn`): a
module's imports are its cell's children, and its slot is its cell's `allArts`. Such an importer reaches every import
at the private level, so the walk reads no flag of a mention but `isMeta`, which is `false` here: the walk never takes
a module again for a `meta import`, which would not change its slot.
-/
@[inline] def cellSlotWalk (snap : BuildStore) (facts : UsageFacts) :
    UsagePlan.SlotWalk (StateT (Std.HashMap Name ModuleCell) FetchM) Module Module ImportArtifacts where
  name := (·.name)
  imports mod := do return (← cellIn snap facts mod).children
  target := some
  importAll _ := true
  isExported _ := true
  isMeta _ := false
  slot mod _ := do return (← cellIn snap facts mod).allArts
  kind arts := UsagePlan.slotKind arts.toArrays
  -- an importer outside the module system is handed every part (`UsagePlan.HandedSlot.whole`)
  hand _ arts := arts

/--
`fetchTransImportArts` of an importer that is not a module-system file (`mkModuleSetup`), with the usage cutoff on or
off: the same walk over the build's cells of the modules it reaches (`cellSlotWalk`, `BuildContext.usageFacts`), each
made once per build from the jobs `exportSlotWalk` awaits, where `fetchTransImportArts` awaits every module's jobs
again for each importer. The cells it made are published in one batch.
-/
def fetchCellImportArts (self : Name) (directImports : Array ModuleImport) : FetchM (NameMap ImportArtifacts) := do
  let snap ← getBuildStoreSnapshot
  let facts ← usageFactsSnapshot
  let walk := UsagePlan.walkSlots (cellSlotWalk snap facts) .legacy .build (directImportsOf self directImports)
  let (s, fresh) ← walk.run {}
  publishFacts { cells := fresh.toArray }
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
  (info : ModuleImportInfo) (level : UsagePlan.ImporterLevel)
  (imp : Import) (expInfo : ModuleMetaExportInfo)
: ModuleImportInfo :=
  let nonModule := !level.isModule
  let info := {info with
    directArts := UsagePlan.addDirectSlot level imp info.directArts fun all =>
      if all then expInfo.allArts else expInfo.arts
    trace :=
      -- the private artifacts of the direct slots that take them (`UsagePlan.directSlotAll`)
      if UsagePlan.directSlotAll level imp then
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
      if UsagePlan.directSlotAll level imp then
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
  (level : UsagePlan.ImporterLevel) (s : Job ModuleImportInfo) (imps : Array (Import × Job ModuleMetaExportInfo))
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
  let level := UsagePlan.importerLevel header.isModule
  let nonModule := !level.isModule
  -- The fold below reaches an import's own imports only after it awaits that import's header. Fetched here first,
  -- the headers of all the imports are read side by side instead of one after another. A header is fetched only
  -- once its library's extra dependencies (`needs`, `extraDepTargets`) have finished, as `Module.recFetchPreSetup`
  -- awaits them before it reads the source, and not at all when they failed, as then that does not read it either.
  let mut libs : Array (Name × Name × Job Unit) := #[]
  let mut mods : Array Module := #[]
  for imp in header.imports do
    let provs ← findModules imp.module
    unless UsagePlan.directProvider modName imp provs matches .self do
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
    let provider := UsagePlan.directProvider modName imp provs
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
    let .some mods hpos := provider | return (s, pending)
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
          unless UsagePlan.providersAgree hashes do
            let msg := s!"{fileName}: could not disambiguate the module `{imp.module}`; \
              multiple packages provide distinct definitions:"
            let msg := n.fold (init := msg) fun i h s =>
              let hash := expInfos[i].disambiguationHash nonModule imp
              s!"{s}\n  {mods[i].pkg.discriminant} (hash: {hash})"
            error msg
          -- the setup takes the first provider (`UsagePlan.firstProviderOf?`)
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
  arts := .ofArrays <| (UsagePlan.SlotFiles.legacy olean.path).slot (all := false)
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
    let files := UsagePlan.SlotFiles.module arts.olean.path oleanServer.path oleanPrivate.path irSig.path ir.path
    return {info with
      -- Every part but `.olean.private`, as the server reads them. A command-line build loads `.olean.server` only with
      -- `.olean.private` (`import all`, or an importer outside the module system) or at the `.server` level
      -- (`Elab.inServer`), and IR only through `meta`, `import all` or the `.server` level
      -- (`ImportArtifacts.oleanParts`, `importModulesCore`). Each importer's trace has what it loads of them
      -- (`metaArtsTrace`, `allArtsTrace`, `serverArtsTrace`, `irArtsTrace`), and a build's setup hands only those parts
      -- (`UsagePlan.ImportArtsFor`), as `artsTrace` keys only the `.olean`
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
      allArts := .ofArrays <| (UsagePlan.SlotFiles.legacy arts.olean.path).slot (all := true)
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

/--
Whether usage cutoff is on (`Lake.Env.usageCutoff`). The setting controls whether Lean records usage in local
and service compiles. It is part of the input hash, so the two settings do not share traces or cache entries.
-/
@[inline] def usageCutoffEnabled [Functor m] [MonadLakeEnv m] : m Bool :=
  (·.usageCutoff) <$> getLakeEnv

/-- The usage-cutoff setting as a local input of a module, the last (`ModulePreSetup.localTrace`). -/
def usageCutoffTrace (enabled : Bool) : BuildTrace := pureTrace enabled "usage cutoff"

/-- The hash of the module's local trace with the usage-cutoff setting `enabled` in place of its own. -/
def ModulePreSetup.localHashWithCutoff (self : ModulePreSetup) (enabled : Bool) : Hash :=
  let inputs := self.localTrace.inputs.pop.push (usageCutoffTrace enabled)
  (inputs.foldl (·.mix ·) (BuildTrace.nil "local") : BuildTrace).hash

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

/-- The groups in the order in which `recFetchPreSetup` mixes their traces into the module's library trace. -/
def ModuleLibJobs.groups (jobs : ModuleLibJobs) : Array (String × Array (Job Dynlib)) :=
  #[jobs.importLibs, jobs.externLibs, jobs.dynlibs, jobs.plugins]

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
from at rest (`withFileObj`).
-/
builtin_initialize handedHashes : IO.Ref (Std.HashMap String (FileObj × Hash)) ← IO.mkRef {}

/--
The hash of the bytes of `p`, a file Lake hands a compile (`ModulePreSetup.neededFiles`, `ModulePreSetup.libFiles`), or
`none` if it cannot be read: taken again only where `p` is no longer the object, at rest, that the last hash of this
process was read from (`handedHashes`), as git's index refreshes a file, so the modules of a library hash its `needs`
files and a shared dynlib once per build.
-/
def handedFileHash (p : FilePath) : BaseIO (Option Hash) := do
  if let some obj ← fileObj? p then
    if let some (o, h) := (← handedHashes.get).get? p.toString then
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
    let libTrace ← takeTrace
    let extra := (← getLeanOptOverrides).find? mod.pkg.baseName |>.getD {}
    let leanOptions := UsagePlan.setupOptions {module := mod.leanOptions, overrides := extra}
    let atServer := UsagePlan.importsAtServerLevel input.header.isModule leanOptions (mod.weakLeanArgs ++ mod.leanArgs)
    let trace := BuildTrace.nil "deps"
    let depTrace := trace.mix extraDepJob.getTrace |>.mix (info.importsTrace atServer)
    setTraceCaption s!"{mod.name.toString}"
    let libTrace := libTrace.withCaption "libs"
    let nilLibTrace :=
      BuildTrace.nil "libs"
      |>.mix (.nil "import dynlibs")
      |>.mix (.nil "package external libraries")
      |>.mix (.nil "module dynlibs")
      |>.mix (.nil "module plugins")
    let libTraces := match mod.platformIndependent with
      | none => #[libTrace]
      | some false => #[libTrace, platformTrace]
      | some true => #[nilLibTrace]
    let {dynlibs, plugins} ← computeModuleDeps impLibs externLibs dynlibs plugins
    -- Every input of the module's trace except `depTrace` (the imports' `info.importsTrace` and `extraDepJob`'s trace,
    -- which `localTrace` mixes in separately), the usage-cutoff setting last (`ModulePreSetup.localHashWithCutoff`
    -- swaps it). These are all the compile is given (`Module.buildLean`): its arguments, weak ones included (a weak
    -- option is read through `getOptions` like any other), the path of its source as it is handed to `lean`
    -- (`Core.Context.fileName`), relative to the package's directory, where `lean` runs, and the variables of
    -- `LAKE_LEAN_ENV`, its environment besides `LEAN_PATH`; the raw bytes of each file of the library's `needs`, or
    -- that it is absent, as Lake hands them (`ModulePreSetup.neededFiles`), so that a compile that reads one is keyed
    -- by exactly those bytes (`Lake.ModuleReads`); and whether its last compile observed only what its key determines.
    -- A module never built in this tree (no trace) and with no record has the record of a compile that observed only
    -- that, the key under which a cache entry of such a compile is found; a built one with no record is unknown
    let fresh := !(← mod.traceFile.pathExists) && !(← mod.readsFile.pathExists)
    let reads ← ModuleReads.load mod.readsFile fresh
    let readsTrace? ← reads.trace?
    let neededFiles ← (← mod.lib.neededInputFiles).mapM fun (p, _) => return (p, ← handedFileHash p)
    let libFiles ← (dynlibs.map (·.path) ++ plugins.map (·.path)).mapM fun p => return (p, ← handedFileHash p)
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
      pureTrace (mkRelPathString (FilePath.join "." (relPathFrom mod.pkg.dir input.path))) "Module.srcPath",
      pureTrace ((← getLakeEnv).leanEnv.map fun (n, v) => s!"{n}={v}") "Lake.Env.leanEnv"] ++ neededRaw ++
      listingTraces ++ testEnvTrace
    let cutoffTrace := usageCutoffTrace (← usageCutoffEnabled)
    addTrace depTrace
    baseInputs.forM addTrace
    let traceNoReads ← getTrace
    let localNoReads := baseInputs.foldl (·.mix ·) ((BuildTrace.nil "local").mix extraDepJob.getTrace)
    let presetup : ModulePreSetup := {
      trace := traceNoReads
      localTrace := localNoReads
      srcFile := input.path
      srcMTime := input.trace.mtime
      srcHash := input.trace.hash
      srcStamp? := input.srcStamp?
      isModule := input.header.isModule
      directImports := input.imports
      irSigTrace := info.irSigTrace
      dynlibs, plugins, leanOptions, reads, traceNoReads, localNoReads, cutoffTrace, neededListings, neededFiles,
      libFiles
    }
    let (trace, localTrace) := presetup.tracesWith readsTrace?
    setTrace trace
    return {presetup with trace, localTrace}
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

/--
The setup of a compile of `mod`: a build's `lean` (`hand := .build`) or `leanir` (`.leanir`), or `lake lean`'s, which
keeps no output (`.server`). A build's `lean` at the `.server` level (`atServer`, `importsAtServerLevel`) is handed what
its trace keys at that level (`ModuleImportInfo.serverTrace`).
-/
def mkModuleSetup (mod : Module) (presetup : ModulePreSetup) (hand : UsagePlan.ImportArtsFor := .build)
    (atServer := mod.importsAtServer presetup) :
    FetchM ModuleSetup := do
  let level := UsagePlan.importerLevel presetup.isModule atServer
  -- Outside the module system, the walk over the build's cells (made once per build, which the cutoff's checks also
  -- read) hands what `fetchTransImportArts` would at every `hand` (`tests/elab/usagePlan.lean`)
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
  let s : UsagePlan.StaticSetup := {name := mod.name, level, package? := mod.pkg.id?, options := presetup.leanOptions}
  return s.toSetup importArts (presetup.dynlibs.map (·.path)) (presetup.plugins.map (·.path))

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
Remove all existing artifacts produced by a Lean build of the module, and their `.hash` files. Lake owns the
usage-cutoff record paths (the pack `.usepack`, and the `.usage`, `.resolved` and `.usekey` of the layout before packs,
`Lake.UsagePack`) and removes them also with the cutoff off, so that a rebuild never leaves an earlier build's records
beside its outputs, or saves them to the cache with them (`cacheUsageRecords`).
-/
public def Module.clearOutputArtifacts (mod : Module) : IO PUnit := do
  try
    removeStamp mod.outputsStampFile mod.name.toString
    removeOutputFile mod.ltarFile
    removeOutputFile mod.oleanFile
    removeOutputFile mod.oleanServerFile
    removeOutputFile mod.oleanPrivateFile
    removeOutputFile mod.ileanFile
    removeOutputFile mod.irSigFile
    removeOutputFile mod.irFile
    removeOutputFile mod.cFile
    removeOutputFile mod.bcFile
    removeFileIfExists mod.usepackFile
    removeOutputFile mod.usageFile
    removeOutputFile mod.resolvedFile
    removeOutputFile mod.usekeyFile
    removeFileIfExists mod.usekeyViewsRecordFile
    removeFileIfExists mod.usebindFile
    removeOutputFile mod.readsFile
  catch e =>
    error s!"failed to remove output artifacts: {e}"

/-- Remove all existing artifacts produced by a `leanir` build of the module, and their `.hash` files. -/
public def Module.clearIROutputArtifacts (mod : Module) : IO PUnit := do
  try
    removeOutputFile mod.ltarFile
    removeOutputFile mod.irSigFile
    removeOutputFile mod.irFile
    removeOutputFile mod.cFile
  catch e =>
    error s!"failed to remove IR output artifacts: {e}"

/-- Remove any cached file hashes of the module build outputs (in `.hash` files), the usage-cutoff sidecars' also with
the cutoff off (`clearOutputArtifacts`). -/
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
    clearFileHash mod.usageFile
    clearFileHash mod.resolvedFile
    clearFileHash mod.usekeyFile
    -- The read record is an output too (`Lake.ModuleReads`), which a promotion rewrites with its marker
    clearFileHash mod.readsFile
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

/-- A module's usage-cutoff records as an entry names them: its pack (`Lake.UsagePack`), or, in an entry written before
packs, its three files. -/
structure UsageRecords where
  usepack? : Option Artifact := none
  usage? : Option Artifact := none
  resolved? : Option Artifact := none
  usekey? : Option Artifact := none

/--
Resolves module outputs' usage-cutoff records: the pack (`Lake.UsagePack`), or the three files of an entry written
before packs. A record the entry names that does not resolve
(e.g., pruned from the cache) fails, so the entry is a miss: the module rebuilds and writes its
records again, and its dependents, which read only its `.usekey` and accept it only for its `.olean`
(`importUsage?`), keep skipping.
-/
def ModuleOutputDescrs.resolveRecords
  (descrs : ModuleOutputDescrs) (service? : Option CacheServiceName) (scope? : Option CacheServiceScope)
  (sha256? : Option Sha256Map := none)
: JobM UsageRecords := do
  return {
    usepack? := ← descrs.usepack?.mapM resolve
    usage? := ← descrs.usage?.mapM resolve
    resolved? := ← descrs.resolved?.mapM resolve
    usekey? := ← descrs.usekey?.mapM resolve
  }
where
  @[inline] resolve descr := resolveArtifact descr service? scope? (sha256? := sha256?)

def ModuleOutputDescrs.resolve
  (descrs : ModuleOutputDescrs) (service? : Option CacheServiceName) (scope? : Option CacheServiceScope)
  (sha256? : Option Sha256Map := none)
: JobM ModuleOutputArtifacts := do
  let r ← descrs.resolveRecords service? scope? (sha256? := sha256?)
  let arts : ModuleOutputArtifacts := {
    isModule := descrs.isModule
    olean := ← resolve descrs.olean
    oleanServer? := ← descrs.oleanServer?.mapM resolve
    oleanPrivate? := ← descrs.oleanPrivate?.mapM resolve
    irSig? := ← descrs.irSig?.mapM resolve
    ir? := ← descrs.ir?.mapM resolve
    ilean := ← resolve descrs.ilean
    c? := ← descrs.c?.mapM resolve
    ltar? := ← descrs.ltar?.mapM resolve
    usepack? := r.usepack?, usage? := r.usage?, resolved? := r.resolved?, usekey? := r.usekey?
    reads? := ← descrs.reads?.mapM resolve
  }
  if Lean.Internal.hasLLVMBackend () then
    let some descr := descrs.bc?
      | error "LLVM backend enabled but module outputs lack bitcode"
    return {arts with bc? := some (← resolve descr)}
  else
    return arts
where
  @[inline] resolve descr := resolveArtifact descr service? scope? (sha256? := sha256?)

def resolveModuleOutputArtifacts (out : CacheOutput) : JobM ModuleOutputArtifacts := do
  match fromJson? out.data with
  | .ok (descrs : ModuleOutputDescrs) =>
    descrs.resolve out.service? out.scope? (sha256? := out.sha256?)
  | .error e => error s!"ill-formed module outputs:\n{out.data.render.pretty 80 2}\n{e}"

instance : ResolveOutputs ModuleOutputArtifacts := ⟨resolveModuleOutputArtifacts⟩

inductive ModuleOutputs
/-- Only the archive, and the entry's usage-cutoff records, which the archive does not include. -/
| ltar (art : Artifact) (records : UsageRecords)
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
      return .ltar (← resolveArtifact descr out.service? out.scope? (sha256? := out.sha256?)) {}
    | .error e =>
      error s!"ill-formed module archive output:\n{out.data.render.pretty 80 2}\n{e}"
  else
    match fromJson? out.data with
    | .ok (descrs : ModuleOutputDescrs) =>
      if let some descr := descrs.ltar? then
        try
          descrs.resolve out.service? out.scope? (sha256? := out.sha256?)
        catch e =>
          dropLogFrom e
          let records ← descrs.resolveRecords out.service? out.scope? (sha256? := out.sha256?)
          return .ltar (← resolveArtifact descr out.service? out.scope? (sha256? := out.sha256?)) records
      else
        descrs.resolve out.service? out.scope? (sha256? := out.sha256?)
    | .error e => error s!"ill-formed module outputs:\n{out.data.render.pretty 80 2}\n{e}"

instance : ResolveOutputs ModuleOutputs := ⟨resolveModuleOutputs⟩

/--
Saves the module's usage-cutoff pack (`.usepack`, `Lake.UsagePack`), if it exists, to the local Lake cache as it is,
with no `.hash` file: no trace describes it, but its header records the digest of each of its parts, its `.usekey`
binds its `.usage` (its digest), which binds its `.resolved` (its digest), and the `.olean` (its hash), and Lake checks
each wherever it reads them. Without a pack, saves the module's records in the layout before packs (a `.usage`,
`.resolved` and `.usekey` file each), where they exist, as they were saved then (with their `.hash` files): a tree
built then keeps them until the module compiles again.
-/
def Module.cacheUsageRecords (mod : Module) (useLocalFile : Bool) : JobM UsageRecords := do
  if (← mod.usepackFile.pathExists) then
    return {usepack? := some (← cacheArtifact mod.usepackFile UsagePack.ext (useLocalFile := useLocalFile)
      (writeHash := false))}
  return {
    usage? := ← cacheIfExists mod.usageFile "usage"
    resolved? := ← cacheIfExists mod.resolvedFile "resolved"
    usekey? := ← cacheIfExists mod.usekeyFile "usekey"
  }
where
  cacheIfExists file ext : JobM (Option Artifact) := do
    if (← file.pathExists) then
      return some (← cacheArtifact file ext (useLocalFile := useLocalFile))
    else
      return none

/-- Save module build artifacts to the local Lake cache. -/
def Module.cacheOutputArtifacts
  (mod : Module)  (isModule : Bool) (useLocalFile : Bool) (postponesCompile : Bool)
: JobM ModuleOutputArtifacts := do
  let r ← mod.cacheUsageRecords useLocalFile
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
    ltar? := ← cacheIf? (← mod.ltarFile.pathExists) mod.ltarFile "ltar"
    usepack? := r.usepack?, usage? := r.usage?, resolved? := r.resolved?, usekey? := r.usekey?
    reads? := ← cacheIf? (← mod.readsFile.pathExists) mod.readsFile "reads.json"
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
describe), the `.hash` written when it was packed. Returns `none` if any of them does not match or
has no recorded hash, after checking (and caching or quarantining) all. A `.ltar` without a
recorded hash is removed instead (it is packed again when needed). The usage-cutoff records are
cached by `cacheUsageRecords`.
-/
def Module.recacheOutputArtifacts?
  (mod : Module) (isModule useLocalFile postponesCompile : Bool) (descrs : ModuleOutputDescrs)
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
    | some hash => return (some ·) <$> (← recache mod.ltarFile "ltar" hash)
    | none =>
      removeFileIfExists mod.ltarFile
      return some none
  let reads? ← recacheIf descrs.reads?.isSome mod.readsFile "reads.json" descrs.reads?
  let r ← mod.cacheUsageRecords useLocalFile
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
      usepack? := r.usepack?, usage? := r.usage?, resolved? := r.resolved?, usekey? := r.usekey?
      reads? := ← reads?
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

/--
Some module build artifacts must be located in the build directory (e.g., ILeans, and the read record, which the next
build's key covers, `Lake.ModuleReads`). This copies the required artifacts from the local Lake cache to the build
directory and updates the data structure with the new paths.
-/
def Module.restoreNeededArtifacts (mod : Module) (cached : ModuleOutputArtifacts) : JobM ModuleOutputArtifacts := do
  return {cached with
    ilean := ← restoreArtifact mod.ileanFile cached.ilean
    reads? := ← cached.reads?.mapM (restoreArtifact mod.readsFile ·)
  }

def Module.restoreAllArtifacts (mod : Module) (cached : ModuleOutputArtifacts) : JobM ModuleOutputArtifacts := do
  return {cached with
    olean := ← restoreArtifact mod.oleanFile cached.olean
    oleanServer? := ← restoreSome mod.oleanServerFile cached.oleanServer?
    oleanPrivate? := ← restoreSome mod.oleanPrivateFile cached.oleanPrivate?
    ilean := ← restoreArtifact mod.ileanFile cached.ilean
    irSig? := ← restoreSome mod.irSigFile cached.irSig?
    ir? := ← restoreSome mod.irFile cached.ir?
    c? := ← restoreSome mod.cFile cached.c?
    bc? := ← restoreSome mod.bcFile cached.bc?
    ltar? := ← restoreSome mod.ltarFile cached.ltar?
    usepack? := ← cached.usepack?.mapM (restoreArtifact mod.usepackFile · (writeHash := false))
    usage? := ← restoreSome mod.usageFile cached.usage?
    resolved? := ← restoreSome mod.resolvedFile cached.resolved?
    usekey? := ← restoreSome mod.usekeyFile cached.usekey?
    reads? := ← restoreSome mod.readsFile cached.reads?
  }
where
  @[inline] restoreSome file art? := art?.mapM (restoreArtifact file ·)

/--
Restores into the build directory the module's usage-cutoff records (its pack, `Lake.UsagePack`, or, for an entry
written before packs, each of its `.usage`, `.resolved` and `.usekey` files) that the build directory lacks, if the
cache's mapping of the input `inputHash` names them, describes the same `.olean` (`olean`, the hash of the module's),
and the local cache holds an entry whose bytes have the hash the mapping names. A module's trace names no records
(`fetchFromCache?` and a compile write it without them), so a restore through the trace brings none back, while the
mapping, written when the outputs were cached, names those they had.

A record that stays missing (the mapping names none or describes another compile, or the cache lost its entry or holds
other bytes) is no error: the usage cutoff never skips the module on a record it cannot read (`Module.usageVerdict`),
and an importer's check takes the module to have no usage record (`importUsage?`). A restored one is checked as any
other: the `.usekey` binds the `.usage` and the `.olean`, and the `.usage` binds the `.resolved`.
-/
def Module.restoreMissingSidecars (mod : Module) (inputHash olean : Hash) : JobM Unit := do
  if (← mod.usepackFile.pathExists) then return
  if (← mod.usageFile.pathExists) && (← mod.resolvedFile.pathExists) && (← mod.usekeyFile.pathExists) then
    return
  let descrs? ← try
      pure <| (← (← getLakeCache).readOutputs? mod.pkg.cacheScope inputHash).bind fun out =>
        (fromJson? out.data : Except String ModuleOutputDescrs).toOption
    catch e =>
      dropLogFrom e
      pure none
  let some descrs := descrs? | return
  -- Records of another compile would only be rejected where they are read
  unless descrs.olean.hash == olean do return
  if descrs.usepack?.isSome then
    restore mod.usepackFile descrs.usepack? (writeHash := false)
    return
  restore mod.usageFile descrs.usage?
  restore mod.resolvedFile descrs.resolved?
  restore mod.usekeyFile descrs.usekey?
where
  restore (file : FilePath) (descr? : Option ArtifactDescr) (writeHash := true) : JobM Unit := do
    let some descr := descr? | return
    if (← file.pathExists) then return
    -- Only the local cache (`resolveArtifact` downloads nothing without a cache service), and only an entry with the
    -- bytes the mapping names: the file is then the record of the compile the mapping describes, and readable
    try
      let art ← resolveArtifact descr none none
      unless Hash.ofByteArray (← IO.FS.readBinFile art.path) == descr.hash do return
      discard <| restoreArtifact file art (writeHash := writeHash)
    catch e =>
      dropLogFrom e

public def Module.checkArtifactsExist
  (self : Module) (isModule : Bool) (skipIR := isModule && self.postponeCompile)
: BaseIO Bool := do
  unless (← self.oleanFile.pathExists) do return false
  unless (← self.ileanFile.pathExists) do return false
  if Lean.Internal.hasLLVMBackend () then
    unless (← self.bcFile.pathExists) do return false
  if isModule then
    unless (← self.oleanServerFile.pathExists) do return false
    unless (← self.oleanPrivateFile.pathExists) do return false
  -- When code generation is postponed, `irArts` produces the IR and `.c` on its own schedule.
  unless skipIR do
    unless (← self.cFile.pathExists) do return false
    if isModule then
      unless (← self.irSigFile.pathExists) do return false
      unless (← self.irFile.pathExists) do return false
  return true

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
which `--rehash` does not replace here). It is not read when it is the cache entry for that hash.
An archive with no recorded hash or with other contents is removed, with its `.hash`, so that it is
packed again from the module's own outputs when needed: an archive carries its own trace, so
nothing else shows that it belongs to this module's input.
-/
def Module.verifiedLocalLtar? (mod : Module) : JobM (Option Artifact) := do
  unless (← mod.ltarFile.pathExists) do return none
  if let some hash ← Hash.load? (mod.ltarFile.toString ++ ".hash") then
    let entry := (← getLakeCache).artifactDir / artifactPath hash "ltar"
    let isEntry := (← (mod.ltarFile.isSameFile entry).toBaseIO) matches .ok true
    -- `(← a) || (← b)` would run both: hash the archive only when it is not the entry
    let intact ← if isEntry then pure true else do
      pure ((← computeFileHash mod.ltarFile) == hash)
    if intact then
      let mtime := (← getMTime mod.ltarFile |>.toBaseIO).toOption.getD 0
      let art : Artifact := {
        descr := artifactWithExt hash "ltar"
        name := mod.ltarFile.toString
        path := mod.ltarFile
        mtime
      }
      return some art
    logWarning s!"{mod.ltarFile}: does not match the hash recorded when it was packed; \
      discarding it"
  removeFileIfExists mod.ltarFile
  clearFileHash mod.ltarFile
  return none

def Module.computeArtifacts
  (mod : Module) (isModule : Bool) (skipIR : Bool) (oleanHash? : Option Hash := none)
  (oleanObj? : Option FileObj := none)
: FetchM ModuleOutputArtifacts :=
  return {
    isModule
    olean := ← match oleanHash? with
      | some hash => computeArtifactOfHash mod.oleanFile hash "olean" oleanObj?
      | none => compute mod.oleanFile "olean"
    oleanServer? := ← computeIf isModule mod.oleanServerFile "olean.server"
    oleanPrivate? := ← computeIf isModule mod.oleanPrivateFile "olean.private"
    ilean := ← compute mod.ileanFile "ilean"
    irSig? := ← computeIf (isModule && !skipIR) mod.irSigFile "ir.sig"
    ir? := ← computeIf (isModule && !skipIR) mod.irFile "ir"
    c? := ← computeIf (!(isModule && skipIR)) mod.cFile "c"
    bc? := ← computeIf (Lean.Internal.hasLLVMBackend ()) mod.bcFile "bc"
    ltar? := ← mod.verifiedLocalLtar?
    reads? := ← computeIf (← mod.readsFile.pathExists) mod.readsFile "reads.json"
  }
where
  @[inline] compute file ext := do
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
  -- in-place `write`), so compare the contents too.
  if (← getMTime presetup.srcFile) != presetup.srcMTime ||
      Hash.ofText (← IO.FS.readFile presetup.srcFile) != presetup.srcHash then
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
`.ilean`, IR, and the read record, `Lake.ModuleReads`), `true` for the IR directory (the `.c` and `.bc`).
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

def Module.packLtar
  (self : Module) (arts : ModuleOutputArtifacts)
: JobM Artifact := do
  self.checkArchivable arts
  let arts ← id do
    if (← self.checkArtifactsExist arts.isModule arts.c?.isNone) then
      return arts
    else self.restoreAllArtifacts arts
  let files ← match arts.descrs.ltarFiles with
    | .ok files => pure files
    | .error e => error e
  let args := ltarPackArgs files self.fileName self.leanLibDir self.irDir self.ltarFile
  -- leantar writes the archive in place, and the old one can be a hard link to its Lake cache entry
  removeFileIfExists self.ltarFile
  withBuildSlot <| proc (quiet := true) (lend := true) {cmd := (← getLeantar).toString, args}
  if (← self.pkg.isArtifactCacheWritable) then
    cacheArtifact self.ltarFile "ltar" (useLocalFile := ← self.pkg.restoreAllArtifacts)
  else
    computeArtifact self.ltarFile "ltar"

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

def ModuleLine.new (log? : Option FilePath) : BaseIO ModuleLine :=
  return {
    log?, outcome := ← IO.mkRef (.error "setup"), found := ← IO.mkRef none, start := ← IO.mkRef none
    written := ← IO.mkRef false }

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

/-- `ModuleLine.checkKeptSource`, which writes a `keepRejected` decision record of the candidate (`entry?`: the
module's own outputs, or the usage index entry) when the module's source changed during the build. -/
def Module.checkKeptSourceRecorded (mod : Module) (line? : Option ModuleLine) (presetup : ModulePreSetup)
    (entry? : Option String) : JobM Unit := do
  try ModuleLine.checkKeptSource line? mod presetup catch e =>
    mod.recordDecision "keepRejected" [("candidate", decisionCandidateJson entry?), ("by", toJson "sourceChanged")]
    throw e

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
Writes the terminal decision record of a module's job when the job ends, if the build writes decision records
(`LAKE_USAGE_DECISIONS`). For a job that succeeded, it is the last result the job noted (`Module.noteTerminal`): a job
that noted none writes `unrecorded`, which no test accepts. For a job that failed (`Module.jobFailure`):
- `blocked` if a direct import's job failed, or if the build's cancellation token cut it short: it stopped because
  another job failed;
- else `compileFailed` if a compile of the module began, locally (`Module.buildLean`) or on the service, and did not
  finish (`DecisionProgress.compiling`);
- else `otherFailure`: its own presetup failed (a header it cannot read, an import it cannot find), or its work failed
  outside a compile.
A module's job runs once per build, so it writes one terminal record.
-/
def Module.writeDecisionTerminal (mod : Module) (job : Job ModuleOutputArtifacts) :
    SpawnM (Job ModuleOutputArtifacts) := .ofFn fun _ _ _ store ctx _ => do
  let some sink := ctx.decisionSink? | return job
  job.bindTask fun task => BaseIO.mapTask (t := task) (sync := true) fun r => do
    let p ← sink.progress.atomically (return ((← get).find? mod.name).getD {})
    let t : DecisionTerminal ← match r with
      | .ok .. => pure (p.terminal?.getD {kind := "unrecorded"})
      | .error _ s => do
        let failure ← mod.jobFailure store ctx s
        if failure != .own then pure {kind := "blocked"}
        else if p.compiling && !(p.terminal?.any (["compiled", "serviceHit"].contains ·.kind)) then
          pure {kind := "compileFailed"}
        else pure {kind := "otherFailure"}
    -- the module's self-check misses per rule (LINUX-4034), from the `.usage` its job ends with; `{}` when none or
    -- when it has none
    let uncovered : Json ← do
      let bytes? ← (some <$> IO.FS.readBinFile mod.usageFile).catchExceptions fun _ => pure none
      let us := (bytes?.bind UsageLayout.uncovered?).getD #[]
      pure <| Json.mkObj ((ModuleUsage.uncoveredCounts us).toList.map fun (rule, n) => (rule, toJson n))
    sink.write <| DecisionRecord.render mod.name "terminal"
      [("result", toJson t.kind), ("candidate", toJson t.candidate?), ("uncovered", uncovered)]
    return r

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
  let ws ← getWorkspace
  let sysrootStr := s.sysroot.toString
  let localSysroot := (← getLeanInstall).sysroot
  let localSysrootReal ← (IO.FS.realPath localSysroot).catchExceptions fun _ => pure localSysroot
  -- The file's name in the action, and whether it is the workspace's
  let classify (isPlugin : Bool) (p : FilePath) : JobM (String × Bool) := do
    for pkg in ws.packages do
      if let some rel := remoteBuildPath pkg p then
        return (rel, true)
    if let some rel := (pathBelow? localSysroot p).orElse fun _ => pathBelow? localSysrootReal p then
      return (s!"{sysrootStr}/{rel}", false)
    let kind := if isPlugin then "plugin" else "dynlib"
    error s!"{kind} {p} has no path in the action's input root"
  let mut plugins := #[]
  let mut dynlibs := #[]
  let mut inputFiles := #[]
  let mut digestInputs := #[]
  for (isPlugin, lib) in presetup.plugins.map (true, ·) ++ presetup.dynlibs.map (false, ·) do
    let (r, inWorkspace) ← classify isPlugin lib.path
    if isPlugin then plugins := plugins.push r else dynlibs := dynlibs.push r
    if inWorkspace then
      match ← nativeServiceOutput s lib.path with
      | .ok (some o) => digestInputs := digestInputs.push (lib.path, r, o)
      | .ok none => inputFiles := inputFiles.push (lib.path, r)
      | .error e => return .error e
  -- In `Workspace.leanPath` order (`Config/Workspace.lean:356-357`), each package's dir rewritten.
  let leanPath := String.intercalate ":" <|
    ws.packages.foldl (fun dirs pkg => s!"lib/{pkg.keyName}" :: dirs) []
  return .ok {sysroot := sysrootStr, leanPath, plugins, dynlibs, inputFiles, digestInputs}

/-- A module's outputs as a service action takes them (`Module.serviceFor`): the service record that describes them
and, when this process promoted the module (`Module.promote`, which can restore another process's promotion), its
outputs since then, which hold the service's bytes and are the files that requests name. -/
structure ModuleService where
  record : RemoteExec.Record
  promoted? : Option ModuleOutputArtifacts := none

/-- The service outputs of this process's modules, each found or promoted once (`Module.serviceFor`). -/
builtin_initialize modulePromotions :
    Std.Mutex (Std.HashMap Name (IO.Promise (Except PromotionError ModuleService))) ← Std.Mutex.new {}

/-- Service records of by-path compiles that are usable only by jobs in this build. -/
builtin_initialize untracedServiceRecords : Std.Mutex (NameMap RemoteExec.Record) ← Std.Mutex.new {}

/-- The outputs of the modules that this process promoted (`Module.promote`), by name: they hold the service's bytes in
place of the outputs that the module's job hashed. -/
builtin_initialize promotedModules : Std.Mutex (NameMap ModuleOutputArtifacts) ← Std.Mutex.new {}

/-- For each module that its job built on the service (`Module.fetchRemote`) or that this process promoted
(`Module.promote`), the hash of its trace and of its Lake cache entry (`RemoteBuild.depTrace`, `Module.retrace`), which
its entry in the `-o` outputs file takes too (`recBuildIRArts`). -/
builtin_initialize serviceInputHashes : Std.Mutex (NameMap Hash) ← Std.Mutex.new {}

/-- The service record of the module's outputs `arts`, its job's result: its trace's, if the trace describes those
outputs. -/
def Module.serviceRecordOf? (mod : Module) (arts : ModuleOutputArtifacts) : JobM (Option RemoteExec.Record) := do
  let savedTrace ← readTraceFile mod.traceFile
  let some record := savedTrace.remote? | return none
  let some traced := savedTrace.moduleOutputDescrs? | return none
  let ds := arts.descrs
  let same (a b : Option ArtifactDescr) := a.map (·.hash) == b.map (·.hash)
  let describes := ds.olean.hash == traced.olean.hash && ds.ilean.hash == traced.ilean.hash &&
    same ds.oleanServer? traced.oleanServer? && same ds.oleanPrivate? traced.oleanPrivate? &&
    same ds.irSig? traced.irSig? && same ds.ir? traced.ir? && same ds.c? traced.c? && same ds.bc? traced.bc?
  return if describes then some record else none

/-- The path in a module's service action's input root at which its compile writes its part of the `.usekey`
(`--usekey`, `UsekeyPart`): a fixed name, so that every module's action names it the same way. -/
def remoteUsekeyPartName : String := "usekey.part"

/-- The path in a module's service action's input root at which its compile writes the compact record of its `.usage`
(`--usage-compact`), a fixed name as `remoteUsekeyPartName` is. -/
def remoteUsageCompactName : String := "usage.compact"

/-- The path in a module's service action's input root at which its compile writes the importer views of its
`.usekey` (`--usekey-views`, the views record), a fixed name as `remoteUsekeyPartName` is. -/
def remoteUsekeyViewsName : String := "usekey.views"

/-- The cutoff records declared as outputs of a module's service action: the `.usage`, the `.resolved`, the part of the
`.usekey` the compile writes (`--usekey`, `UsekeyPart`), the compact record of its `.usage` (`--usage-compact`) and the
key's importer views (`--usekey-views`), the last three at fixed names in the input root. -/
def Module.remoteUsageFiles (mod : Module) : List (String × String × FilePath) := [
  (remoteLibPath mod "usage", "usage", mod.usageFile),
  (remoteLibPath mod "resolved", "resolved", mod.resolvedFile),
  (remoteUsekeyPartName, remoteUsekeyPartName, mod.usekeyPartFile),
  (remoteUsageCompactName, remoteUsageCompactName, mod.usageCompactFile),
  (remoteUsekeyViewsName, remoteUsekeyViewsName, mod.usekeyViewsFile)]

/--
Whether the cutoff record `ext` of a module's service outputs stays with the build service when Lake takes the
outputs: it is not materialized, and the module's pack names it by the service's digest (`UsagePack.PartData.remote`),
which a reader fetches when it reads the record (`Lake.readSidecarBytes?`). The `.resolved` always: only decisions about
the module itself read it. The compact record of the `.usage` (`remoteUsageCompactName`) always: only a usage index
lookup's pre-filter reads it, and the index entry names it by its digest. The `.usage` when the outputs hold the
compile's part of the usage key (`hasKeyPart`, `remoteUsekeyPartName`), so that Lake makes the key without reading the
`.usage`; a module-system file's too, since its importers' keys take its binding from its key and their closure rows
from their own parts (format 5, `KeyRows`). The key's importer views (`remoteUsekeyViewsName`) then too, unless the
module had outputs from before in this tree (`prior`): the key holds their heads, and only a decision reads a view
(`.usekey` version 28, `BoundView.full?`), the decision about an importer that has outputs to keep, which follows a
module rebuilt over its earlier outputs. Those views come with the outputs, so that the decision reads them without the
service, which can have become unreachable by then; a build from nothing takes none.
-/
def lazyRemoteRecord (hasKeyPart prior : Bool) (ext : String) : Bool :=
  ext == "resolved" || ext == remoteUsageCompactName || (ext == "usage" && hasKeyPart) ||
    (ext == remoteUsekeyViewsName && hasKeyPart && !prior)

/-- Whether the cutoff record `ext` of a module's service outputs comes with the outputs but is a record, not an output:
the compile's part of the usage key (`remoteUsekeyPartName`), and the key's importer views when they do not stay with
the service (`lazyRemoteRecord`). Lake fetches each on its own after the outputs (`Module.fetchRemoteRecords`), and a
fetch that fails does not fail the build. -/
def remoteFetchedRecord (hasKeyPart prior : Bool) (ext : String) : Bool :=
  (ext == remoteUsekeyPartName || ext == remoteUsekeyViewsName) && !lazyRemoteRecord hasKeyPart prior ext

/-- What Lake materializes of the outputs `found` of a module's service action, each with its extension, digest, local
file and executable bit: all but the cutoff records that stay with the service (`lazyRemoteRecord`; `prior`: the module
had outputs from before in this tree) and those it fetches on their own (`remoteFetchedRecord`). -/
def eagerRemoteOutputs (prior : Bool) (found : Array (String × RemoteExec.Digest × FilePath × Bool)) :
    Array (RemoteExec.Digest × FilePath × Bool) :=
  let hasKeyPart := found.any (·.1 == remoteUsekeyPartName)
  found.filterMap fun (ext, d, file, x) =>
    if lazyRemoteRecord hasKeyPart prior ext || remoteFetchedRecord hasKeyPart prior ext then none
    else some (d, file, x)

/--
Fetches the records among the outputs `found` of a module's service action that come with the outputs
(`remoteFetchedRecord`), each in a `materialize` of its own after the outputs. A fetch that fails, whether it wrote
nothing or fewer bytes than the blob's, leaves no file: with no part the module gets no key
(`Module.finishRemoteArtifacts`), as when the service's record names none or other bytes, and its outputs and trace
stand; views not fetched go into the pack by their digest, as views that stay with the service do. Only a failed fetch
of an output fails the build (`eagerRemoteOutputs`).
-/
def Module.fetchRemoteRecords (mod : Module) (s : RemoteSession) (prior : Bool)
    (found : Array (String × RemoteExec.Digest × FilePath × Bool)) : JobM Unit := do
  let hasKeyPart := found.any (·.1 == remoteUsekeyPartName)
  for (ext, d, file, x) in found do
    unless remoteFetchedRecord hasKeyPart prior ext do continue
    removeFileIfExists file
    if let .error e ← materializeFiles s (← remoteEpoch) #[(d, file, x)] then
      removeFileIfExists file
      let what := if ext == remoteUsekeyPartName then "so it gets no key" else "so its pack names it by its digest"
      logVerbose s!"usage cutoff: {mod.name}: its record {ext} could not be fetched from the build service \
        ({e.message}), {what}"

/-- Each output of a module's service action: its path in the input root, its extension (its name in the service
record) and its local file. -/
def Module.remoteOutputFiles (mod : Module) (usage : Bool) : List (String × String × FilePath) :=
  let files := [
    (remoteLibPath mod "olean", "olean", mod.oleanFile),
    (remoteLibPath mod "olean.server", "olean.server", mod.oleanServerFile),
    (remoteLibPath mod "olean.private", "olean.private", mod.oleanPrivateFile),
    (remoteLibPath mod "ilean", "ilean", mod.ileanFile),
    (remoteLibPath mod "ir.sig", "ir.sig", mod.irSigFile),
    (remoteLibPath mod "ir", "ir", mod.irFile),
    (remoteIrPath mod "c", "c", mod.cFile),
    (remoteIrPath mod "bc", "bc", mod.bcFile),
    (serviceReadsName, "reads", mod.serviceReadsFile)]
  if usage then files ++ mod.remoteUsageFiles else files

/--
The read record of the module's compile on the build service (`Module.serviceReadsFile`, as the service returned it), in
Lake's terms (`ModuleReads.ofServiceRecord`), with what its request handed the action (`handed`). The service's file
goes once read: the module's own record (`Module.readsFile`) is the one the outputs carry.
-/
def Module.serviceReads (mod : Module) (handed : ServiceHanded) : JobM ModuleReads := do
  -- The files whose raw bytes the key holds: the request's names but its declared outputs, the source's names and the
  -- imports' artifacts (keyed as imports: with the usage cutoff on, by their usage only)
  let reads ← ModuleReads.ofServiceRecord mod.serviceReadsFile (handed.names.map (·.1)) handed.imports handed.outputs
    handed.sysroot handed.cutoff (keyedEnvNames (← getLakeEnv).leanEnv)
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
  .ofArrays <| old.toArrays.mapIdx fun i row => row.mapIdx fun j path =>
    let promoted? := match importArtExts[i]![j]! with
      | "olean" => some arts.olean
      | "olean.server" => arts.oleanServer?
      | "olean.private" => arts.oleanPrivate?
      | "ir.sig" => arts.irSig?
      | "ir" => arts.ir?
      | _ => none
    (promoted?.map (·.path)).getD path

/-- Whether a promotion replaced any artifact that this setup takes with different bytes. -/
def ModuleOutputArtifacts.changedImports (old new : ModuleOutputArtifacts) (imports : ImportArtifacts) : Bool :=
  let changed (before after : Option Artifact) := after.any fun a => !(before.any (·.hash == a.hash))
  (imports.olean?.isSome && old.olean.hash != new.olean.hash) ||
    (imports.oleanServer?.isSome && changed old.oleanServer? new.oleanServer?) ||
    (imports.oleanPrivate?.isSome && changed old.oleanPrivate? new.oleanPrivate?) ||
    (imports.irSig?.isSome && changed old.irSig? new.irSig?) ||
    (imports.ir?.isSome && changed old.ir? new.ir?)

/--
Ends a promotion of the module (`Module.promote`, `Module.restorePromoted?`), whose files now hold the outputs `arts`
with the service's bytes and whose trace is written under `depTrace`, the module's trace after the promotion of its
inputs (`Module.retrace`): the trace of a `--no-build` run goes. When the outputs are traced and the old `.ltar` existed
(`hadLtar`) or the build writes `-o` mappings, the archive is packed again from the outputs. Then, in one step after
the last step that can fail, `serviceInputHashes` takes `depTrace`'s hash, the module's `-o` entry, which its job wrote
before any promotion of the module (`trackOutputsIfEnabled`), becomes `depTrace`'s hash mapped to that archive, and
`promotedModules` notes the outputs. Untraced outputs (`ModuleOutputArtifacts.untraced`) have no archive: the module
leaves `serviceInputHashes`, and its `-o` entry is removed instead. Returns the outputs.
-/
def Module.notePromoted (mod : Module) (depTrace : BuildTrace) (hadLtar : Bool)
    (arts : ModuleOutputArtifacts) : JobM ModuleOutputArtifacts := do
  removeFileIfExists (mod.traceFile.addExtension "nobuild")
  let outputsRef? ← Internal.getOutputsRef? mod.pkg
  let mut arts := arts
  if !arts.untraced && (hadLtar || outputsRef?.isSome) then
    -- After the trace, which the archive holds
    arts := {arts with ltar? := some (← mod.packLtar arts)}
  -- The key of `trackOutputsIfEnabled` for a module that its job did not build on the service
  let jobHash := (← mod.elabArts.fetch).getTrace.hash
  -- `serviceInputHashes`, the `-o` entry and `promotedModules` change in one step, after the last step that can fail
  serviceInputHashes.atomically (m := BaseIO) do
    let oldHash := ((← get).find? mod.name).getD jobHash
    if arts.untraced then
      modify (·.erase mod.name)
      if let some ref := outputsRef? then ref.modify (·.erase oldHash)
    else
      modify (·.insert mod.name depTrace.hash)
      if let (some ref, some ltar) := (outputsRef?, arts.ltar?) then
        ref.replace oldHash depTrace.hash ltar.descr (mod.platformIndependent.getD false)
    promotedModules.atomically (m := BaseIO) (modify (·.insert mod.name arts))
  return arts

/--
Another Lake process's promotion of the module, if the Lake cache entry of `depTrace`, the module's trace after the
promotion of its inputs (`Module.retrace`, or `Module.retraceInputs` with the usage cutoff), has the service's record
(`Module.promote` reads it under the input lock): restores the entry's outputs over the module's files, with the usage
pack when the entry has one, writes the trace as a promotion does, with that record and, with the usage cutoff
(`localHash?`), the module's local hash, and ends the promotion as `Module.promote` does (`Module.notePromoted`). Called
under the module's publication lock (`Module.lockPublication`): the old trace goes before any output, so that a kill
leaves no trace that describes other outputs.
-/
def Module.restorePromoted? (mod : Module) (depTrace : BuildTrace) (localHash? : Option Hash) :
    JobM (Option ModuleService) := do
  let out? ← try (← getLakeCache).readOutputs? mod.pkg.cacheScope depTrace.hash catch e => do
    dropLogFrom e
    pure none
  let some out := out? | return none
  let some record := out.remote? | return none
  let arts? ← try some <$> resolveModuleOutputArtifacts (.ofData out.data) catch e => do
    dropLogFrom e
    pure none
  let some arts := arts? | return none
  let log := (← readTraceFile mod.traceFile).log
  let hadLtar ← mod.ltarFile.pathExists
  removeFileIfExists mod.traceFile
  -- The files have the local build's bytes, which `restoreArtifact` would replace only with a warning; the `.ltar` and
  -- the usage sidecars go too, as in a promotion
  mod.clearOutputArtifacts
  mod.clearOutputHashes
  let arts ← mod.restoreAllArtifacts arts
  let descrs := if localHash?.isSome then arts.descrs.withoutRecords else arts.descrs
  writeBuildTrace mod.traceFile depTrace (toJson descrs) log
    (localHash? := localHash?) (remote? := some record)
  let arts ← mod.notePromoted depTrace hadLtar arts
  return some {record, promoted? := some arts}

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
  let level := UsagePlan.importerLevel isModule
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
partial def Module.promotedExportInfo? (promoted : NameMap ModuleOutputArtifacts) (mod : Module) :
    PromotedExportInfoM (Option ModuleMetaExportInfo) := do
  if let some info? := (← get).find? mod.name then return info?
  let input ← awaitBuilt mod.name.toString (← mod.input.fetch)
  let importInfo? ← promotedImportInfo? promoted mod.name input.header.isModule input.imports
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
    (imports : Array ModuleImport) : PromotedExportInfoM (Option ModuleImportInfo) := do
  let (info, changed) ← mixImportInfo modName isModule imports (·.promotedExportInfo? promoted)
  return if changed then some info else none

end

/--
The module's library trace (the first of its local inputs, `recFetchPreSetup`) mixed again from the same jobs
(`Module.fetchLibJobs`) with the hash of the service's output for each plugin or dynlib that this process promoted
(`NativeArtifact.promotedHash?`); `none` when the module loads none that it promoted, or its trace takes no library
trace (`platformIndependent`). Its error says why when those jobs do not give the library trace of the module's setup.
-/
def Module.promotedLibTrace? (mod : Module) (presetup : ModulePreSetup) : ExceptT String JobM (Option BuildTrace) := do
  if mod.platformIndependent == some true then return none
  let promoted ← (presetup.plugins ++ presetup.dynlibs).anyM fun lib =>
    return (← nativeArtifact? lib.path).any (·.promotedHash?.isSome)
  unless promoted do return none
  let imps ← awaitBuilt mod.name.toString (← mod.fetchPrecompileImports)
  let mut built := BuildTrace.nil "libs"
  let mut libTrace := BuildTrace.nil "libs"
  for (caption, jobs) in (← mod.fetchLibJobs imps).groups do
    let mut builtGroup := BuildTrace.nil caption
    let mut group := BuildTrace.nil caption
    for job in jobs do
      let lib ← awaitBuilt caption job
      let trace := job.getTrace
      builtGroup := builtGroup.mix trace
      group := group.mix <| match (← nativeArtifact? lib.path).bind (·.promotedHash?) with
        | some hash => {trace with hash}
        | none => trace
    built := built.mix builtGroup
    libTrace := libTrace.mix group
  unless presetup.trace.inputs[1]?.map (·.hash) == some built.hash do
    throwThe String "its library trace is not the one that its setup made"
  return some libTrace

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
  let promoted ← promotedModules.atomically (m := BaseIO) get
  -- Only the promotion of a transitive import changes the module's import info
  let importPromoted ← if promoted.isEmpty then pure false else do
    let imps ← awaitBuilt mod.name.toString (← mod.transImports.fetch)
    pure (imps.any (promoted.contains ·.name))
  let info? ← if importPromoted then
      (promotedImportInfo? promoted mod.name presetup.isModule presetup.directImports).run' {}
    else pure none
  let libTrace? ← mod.promotedLibTrace? presetup
  if info?.isNone && libTrace?.isNone then return s.mixTimeout presetup.trace
  let malformed := "its trace is not the one that its setup makes"
  -- `recFetchPreSetup` mixes the imports' trace into the first input of the module's trace, after the library's
  -- extra dependencies' trace, and the library trace is its second input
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
(`none` if `descrs` describes no such output). With `sidecars`, the usage-cutoff records count as outputs too: the
pack (`.usepack`), or, for outputs described before packs, the `.usage`, `.resolved` and `.usekey`. Empty if every
output matches.
-/
def Module.outputMismatches (mod : Module) (isModule postponesCompile : Bool) (descrs : ModuleOutputDescrs)
    (sidecars := false) : JobM (Array (FilePath × Option ArtifactDescr)) := do
  let records : Array (Bool × FilePath × Option ArtifactDescr) :=
    if descrs.usepack?.isSome then #[(sidecars, mod.usepackFile, descrs.usepack?)] else #[
      (sidecars, mod.usageFile, descrs.usage?),
      (sidecars, mod.resolvedFile, descrs.resolved?),
      (sidecars, mod.usekeyFile, descrs.usekey?)]
  let required : Array (Bool × FilePath × Option ArtifactDescr) := #[
    (true, mod.oleanFile, some descrs.olean),
    (isModule, mod.oleanServerFile, descrs.oleanServer?),
    (isModule, mod.oleanPrivateFile, descrs.oleanPrivate?),
    (isModule && !postponesCompile, mod.irSigFile, descrs.irSig?),
    (isModule && !postponesCompile, mod.irFile, descrs.ir?),
    (true, mod.ileanFile, some descrs.ilean),
    (!(isModule && postponesCompile), mod.cFile, descrs.c?),
    (Lean.Internal.hasLLVMBackend (), mod.bcFile, descrs.bc?)] ++ records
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
Keeps the module's outputs for a build that does not compile it, if each is still what the saved trace describes
(`descrs?`): with `cacheWith? = some useLocalFile`, saves them to the cache, checking each while saving
(`recacheOutputArtifacts?`); otherwise checks their bytes (`outputMismatches`). Returns `none` if the trace records no
outputs or any output differs, so that the caller builds. Every path that keeps outputs it then vouches for under a new
input hash, or caches, goes through here: an up-to-date replay that caches its outputs and a usage skip
(`Module.skipOrBuild`). (Outputs restored from the usage index, which come from the cache, are checked as they are
restored, `Module.restoreFromUsageIndex?`.)
-/
def Module.keepOutputs? (mod : Module) (isModule postponesCompile : Bool) (descrs? : Option ModuleOutputDescrs)
    (cacheWith? : Option Bool) : JobM (Option ModuleOutputArtifacts) := do
  let some descrs := descrs? | return none
  match cacheWith? with
  | some useLocalFile => mod.recacheOutputArtifacts? isModule useLocalFile postponesCompile descrs
  | none =>
    unless (← mod.outputMismatches isModule postponesCompile descrs).isEmpty do return none
    return some (← mod.computeArtifacts isModule postponesCompile)

/--
Unpacks `ltar`, an archive of the module's outputs, into the build directory, with the archive's trace. In service
mode (`LAKE_REMOTE_EXEC` set, whether or not the service answers), it adds the archive mark, the one key `fromArchive`,
to that trace (`BuildMetadata.fromArchive`). Otherwise the trace stays as leantar wrote it.
-/
def Module.unpackLtar (self : Module) (ltar : FilePath) (inputHash : Hash) : JobM Unit := do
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
  unless (← getLakeEnv).remoteExec?.isSome do return
  -- Only the one key changes, not through `BuildMetadata.writeFile`: its `toJson` always adds `inputs` and `synthetic`,
  -- whose absence a reader outside Lake takes as an archive restore. A trace that is no JSON object is left as it is,
  -- for its reader to report
  if let .ok contents ← (IO.FS.readFile self.traceFile).toBaseIO then
    if let .ok trace@(.obj _) := Json.parse contents then
      IO.FS.writeFile self.traceFile (trace.setObjVal! "fromArchive" true).pretty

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

/-- Unpacks `ltar` (see `Module.unpackLtar`), and returns the messages of its log if it failed. -/
def Module.tryUnpackLtar (mod : Module) (ltar : FilePath) (inputHash : Hash) :
    JobM (Except Log Unit) := do
  try
    mod.unpackLtar ltar inputHash
    return .ok ()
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
    let arts := (← promotedModules.atomically (m := BaseIO) (return (← get).find? self.name)).getD arts
    self.checkArchivable arts
    let art ← arts.ltar?.getDM do
      if (← getNoBuild) then
        modify ({· with wantsRebuild := true})
        error "archive does not exist and needs to be built"
      else
        updateAction .build
        self.packLtar arts
    newTrace s!"{self.name.toString}:ltar"
    addTrace art.trace
    return art.path

/-- The `ModuleFacetConfig` for the builtin `ltarFacet`. -/
public def Module.ltarFacetConfig : ModuleFacetConfig ltarFacet :=
  mkFacetJobConfig recBuildLtar



/--
Packs the usage-cutoff records of a compile into a `.usepack` (`Lake.UsagePack`) at `pack`: the `.usage`, the
`.resolved` and the key's importer views that Lean wrote at `usage`, `resolved` and `views`, and `usekey?`, the
`.usekey` that `Module.acceptUsekey` made of them (none if it made none). A service compile supplies its three records in
`records?` instead: each as the bytes it read, or as the service's digest of a record it did not materialize
(`lazyRemoteRecord`), the views `none` if its outputs have none. Then removes the three files Lean wrote, so that the
module keeps one file of records. Writes nothing if there is no record at all.
-/
def packUsageRecords (usekey? : Option ByteArray) (usage resolved views pack : FilePath)
    (records? : Option (UsagePack.PartData × UsagePack.PartData × Option UsagePack.PartData) := none) : IO Unit := do
  let (usage?, resolved?, views?) ← match records? with
    | some (u, r, w) => pure (some u, some r, w)
    | none => pure ((← readIfExists usage).map UsagePack.PartData.held,
      (← readIfExists resolved).map UsagePack.PartData.held, (← readIfExists views).map UsagePack.PartData.held)
  removeFileIfExists views
  if usekey?.isNone && usage?.isNone && resolved?.isNone then return
  UsagePack.write pack usekey? views? usage? resolved?
  removeFileIfExists usage
  removeFileIfExists resolved
where
  readIfExists (file : FilePath) : IO (Option ByteArray) := do
    match (← (IO.FS.readBinFile file).toBaseIO) with
    | .ok bytes => return some bytes
    | .error (.noFileOrDirectory ..) => return none
    | .error e => throw e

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
file systems) by a copy, which then removes `staged`. The copy goes to a new file: `final` can be a hard link to a
Lake cache entry that other modules' outputs share (`Cache.insertEntry`), which a write in place would change.
-/
def publishFile (staged final : FilePath) : IO Unit := do
  createParentDirs final
  match (← (IO.FS.rename staged final).toBaseIO) with
  | .ok _ => pure ()
  | .error _ =>
    let bytes ← IO.FS.readBinFile staged
    removeFileIfExists final
    IO.FS.writeBinFile final bytes
    removeFileIfExists staged

/--
Compiles the module. `setup?` is its `ModuleSetup` if the caller already computed it
(`Module.skipOrBuild`); otherwise it is computed here. Only with usage cutoff enabled does Lean
record usage (`--usage`: digests in the `.olean`, the `.usage` and the `.resolved`) and Lake make the `.usekey`; Lake
then packs the three into the module's `.usepack` (`packUsageRecords`). The `modsysHash` the
key compares with the closure's after the compile is taken from `hashes?`, the module's decision before the compile
(`Module.skipOrBuild`), if given: the files it hashed were read before the compile, which makes the comparison
stricter (`usekeyBefore`).

One compile's outputs, records and messages are published as one unit. `lean` writes its outputs and records into a
directory of this compile's own (under `Package.stageDir`), and Lake hashes them, makes the key and packs the records
there, so that what the key binds is what this compile wrote, never a file another build wrote at the same path (two
workspaces that require one path package share its build directory, each holding only its own workspace's lock). The
key also binds the compile's log (`UsekeySidecar.log`), which the trace records. Then, under the module's publication
lock (`Module.lockPublication`), the old trace goes first, then the old outputs and records, then this compile's files
are renamed into place, and `buildAction` writes the trace last, before the lock is released: a crash at any point
leaves no trace, so the module compiles again, and a build that shares the build directory publishes before or after.
The compile holds a lock in its own directory until it ends; a later compile of the module removes, under the
publication lock, each such directory whose lock nobody holds (`Module.removeStaleStages`): what a crashed build left.
-/
def Module.buildLean
  (mod : Module) (presetup : ModulePreSetup) (setup? : Option ModuleSetup := none)
  (hashes? : Option ContentHashes := none)
: JobM ModuleOutputArtifacts := do
  let depTrace ← getTrace
  mod.noteDecisionProgress ({· with compiling := true})
  -- The publication lock, held from the publication of the outputs until `buildAction` has written the trace
  let lock ← IO.mkRef (none : Option IO.FS.Handle)
  -- The trace and local hash that the compile saves (`buildAction`'s `finalize`): the build's own, or for a compile
  -- with no key, one no build matches
  let final ← IO.mkRef (depTrace, some presetup.localTrace.hash)
  try
    buildAction depTrace mod.traceFile (localHash? := some presetup.localTrace.hash)
      (finalize := some (final.get : JobM _)) do
    -- The log that `buildAction` saves in the trace: every entry from here on
    let logPos ← getLogPos
    let usage ← usageCutoffEnabled
    -- New and empty for this compile (`createDir` fails on a name that exists), so that nothing in the stage existed
    -- before the compile but what Lake puts there, and the stage is scratch for the compile
    -- (`ModuleReads.ofLeanRecord`); its lock is held until the compile ends (`Module.removeStaleStages`)
    let (stage, stageId, stageLock) ← mod.newStage
    try
      -- A file of the module's build directory in the compile's own directory: by its name
      let staged (file : FilePath) : FilePath := stage / (file.fileName.getD file.toString)
      let args := mod.weakLeanArgs ++ mod.leanArgs
      -- With the cutoff, Lean also writes its part of the `.usekey` (`--usekey`) and the compact record of the `.usage`
      -- (`--usage-compact`), from which Lake makes the key without reading the `.usage` (`Module.acceptUsekey`)
      let args := if usage then
          args ++ #[s!"--usage={staged mod.usageFile}", s!"--usekey={staged mod.usekeyPartFile}",
            s!"--usage-compact={staged mod.usageCompactFile}", s!"--usekey-views={staged mod.usekeyViewsFile}"]
        else args
      -- The compile's dependency file (`Lean.ReadRecord`)
      let leanReads := stage / "reads.lean.json"
      let args := args.push s!"--reads={leanReads}"
      -- The `./` package-relative source name is `Core.Context.fileName` and part of the key
      -- (`Module.srcPath`). Use `FilePath.join`: Lake's scoped `/` removes a leading `.`.
      let relSrcFile := FilePath.join "." (relPathFrom mod.pkg.dir presetup.srcFile)
      let setup ← setup?.getDM (mkModuleSetup mod presetup)
      let finals := mod.mkArtifacts presetup.srcFile presetup.isModule
      let outputPaths : ModuleArtifacts := {finals with
        olean? := finals.olean?.map staged, oleanServer? := finals.oleanServer?.map staged
        oleanPrivate? := finals.oleanPrivate?.map staged, ilean? := finals.ilean?.map staged
        irSig? := finals.irSig?.map staged, ir? := finals.ir?.map staged, c? := finals.c?.map staged
        bc? := finals.bc?.map staged}
      -- A compile that fails leaves no outputs, as before: the old ones describe sources that changed
      mod.clearOutputArtifacts
      let before? ← if usage then some <$> usekeyBefore setup.importArts hashes? (roots? := memoRoots? presetup)
        else pure none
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
      for (_, a) in setup.importArts do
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
        stageId := some stageId, cutoff := usage, ranFrom, listings,
        keyedEnv := keyedEnvNames (← getLakeEnv).leanEnv}
      -- Test hooks, which only wait, so neither hides an observation nor enters the key: with `LAKE_TEST_HOLD_DIR`, a
      -- module whose `<dir>/<module>.hold` exists has its compile held in its build slot before `lean` starts (Lake
      -- writes `<dir>/<module>.started` and waits for `<dir>/<module>.go`); `LAKE_TEST_HOLD_AFTER` goes to `lean` as
      -- `LEAN_TEST_HOLD_AFTER`, which holds the compile after it observes a path (`lean_io_record_observe`). The
      -- usage recorders' test-only switches (`usageTestEnv`) go to `lean` as they are.
      let holdDir? := (← IO.getEnv "LAKE_TEST_HOLD_DIR").map FilePath.mk
      let holdAfter := (← IO.getEnv "LAKE_TEST_HOLD_AFTER").map (fun v => #[("LEAN_TEST_HOLD_AFTER", v)]) |>.getD #[]
      let holdAfter := holdAfter ++ (← usageTestEnv) ++ (← leanRuntimeEnv)
      withJobBuildSlot do
        if let some dir := holdDir? then
          if ← (dir / s!"{mod.name}.hold").pathExists then
            IO.FS.writeFile (dir / s!"{mod.name}.started") ""
            repeat
              if ← (dir / s!"{mod.name}.go").pathExists then break
              IO.sleep 20
        compileLeanModule relSrcFile relSrcFile setup mod.setupFile outputPaths args
          (← getLeanPath) (← getLean) (takeSlot := false) (cwd? := some mod.pkg.dir)
          (leanEnv := (← getLakeEnv).leanEnv ++ holdAfter)
      mod.checkSourceUnchanged presetup
      -- A compile whose observations its key does not all determine (`ModuleReads.ofLeanRecord`), or one that reached
      -- a keyed file other than the one its key holds, or a keyed file whose bytes changed while it ran, gets no key:
      -- a trace no build matches, no usage key, and no cache entry (`cacheOutputs` checks the record)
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
      -- cache step's mapping and usage index), and the next build compiles it again
      let reads := if changed?.isSome then {verdict.reads with known := false} else verdict.reads
      let keyed := reads.known
      let mut nonce? : Option BuildTrace := none
      unless keyed do
        if let some nonce ← ModuleReads.unknown.trace? then
          nonce? := some nonce
          final.set (depTrace.mix nonce, some (presetup.localTrace.mix nonce).hash)
      -- A keyed compile is saved, trace and usage key, as the next build computes it from the record this compile
      -- writes (a module whose last compile observed only what its key determines), whatever the record before it said
      -- (e.g., none, lost with the outputs of a compile that failed): else the next build compiles the module once more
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
      -- A keyed compile writes its usage key; one with no key writes no `.usekey`, but the same record as the binding
      -- of its `.usage` to its outputs for its importers (`Module.usebindFile`), so that they decide on its outputs and
      -- a module with no key costs them nothing while its outputs stay the same. That record holds the local hash of
      -- the compile's trace, which no other build computes
      if let some (modsysBefore, untrustedBefore) := before? then
        let keyPresetup := match nonce? with
          | some n => {presetup with localTrace := presetup.localTrace.mix n}
          | none => presetup
        -- the compact record is kept for the usage index only where `Module.indexUsage` takes it after the build
        let indexed := keyed && (mod.usageEligible matches .ok _) && (← mod.pkg.isArtifactCacheWritable) &&
          (← mod.pkg.restoreAllArtifacts)
        let part? := (← (IO.FS.readBinFile (staged mod.usekeyPartFile)).toBaseIO).toOption
        let compact? : Option UsagePack.PartData ← if indexed then do
            let bytes? := (← (IO.FS.readBinFile (staged mod.usageCompactFile)).toBaseIO).toOption
            pure <| (bytes?.filter (!·.isEmpty)).map .held
          else pure none
        let key? ← mod.acceptUsekey keyPresetup setup.importArts part? (log := do return (← getLog).takeFrom logPos)
          (some modsysBefore) untrustedBefore (inputHash? := some (← final.get).1.hash) (keep := indexed)
          (compact? := compact?) (roots? := memoRoots? presetup)
          (usageBytes := do return (← (IO.FS.readBinFile (staged mod.usageFile)).toBaseIO).toOption)
        packUsageRecords (key?.filter fun _ => keyed) (staged mod.usageFile) (staged mod.resolvedFile)
          (staged mod.usekeyViewsFile) (staged mod.usepackFile)
        if let some bind := key?.filter fun _ => !keyed then IO.FS.writeBinFile (staged mod.usebindFile) bind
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
      if (← (staged mod.usepackFile).pathExists) then
        publishFile (staged mod.usepackFile) mod.usepackFile
      if (← (staged mod.usebindFile).pathExists) then
        publishFile (staged mod.usebindFile) mod.usebindFile
      let art? (file : FilePath) : Option Artifact := arts.find? (·.path == file)
      let some oleanArt := art? mod.oleanFile | error "unreachable: no .olean artifact"
      let some ileanArt := art? mod.ileanFile | error "unreachable: no .ilean artifact"
      -- Outputs whose key does not cover the compile's reads get no cache entry (`ModuleOutputArtifacts.cacheSkipped`)
      let oleanArt := if keyed then oleanArt else {oleanArt with cacheSkipped := true}
      mod.noteTerminal "compiled"
      return {
        isModule, olean := oleanArt, ilean := ileanArt
        oleanServer? := art? mod.oleanServerFile, oleanPrivate? := art? mod.oleanPrivateFile
        irSig? := art? mod.irSigFile, ir? := art? mod.irFile, c? := art? mod.cFile, bc? := art? mod.bcFile
        reads? := art? mod.readsFile
      }
    finally
      discard <| (removeDirAllIfExists stage).toBaseIO
      discard <| stageLock.unlock.toBaseIO
  finally
    if let some h ← lock.get then discard <| h.unlock.toBaseIO

/--
Reads a usage-index file (`Cache.writeUsageIndex`): its output descriptions, compile log and service record, if any.
Returns `none` if it cannot be read or parsed (e.g., another process removed it).
-/
def readUsageIndexEntry? (file : FilePath) :
    BaseIO (Option (ModuleOutputDescrs × Log × Option RemoteExec.Record)) := do
  let .ok contents ← (IO.FS.readFile file).toBaseIO | return none
  let .ok (out : CacheOutput) := Json.parse contents >>= fromJson? | return none
  let .ok descrs := ModuleOutputDescrs.fromJson? out.data | return none
  return some (descrs, out.log?.getD {}, out.remote?)

/--
Whether the cache entry `art` still has the bytes its name records (`computeBinFileHash`). If not, it changed in
place: it is moved into the cache's quarantine directory, with a warning, so that no build restores it again.
-/
def checkUsageIndexEntry (art : Artifact) : JobM Bool := do
  if let .ok hash ← (computeBinFileHash art.path).toBaseIO then
    if hash == art.hash then return true
  logWarning s!"usage index: {art.path}: its bytes are not those its name records; {← quarantineEntry art}"
  return false

/--
Looks in the usage index (`Cache.usageCandidates`) for a compile of the module, with its local inputs
(`ModulePreSetup.localTrace`), whose outputs pass the usage cutoff's check against the module's current imports
(`importArts`). Each candidate, most recently written first, is resolved against the local cache only (no artifact is
downloaded), pre-filtered (`usagePrefilter`), and decided by the cutoff's own check (`Module.usageVerdict`) on its
cache files, which reads them in `hashes`, the module's decision. A candidate that passes goes to `accept`, with its
name (`usageIndexName`), its outputs in the cache, the log of its compile and its service record, if any; the first
one `accept` takes ends the lookup. With `requireRecord` (a decision in service mode), a candidate with no service
record is skipped. A candidate that cannot be read or resolved, or that names no `.usage` or `.usekey` is skipped, and
so is one whose cached files cannot be read during its check (e.g., another process removed an entry after the
resolve). A candidate whose check found its `.olean` is not the one its key records has that cache entry checked
(`checkUsageIndexEntry`).

Before it reads a candidate's entry, the lookup compares its record's header with what the pre-filter found current
for earlier candidates since the last check (`headerRejects`, `UsageMemo`), and rejects there a candidate whose header
has `noskip`, `digested` names that do not cover the closure, or other digests for a used module an earlier
pre-filter compared. A check can bind importees, so the memo starts again after each one.

A lookup that found any candidate logs one verbose line: `usage index: restored <name> (...) at rank <r>` or
`usage index: no match (...)`, where `(...)` counts the candidates, those whose usage record the pre-filter read (its
compact record or its `.usage`, `readCandidateUsage?`, or the record's header alone; `parsed`) and those that reached
the check (`fully checked`), with the wall and current-thread CPU time the pre-filter took apart from reading views,
the views this lookup added (`UsageView`) and their wall and CPU read times, the importees the checks bound
(`ContentHashes.imports`) that the module's same-tree check had not, with their wall and CPU check times, and the
candidates rejected by their record's header; `<r>` is the restored candidate's position among the candidates, most
recent first (from 1), which shows how many of them a lookup needs.
-/
def Module.lookupUsageIndex (mod : Module) (presetup : ModulePreSetup) (importArts : NameMap ImportArtifacts)
    (hashes : ContentHashes) (requireRecord : Bool)
    (accept : String → ModuleOutputArtifacts → Log → Option RemoteExec.Record → JobM (Option α)) :
    JobM (Option α) := do
  let candidates ← (← getLakeCache).usageCandidates mod.pkg.cacheScope presetup.localTrace.hash
  if candidates.isEmpty then return none
  -- The views this lookup added, with wall and current-thread CPU nanoseconds spent reading them
  let views ← IO.mkRef ((0, 0, 0) : Nat × Nat × Nat)
  let memo ← IO.mkRef ({} : UsageMemo)
  let headerRejected ← IO.mkRef 0
  let boundBefore := (← hashes.imports.get).size
  -- An importee as the module's decision bound it, if it did, else as the build's view of it
  let importee? (m : Name) : JobM (Option (Option ModuleUsage.Digest × BoundView)) := do
    if let some read := (← hashes.imports.get)[m]? then
      let .ok (some (olean, imp)) := read.2 | return none
      return some (← hashes.find? olean, imp)
    let start ← IO.monoNanosNow
    let cpuStart ← IO.threadCpuNanosNow
    let (view, read) ← usageView? importArts m
    if read then
      let stop ← IO.monoNanosNow
      let cpuStop ← IO.threadCpuNanosNow
      views.modify fun (n, ns, cpuNs) => (n + 1, ns + (stop - start), cpuNs + (cpuStop - cpuStart))
    return view
  -- The candidate's outputs, the log of its compile, files and its key's `.olean` hash if it passes the pre-filter,
  -- and whether its usage record was read
  let prefilter (file : FilePath) :
      JobM (Option (ModuleOutputArtifacts × Log × Option RemoteExec.Record × UsageFiles ×
        ModuleUsage.Digest) × Bool) := do
    if ← headerRejects (Cache.usageIndexCompactFile file) (← memo.get) then
      headerRejected.modify (· + 1)
      return (none, true)
    let some (descrs, log, remote?) ← readUsageIndexEntry? file | return (none, false)
    if requireRecord && remote?.isNone then return (none, false)
    let arts? : Option ModuleOutputArtifacts ← id do
      try
        return some (← descrs.resolve none none)
      catch e =>
        -- A resolve that moved an entry to the quarantine (its stat was not the one stored with it, and its bytes are
        -- not those its name records: `resolveArtifact`) names it, as the check of a restored file does
        -- (`checkUsageIndexEntry`); any other failure skips the candidate quietly
        let log ← takeLogFrom e
        let quarantined (msg : String) := (msg.splitOn "cached artifact does not match its content hash").length > 1
        for entry in log.entries do
          if entry.level == .error && quarantined entry.message then
            logWarning s!"usage index: {entry.message}"
        return none
    let some arts := arts? | return (none, false)
    let (some usage, some usekey) := (arts.usagePath?, arts.usekeyPath?) | return (none, false)
    match (← usagePrefilter presetup importArts hashes importee? usekey usage
        (Cache.usageIndexCompactFile file) memo) with
    | .key => return (none, false)
    | .usage => return (none, true)
    | .passed keyOlean =>
      return (some (arts, log, remote?, {
        usekey
        usage
        olean := arts.olean.path
        resolved? := arts.resolvedPath?
      }, keyOlean), true)
  let stats (parsed checked prefilterNs prefilterCpuNs checkNs checkCpuNs : Nat) : JobM String := do
    let (viewsRead, viewsNs, viewsCpuNs) ← views.get
    let bound := (← hashes.imports.get).size - boundBefore
    return s!"{candidates.size} candidates, {parsed} parsed, {checked} fully checked; \
      prefilter {(prefilterNs - viewsNs) / 1000} µs ({(prefilterCpuNs - viewsCpuNs) / 1000} CPU µs); \
      {viewsRead} views read in {viewsNs / 1000} µs ({viewsCpuNs / 1000} CPU µs); \
      {bound} importees bound in {checkNs / 1000} µs ({checkCpuNs / 1000} CPU µs); \
      {← headerRejected.get} rejected by their record's header"
  let mut parsed := 0
  let mut checked := 0
  let mut prefilterNs := 0
  let mut prefilterCpuNs := 0
  let mut checkNs := 0
  let mut checkCpuNs := 0
  let mut rank := 0
  for file in candidates do
    rank := rank + 1
    let start ← IO.monoNanosNow
    let cpuStart ← IO.threadCpuNanosNow
    let (passed?, read) ← prefilter file
    let filtered ← IO.monoNanosNow
    let cpuFiltered ← IO.threadCpuNanosNow
    prefilterNs := prefilterNs + (filtered - start)
    prefilterCpuNs := prefilterCpuNs + (cpuFiltered - cpuStart)
    if read then parsed := parsed + 1
    let some (arts, log, remote?, files, keyOlean) := passed? | continue
    checked := checked + 1
    let checkCpuStart ← IO.threadCpuNanosNow
    let verdict ← id do
      try
        mod.usageVerdict presetup importArts hashes log files (entry? := some (file.fileStem.getD file.toString))
      catch e =>
        let log ← takeLogFrom e
        logVerbose <| log.entries.foldl (s!"{·}\n- {·.message}")
          s!"usage index: could not read the cached files of {file.fileStem.getD file.toString}:"
        return .compile "its cached files could not be read"
    memo.set {}
    unless verdict matches .upToDate do
      if let some hash ← hashes.find? arts.olean.path then
        if hash != keyOlean then discard <| checkUsageIndexEntry arts.olean
    checkNs := checkNs + ((← IO.monoNanosNow) - filtered)
    checkCpuNs := checkCpuNs + ((← IO.threadCpuNanosNow) - checkCpuStart)
    unless verdict matches .upToDate do continue
    let name := file.fileStem.getD file.toString
    if let some result ← accept name arts log remote? then
      logVerbose s!"usage index: restored {name} \
        ({← stats parsed checked prefilterNs prefilterCpuNs checkNs checkCpuNs}) at rank {rank}"
      return some result
  logVerbose s!"usage index: no match \
    ({← stats parsed checked prefilterNs prefilterCpuNs checkNs checkCpuNs})"
  return none

/--
Restores the outputs of a compile of the module that the usage index offers (`Module.lookupUsageIndex`), when its
build missed the cache by input hash, instead of compiling it: a candidate that passes the usage cutoff's check
against the module's current imports (`importArts`, in `hashes`, the module's decision), the most recent compile,
replaces the module's outputs and trace, if every file restored, sidecars included, has the
bytes its description records. A file that does not has its cache entry checked (`checkUsageIndexEntry`), and the
next candidate is taken, as it is when the restore fails (e.g., an entry was pruned meanwhile). If its check passed and
the restore then fails, the module's own outputs are already gone, so the module is compiled. Fails, as a usage skip
does, if the module's source changed during the build (`Module.checkSourceUnchanged`; with `line?`, the line of a
service-mode decision, that line's outcome is `source-changed`). With `requireRecord`, only candidates with a service
record are taken. Replays the log of the restored compile and writes the module's trace with it, its service record
and `depTrace`, as a restore from the cache by input hash does (`writeFetchTrace`), and returns the outputs, which are
in the cache, with that record; the caller records them under the module's input hash with that log.
-/
def Module.restoreFromUsageIndex? (mod : Module) (presetup : ModulePreSetup) (depTrace : BuildTrace)
    (importArts : NameMap ImportArtifacts) (hashes : ContentHashes) (requireRecord : Bool)
    (line? : Option ModuleLine) : JobM (Option (ModuleOutputArtifacts × Option RemoteExec.Record)) := do
  -- A compile from the index replaces the module's across a changed input: only with a known read record
  unless presetup.readsKnown do return none
  mod.lookupUsageIndex presetup importArts hashes requireRecord fun name cached log remote? => mod.withPublicationLock do
    -- Under the publication lock, as a compile publishes. The trace goes first, so that no outputs that are not the
    -- ones it describes are ever next to it
    removeFileIfExists mod.traceFile
    mod.clearOutputArtifacts
    mod.clearOutputHashes
    let restored? : Option ModuleOutputArtifacts ← id do
      try
        return some (← mod.restoreAllArtifacts cached)
      catch e =>
        let log ← takeLogFrom e
        logVerbose <| log.entries.foldl (s!"{·}\n- {·.message}") s!"usage index: could not restore {name}:"
        mod.clearOutputArtifacts
        mod.clearOutputHashes
        return none
    let some arts := restored? | return none
    let mismatches ← mod.outputMismatches presetup.isModule presetup.postponeCompile arts.descrs (sidecars := true)
    unless mismatches.isEmpty do
      let cache ← getLakeCache
      for (_, descr?) in mismatches do
        if let some descr := descr? then
          discard <| checkUsageIndexEntry {descr, path := cache.artifactDir / descr.relPath, mtime := 0}
      mod.clearOutputArtifacts
      mod.clearOutputHashes
      return none
    mod.checkKeptSourceRecorded line? presetup (some name)
    writeFetchTrace mod.traceFile depTrace.hash
      (toJson {arts.descrs.withoutRecords with ltar? := none}) log
      (some presetup.localTrace.hash) (remote? := remote?)
    mod.noteTerminal "indexRestore" (some name)
    return some (arts, remote?)

/--
Whether usage cutoff can apply to the module: cutoff is enabled, and the module is not part of a `precompileModules`
library. Such a module's compiles are recorded in the usage index (`Module.indexUsage`), and a build that misses the
cache by input hash looks them up.
-/
def Module.usageIndexApplies (mod : Module) : JobM Bool := do
  unless mod.usageEligible matches .ok _ do return false
  usageCutoffEnabled

/--
Whether usage cutoff applies to the module: it can (`Module.usageIndexApplies`), and its artifacts exist.
-/
def Module.usageCutoffApplies (mod : Module) (presetup : ModulePreSetup) : JobM Bool := do
  unless (← mod.usageIndexApplies) do return false
  mod.checkArtifactsExist presetup.isModule presetup.postponeCompile

/--
The name of the usage-index file (`Cache.usageIndexFile`) of the compile whose `.usekey` record is at `path`
(`Lake.UsagePack`) and whose key's own bytes (packed or, before packs, a file) have the
content hash `hash`: the hash of the key without its `input`. Compiles of one dependency state under other input
hashes (after an edit that no constant the module uses sees) differ only there, so they share one file, and the index
keeps more states. `hash` if the key cannot be read or records no `input`.
-/
def usageIndexName (path : FilePath) (hash : Hash) : BaseIO Hash := do
  let .ok (some bytes) ← (UsagePack.readSidecarBytes? path).toBaseIO | return hash
  let some s := String.fromUTF8? bytes | return hash
  let .ok (.obj kvs) := Json.parse s | return hash
  unless kvs.contains "input" do return hash
  return Hash.ofString (Json.obj (kvs.erase "input")).compress

/--
Records the module's outputs, `arts`, which are in the cache, in the usage index (`Cache.writeUsageIndex`) if a
lookup can read them: they name a `.usekey` (in their pack, or as a file before packs), the build restores artifacts
(`restore`), as a lookup requires, and usage cutoff can apply to the module. The entry has no archive and holds
`log` and `remote?` from the same build as its outputs. With it goes the compact record of its `.usage` that the
pre-filter reads: its bytes, or, for a record the build service holds, its digest, which a lookup fetches when it reads
it (`Lake.UsagePack.compactFileBytes`, `readCompactUsage?`), unless the index has a usable one already
(`hasCompactUsage`). The entry is named by its dependency state (`usageIndexName`); a record that is not usable is
written again here. When this process's compile made the key (`KeptKey`) and the pack holds that key, the name and the
compact record come from what the compile made (`takeKeptKey?`), without parsing the key or reading the `.usage`;
otherwise the record is made from the `.usage` (`compactUsage?`).
-/
def Module.indexUsage (mod : Module) (presetup : ModulePreSetup) (arts : ModuleOutputArtifacts) (restore : Bool)
    (log : Log) (remote? : Option RemoteExec.Record := none) : JobM Unit := do
  unless restore do return
  let some usekey := arts.usekeyPath? | return
  -- The key's own content hash, the name's fallback, as it was when the key was a file of its own; a pack whose
  -- compile made no key names none, as outputs without a `.usekey` file did before packs
  let keyHash ← match arts.usepack?, arts.usekey? with
    | some _, _ =>
      let .ok (some bytes) ← (UsagePack.readSidecarBytes? usekey).toBaseIO | return
      pure (Hash.ofByteArray bytes)
    | none, some key => pure key.hash
    | none, none => return
  unless (← mod.usageIndexApplies) do return
  let cache ← getLakeCache
  let kept? ← takeKeptKey? mod.name keyHash
  let name ← match kept? with
    | some k => pure k.indexName
    | none => usageIndexName usekey keyHash
  let compact := Cache.usageIndexCompactFile <|
    cache.usageIndexFile mod.pkg.cacheScope presetup.localTrace.hash name
  let compact? : Option UsagePack.PartData ← id do
    let some usage := arts.usagePath? | return none
    unless (arts.usepack? <|> arts.usage?).isSome do return none
    if (← hasCompactUsage compact usekey) then return none
    if let some k := kept? then return k.compact?
    return (← compactUsage? usage).map .held
  cache.writeUsageIndex mod.pkg.cacheScope presetup.localTrace.hash name
    (toJson {arts.descrs with ltar? := none}) log compact? (remote? := remote?)

inductive SkipOrBuildResult (α : Type) where
  | kept (arts : ModuleOutputArtifacts) (remote? : Option RemoteExec.Record)
  | continued (result : α)

/-- `Module.skipOrBuild` before it gives back the decision's memory: when it returns, nothing holds the decision's
`ContentHashes`. -/
def Module.skipOrBuildCore (mod : Module) (presetup : ModulePreSetup) (savedTrace : SavedTrace)
    (depTrace : BuildTrace) (cacheWith? : Option Bool) (requireRecord : Bool) (line? : Option ModuleLine)
    (compile : Option (UsageVerdict × ModuleSetup) → Option ContentHashes → JobM α) (checked : IO.Ref Bool) :
    JobM (SkipOrBuildResult α) := do
  let env ← getLakeEnv
  if env.usageCutoff && !env.usageCutoffKeep then
    mod.recordDecision "mode" [("mode", toJson "recordOnly")]
    return .continued (← compile none none)
  let hashes ← ContentHashes.new
  let build decided? : JobM (SkipOrBuildResult α) :=
    SkipOrBuildResult.continued <$> compile decided? (some hashes)
  -- The usage index restores a compile across a changed input: only for a module whose read record is known
  let indexed := cacheWith? == some true && presetup.readsKnown && (← mod.usageIndexApplies)
  let lookupOrBuild (decided : UsageVerdict × ModuleSetup) : JobM (SkipOrBuildResult α) := do
    if indexed then
      if let some (arts, remote?) ← timedStep mod.name "sob.indexLookup" <|
          mod.restoreFromUsageIndex? presetup depTrace decided.2.importArts hashes requireRecord line? then
        checked.set true
        return .kept arts remote?
    build (some decided)
  -- Without a verdict of its own, the lookup's setup still goes to the compile
  let noVerdict (reason : String) : JobM (SkipOrBuildResult α) := do
    mod.recordDecision "noVerdict" [("reason", toJson reason)]
    if indexed then lookupOrBuild (.compile reason, ← timedStep mod.name "sob.setup" <| mkModuleSetup mod presetup)
    else build none
  let .ok data := savedTrace | noVerdict "it has no trace"
  unless (← mod.usageCutoffApplies presetup) do return ← noVerdict "its outputs are missing"
  -- The cutoff's keep holds outputs across a changed input: only for a module whose read record is known
  unless presetup.readsKnown do return ← noVerdict "its read record is not known"
  -- A trace usually names no sidecar, so a restore through it brought back none that the build directory lost: those
  -- come from the mapping of the input the trace records, before the decision reads them
  if cacheWith? == some true then
    if let some descrs := savedTrace.moduleOutputDescrs? then
      mod.restoreMissingSidecars data.depHash descrs.olean.hash
  let setup ← timedStep mod.name "sob.setup" <| mkModuleSetup mod presetup
  -- The trace's log is what a skip replays: the records must be of the compile that logged it
  checked.set true
  let verdict ← timedStep mod.name "sob.verdict" <| mod.usageVerdict presetup setup.importArts hashes data.log
  -- The decision, and the importees whose records it took
  if ← logsUsageCutoffRecords then
    let listed (ms : Array Name) :=
      String.intercalate "," (ms.map (·.toString) |>.qsort (fun a b => compare a b == .lt)).toList
    logVerbose s!"usage cutoff: decision {mod.name}"
    let imports := (← hashes.facts.get).toArray.map (·.1)
    unless imports.isEmpty do logVerbose s!"usage cutoff: decision {mod.name} fact imports {listed imports}"
  unless verdict matches .upToDate do return ← lookupOrBuild (verdict, setup)
  -- Under the publication lock no compile publishes: the trace the decision read must still be there unchanged, so
  -- the outputs and records it decided on are still those of one compile, until the new trace is written. A compile
  -- takes the lock itself, so the fallback runs after it is released.
  let kept? : Except String ModuleOutputArtifacts ← mod.withPublicationLock do
    let unchanged := match ← readTraceFile mod.traceFile with
      | .ok d => (toJson d).compress == (toJson data).compress
      | _ => false
    unless unchanged do
      mod.recordDecision "keepRejected" [("candidate", decisionCandidateJson none), ("by", toJson "publication")]
      return .error "another build published its outputs while it was decided"
    let some arts ← mod.keepOutputs? presetup.isModule presetup.postponeCompile savedTrace.moduleOutputDescrs?
        cacheWith?
      | do
        mod.recordDecision "keepRejected" [("candidate", decisionCandidateJson none), ("by", toJson "keepOutputs")]
        return .error "its outputs are not what its trace describes"
    mod.checkKeptSourceRecorded line? presetup none
    updateAction .replay
    data.log.replay
    unless (← getNoBuild) do
      writeBuildTrace mod.traceFile depTrace (data.outputs?.getD .null) data.log
        (some presetup.localTrace.hash) (remote? := data.remote?)
      removeFileIfExists (mod.traceFile.addExtension "nobuild")
    return .ok arts
  match kept? with
  | .ok arts =>
    mod.noteTerminal "kept" (some "trace")
    return .kept arts data.remote?
  | .error reason => lookupOrBuild (.compile reason, setup)

/--
Skips compiling a module whose trace is stale if usage cutoff applies to it
(`Module.usageCutoffApplies`), its verdict (`Module.usageVerdict`) is `upToDate`, and its outputs are still what
the saved trace describes (`Module.keepOutputs?`): replays its saved log and rewrites its trace with `depTrace`,
which vouches for those outputs under the new input hash. Otherwise, with a writable cache that restores artifacts
(`cacheWith? = some true`), restores a compile of the module the usage index offers that passes the same check
(`Module.restoreFromUsageIndex?`), if usage cutoff can apply to the module (`Module.usageIndexApplies`): its build
directory need not hold outputs. Each keep returns `.kept` with the service record of the outputs it kept, if any.
With `requireRecord`, only index candidates that carry a service record are eligible. With `line?`, the line of a
service-mode decision, a keep whose source changed gives that line the outcome `source-changed`. With the usage cutoff
on and `LAKE_USAGE_CUTOFF_KEEP` off, nothing is kept: the decision is skipped. Otherwise, runs `compile` and returns
`.continued` with its result: `compile` receives the verdict and the module setup the check computed, if the cutoff
applies, and what the module's decision read (`ContentHashes`), and handles its own caching. With
`cacheWith? = some useLocalFile`, the outputs a keep returns are in the cache: kept ones were checked while saving
them (`recacheOutputArtifacts?`), and restored ones come from it.

Then, if usage cutoff can apply to the module and a decision checked it (a verdict, or a restore from the usage index),
gives the thread's empty memory pages back (`Lean.ModuleUsage.releaseThreadMemory`): a decision makes many short-lived
maps and arrays, and the thread that made them may wait long before it allocates again, while the build's task pool
adds a thread for each blocking wait. A module with nothing to check (no trace, no index entry) made none, and the
release, which walks the process's pages, would cost more than it gives back.
-/
def Module.skipOrBuild (mod : Module) (presetup : ModulePreSetup) (savedTrace : SavedTrace)
    (depTrace : BuildTrace) (cacheWith? : Option Bool)
    (compile : Option (UsageVerdict × ModuleSetup) → Option ContentHashes → JobM α)
    (requireRecord := false) (line? : Option ModuleLine := none) :
    JobM (SkipOrBuildResult α) := do
  let checked ← IO.mkRef false
  let result ← mod.skipOrBuildCore presetup savedTrace depTrace cacheWith? requireRecord line? compile checked
  if (← checked.get) && (← mod.usageIndexApplies) then
    timedStep mod.name "sob.release" ModuleUsage.releaseThreadMemory
  return result

section RemoteExec

/--
The outputs of the compile that just ran (`Module.buildLean`), saved to Lake's cache (`cacheOutputArtifacts`) only if
its read record is known, as in the cache step's check: a compile with no key publishes nothing to Lake's cache, not
even its outputs' bytes, which no build could find by its key.
-/
def Module.cacheCompiledArtifacts (mod : Module) (presetup : ModulePreSetup) (useLocalFile : Bool) :
    JobM ModuleOutputArtifacts := do
  let saved ← ModuleReads.load mod.readsFile (fresh := false)
  if saved.known then
    mod.cacheOutputArtifacts presetup.isModule useLocalFile presetup.postponeCompile
  else
    mod.computeArtifacts presetup.isModule presetup.postponeCompile

/-- Publishes the outputs and their record together, even when the index is the only entry we write. -/
def Module.writeServiceOutputs (mod : Module) (presetup : ModulePreSetup) (inputHash : Hash)
    (arts : ModuleOutputArtifacts) (restore : Bool) (log : Log) (remote? : Option RemoteExec.Record) :
    JobM Unit := do
  unless arts.cacheSkipped do
    (← getLakeCache).writeOutputs mod.pkg.cacheScope inputHash arts.descrs (log := log) (remote? := remote?)
  mod.indexUsage presetup arts restore log (remote? := remote?)

def Module.cacheRemoteOutputs (mod : Module) (presetup : ModulePreSetup) (inputHash : Hash)
    (arts : ModuleOutputArtifacts) (record : RemoteExec.Record) (usage : Bool) : JobM ModuleOutputArtifacts := do
  -- A service compile whose read record is not known (`ModuleOutputArtifacts.cacheIfKnown`) publishes nothing to Lake's
  -- cache, not even its outputs' bytes
  if arts.untraced || arts.cacheSkipped then return arts
  unless (← mod.pkg.isArtifactCacheWritable) do return arts
  try
    let restore ← mod.pkg.restoreAllArtifacts
    let cached ← timedStep mod.name "cache.arts" <| withBuildSlot do
      timedStep mod.name "cache.arts.inSlot" <|
        mod.cacheOutputArtifacts presetup.isModule restore presetup.postponeCompile
    if usage then
      let log := (← readTraceFile mod.traceFile).log
      unless cached.cacheSkipped do timedStep mod.name "cache.writeOutputs" do
        (← getLakeCache).writeOutputs mod.pkg.cacheScope inputHash cached.descrs (log := log) (remote? := some record)
      try
        timedStep mod.name "cache.indexUsage" <| mod.indexUsage presetup cached restore log (remote? := some record)
      catch e =>
        let log ← takeLogFrom e
        let details := log.entries.foldl (fun msg entry => s!"{msg}\n- {entry.message}") ""
        let saved := if cached.cacheSkipped then "" else "; the outputs and their mapping are in the local cache"
        logWarning s!"{mod.name}: could not save the usage-index entry of the build-service outputs{saved}:{details}"
    else unless cached.cacheSkipped do timedStep mod.name "cache.writeOutputs" do
      (← getLakeCache).writeOutputs mod.pkg.cacheScope inputHash cached.descrs
        (log := (← readTraceFile mod.traceFile).log) (remote? := some record)
    return cached
  catch e =>
    let log ← takeLogFrom e
    let details := log.entries.foldl (fun msg entry => s!"{msg}\n- {entry.message}") ""
    logWarning s!"{mod.name}: could not save build-service outputs to the local cache; \
      keeping the build outputs:{details}"
    return arts

/-- The import artifacts and closure evidence taken after the request promoted its imports, with the direct imports
through which the build's memo may check that closure (`memoRoots?`; `none` when a promotion replaced an import's
artifacts, which the memo does not describe). The action's part of the key holds the `modsysHash` of its input root,
which its digest names (`untrustedBefore`). -/
structure RemoteUsageInputs where
  importArts : NameMap ImportArtifacts
  /-- The closure's untrusted workspace modules (`untrustedBefore`), of which `Module.acceptUsekey` keeps those the
  compile read (`FlatRow.untrustedRead?`). -/
  untrusted : Array Name
  roots? : Option (Array Module)

inductive RemoteSourceState where
  /-- The prepared request's usage evidence and by-path retry parameters. -/
  | inline (prepared? : Option (RemoteUsageInputs × Json))
  | byPath

/-- One capture of the source, shared by all attempts. Only an inline request can supply key evidence. -/
structure InlineModuleSource where
  text : String
  /-- The source's executable bit, which the inline entry carries into the action as a path input's mode would. -/
  executable : Bool
  state : IO.Ref RemoteSourceState

def ModulePreSetup.inlineSource? (self : ModulePreSetup) : JobM (Option InlineModuleSource) := do
  let some mode ← ModuleUsage.fileMode self.srcFile | return none
  let .ok bytes ← (IO.FS.readBinFile self.srcFile).toBaseIO | return none
  let some text := String.fromUTF8? bytes | return none
  unless Hash.ofText text == self.srcHash do return none
  return some {text, executable := mode &&& 0o111 != 0, state := ← IO.mkRef (.inline none)}

def Module.retrySourceByPath (mod : Module) (source : InlineModuleSource) : JobM (Option Json) := do
  let .inline (some (_, params)) ← source.state.get | return none
  source.state.set .byPath
  logVerbose s!"{mod.name}: the build service refused the inline source; sending its path"
  return some params

def inlineUsageInputs? (source? : Option InlineModuleSource) : BaseIO (Option RemoteUsageInputs) := do
  let some source := source? | return none
  match ← source.state.get with
  | .inline prepared? => return prepared?.map (·.1)
  | .byPath => return none

def Module.missingRemoteUsage? (mod : Module) (result : RemoteExec.RunResult) : Option String :=
  mod.remoteUsageFiles.findSome? fun (rel, _, _) =>
    if result.outputs.any (·.rel == rel) then none else some rel

/-- Removes each old usage record without replacing a resource failure with a cleanup failure. -/
def Module.discardFailedUsage (mod : Module) : JobM Unit := do
  for file in #[mod.usepackFile, mod.usageFile, mod.resolvedFile, mod.usekeyFile, mod.usekeyViewsRecordFile] do
    if let .error e ← (removeFileIfExists file).toBaseIO then
      logWarning s!"{file}: could not remove stale usage record: {e}"
    if let .error e ← (clearFileHash file).toBaseIO then
      logWarning s!"{file}: could not remove stale usage hash: {e}"

/-- Computes the artifacts and the trace that describes the promoted inputs. For cutoff builds, the `.usekey` is made
from the part of it the action wrote (`Module.acceptUsekey`), whose bytes must be those the run's record names (with no
such part, the module gets no key), and the key records `log`, the log that the module's trace will replay. A cutoff
record that the caller did not materialize (`lazyRemoteRecord`), or fetched on its own and could not fetch
(`Module.fetchRemoteRecords`), goes into the pack as the record's digest. -/
def Module.finishRemoteArtifacts (mod : Module) (presetup : ModulePreSetup) (s : RemoteSession)
    (record : RemoteExec.Record) (usage : Bool) (inputs? : Option RemoteUsageInputs) (log : JobM Log) (prior : Bool) :
    JobM (ModuleOutputArtifacts × BuildTrace) := do
  if !usage then
    let arts ← timedStep mod.name "fin.arts" <| withBuildSlot do
      timedStep mod.name "fin.arts.inSlot" <| mod.computeArtifacts presetup.isModule presetup.postponeCompile
    return (arts, ← timedStep mod.name "fin.retrace" <| mod.retrace presetup s)
  let arts ← timedStep mod.name "fin.arts" <| withBuildSlot <| timedStep mod.name "fin.arts.inSlot" do
    -- The object of the `.olean` whose bytes give its hash, so that an importer's compile can be keyed by it
    let (olean, oleanObj?) ← withFileObj mod.oleanFile (IO.FS.readBinFile mod.oleanFile)
    mod.computeArtifacts presetup.isModule presetup.postponeCompile (some (Hash.ofByteArray olean))
      (oleanObj? := oleanObj?)
  let (depTrace, traced) ← match ← timedStep mod.name "fin.retrace" <| mod.retraceInputs presetup s with
    | .ok trace => pure (trace, true)
    | .error why => do
      logVerbose s!"{mod.name}: not tracing its service outputs: {why}"
      removeFileIfExists mod.traceFile
      pure (s.mixTimeout presetup.trace, false)
  let hasKeyPart := record.outputs.contains remoteUsekeyPartName
  -- a record Lake fetched on its own and could not fetch (`Module.fetchRemoteRecords`) goes in by its digest too
  let readRecord (ext : String) (file : FilePath) : JobM UsagePack.PartData := do
    if lazyRemoteRecord hasKeyPart prior ext ||
        (remoteFetchedRecord hasKeyPart prior ext && !(← file.pathExists)) then
      let some o := record.outputs.get? ext | error s!"the build service's record of {mod.name} has no output {ext}"
      return .remote o.digest
    return .held (← ModuleUsage.readFileStamped file).1
  let (usage, resolved, views?) ← timedStep mod.name "fin.readRecords" do
    let views? ← if record.outputs.contains remoteUsekeyViewsName then
        some <$> readRecord remoteUsekeyViewsName mod.usekeyViewsFile
      else pure none
    return (← readRecord "usage" mod.usageFile, ← readRecord "resolved" mod.resolvedFile, views?)
  -- The part's bytes must be the ones the run's record names: their SHA-256 begins with `Digest.ofBytes` of them (the
  -- first 128 bits of SHA-256, which Lean's runtime computes)
  let partNamed (bytes : ByteArray) : IO Bool := do
    let d ← IO.lazyPure fun _ => ModuleUsage.Digest.ofBytes bytes
    return (record.outputs.get? remoteUsekeyPartName).any fun o =>
      bytes.size == o.digest.size && o.digest.hash.startsWith d.hex
  let key? : Option ByteArray ← id do
    unless traced do return none
    let some inputs := inputs? | return none
    let .ok part ← (IO.FS.readBinFile mod.usekeyPartFile).toBaseIO | return none
    unless ← timedStep mod.name "fin.partDigest" (partNamed part) do return none
    -- the compact record is kept for the usage index only where `Module.indexUsage` takes it (`cacheRemoteOutputs`),
    -- by the service's digest: Lake does not materialize it (`lazyRemoteRecord`)
    let indexed := presetup.reads.known && (← mod.usageIndexApplies) && (← mod.pkg.isArtifactCacheWritable) &&
      (← mod.pkg.restoreAllArtifacts)
    let compact? : Option UsagePack.PartData := if !indexed then none else
      (record.outputs.get? remoteUsageCompactName).bind fun o =>
        if o.digest.size == 0 then none else some (.remote o.digest)
    timedStep mod.name "fin.acceptUsekey" <|
    mod.acceptUsekey presetup inputs.importArts (some part) log none inputs.untrusted
      (inputHash? := some depTrace.hash) (keep := indexed) (compact? := compact?) (roots? := inputs.roots?)
      (recorded? := some fun ext => (record.outputs.get? ext).map (·.digest.hash))
      -- the `.usage`'s closure rows, read only where the part's do not decide: fetched by the service's digest if Lake
      -- did not materialize it (`lazyRemoteRecord`)
      (usageBytes := match usage with
        | .held bytes => pure (some bytes)
        | .remote d => (·.map (·.1)) <$> fetchRecord? mod.usageFile d none)
  removeFileIfExists mod.usekeyPartFile
  removeFileIfExists mod.usageCompactFile
  -- A compile with no key writes no `.usekey`, but the binding for its importers (`Module.usebindFile`), as locally
  let keyed := presetup.reads.known
  removeFileIfExists mod.usebindFile
  timedStep mod.name "fin.pack" <|
    packUsageRecords (key?.filter fun _ => keyed) mod.usageFile mod.resolvedFile mod.usekeyViewsFile mod.usepackFile
      (records? := some (usage, resolved, views?))
  if let some bind := key?.filter fun _ => !keyed then IO.FS.writeBinFile mod.usebindFile bind
  return ({arts with untraced := !traced || inputs?.isNone}, depTrace)

mutual

/--
The module's service outputs, selected once across its importers (`promoteOnce`). A saved record
describes the module's outputs, not the imports against which its job reused them. Settle those
imports before deciding whether to reuse the record. A service compile in this build already did so.
-/
partial def Module.serviceFor (mod : Module) (s : RemoteSession) : JobM (Except PromotionError ModuleService) :=
  promoteOnce modulePromotions mod.name do
    let some arts ← (← mod.elabArts.fetch).wait?
      | return .error (.failed s!"{mod.name}: its build failed")
    if arts.untraced then
      if let some record ← untracedServiceRecords.atomically (m := BaseIO) (return (← get).find? mod.name) then
        return .ok {record}
    if let some record ← mod.serviceRecordOf? arts then
      unless (← usageCutoffEnabled) do return .ok {record}
      if ← serviceInputHashes.atomically (m := BaseIO) (return (← get).contains mod.name) then
        return .ok {record}
      let some presetup ← (← mod.presetup.fetch).wait?
        | return .error (.failed s!"{mod.name}: its setup failed")
      let setup ← mkModuleSetup mod presetup
      let compatible ← match ← serviceImportsUnchanged setup.importArts s with
        | .ok same => pure same
        | .error e => return .error e
      if compatible then
        if presetup.plugins.isEmpty && presetup.dynlibs.isEmpty then
          return .ok {record}
        if let .error e ← remoteHead presetup s then return .error e
        match ← (mod.promotedLibTrace? presetup).run with
        | .ok none => return .ok {record}
        | .ok (some libs) =>
          if presetup.trace.inputs[1]?.any (·.hash == libs.hash) then return .ok {record}
        | .error _ => pure ()
      return ← mod.promote s (some setup)
    mod.promote s

/--
Promotes the module (see "Promotion of the inputs of service actions" in `Lake.Build.RemoteExec`): runs its own action
on the service, its imports and plugins promoted first (`Module.remoteRunRequest`, `remoteHead`), and materializes the
outputs over its files. The `.hash` files, the trace and the Lake cache entry (`cacheRemoteOutputs`) then follow the
service's bytes, with the service's record, the trace and the entry under the hash of the module's inputs after their
promotion (`Module.retrace`); the old `.ltar` (packed from the old outputs) and the trace of a `--no-build` run go.
With the usage cutoff off, the usage records go too; with it on, the service compile writes them, and they are packed
again with a usage key only on evidence from the accepted inline request (`Module.finishRemoteArtifacts`). Outputs of a
request that took the source by path, or whose promoted inputs' hash cannot be established, are untraced
(`ModuleOutputArtifacts.untraced`): they replace the local files but get no trace, cache entry, usage-index entry or
archive. When the old `.ltar` existed or the build writes `-o` mappings, the archive of traced outputs is packed again,
and the module's `-o` entry, which its `irArts` job wrote before any promotion of the module (`trackOutputsIfEnabled`),
becomes the hash of the trace mapped to that archive (`Module.notePromoted`). The run, the materialize and the writes
hold the input lock of the module's input under the hash from before that promotion, which the module's build takes
(`promotionRun`); under it, a cache entry that has the service's record (another process promoted the module) is
restored instead, with no request, and leaves the same records (`Module.restorePromoted?`), unless
`incompatibleSetup?` supplies the setup because the previous outputs failed validation (`Module.serviceFor`). The
module's job wrote its one line already, and the promotion replays none of Lean's messages and counts in no statistic.
When the module's source changed since the build hashed it (`Module.sourceChanged?`), the run may have read the new
source, so the promotion fails with that message and writes nothing.
-/
partial def Module.promote (mod : Module) (s : RemoteSession) (incompatibleSetup? : Option ModuleSetup := none) :
    JobM (Except PromotionError ModuleService) := do
  let some presetup ← (← mod.presetup.fetch).wait?
    | return .error (.failed s!"{mod.name}: its setup failed")
  let msg (what : String) := s!"promoting {mod.name}: {what}"
  -- The restore of another process's promotion looks under the key of a compile that read only its handed inputs (a
  -- known empty record): a promotion whose compile read a file the client staged has no Lake cache entry
  -- (`ModuleOutputArtifacts.cacheIfKnown`), so its module goes to the service. The input lock and the request stay
  -- those of the module's input before the promotion.
  let handedOnly := presetup.withReads {} none
  let handed ← IO.mkRef ({} : ServiceHanded)
  -- The request stages handed files by path (`Module.withHandedUnchanged`)
  let changedBefore? ← presetup.handedChanged? (libs := false)
  let usage ← usageCutoffEnabled
  let source? ← if usage then presetup.inlineSource? else pure none
  let localHashOf (p : ModulePreSetup) := if usage then some p.localTrace.hash else none
  let restore? : Option (JobM (Option ModuleService)) := if incompatibleSetup?.isSome then none else some do
    if usage then
      let .ok trace ← mod.retraceInputs handedOnly s | return none
      -- a restore writes the module's outputs and records: the rest of the build reads them again
      withUsageMemoDropped mod.name <| mod.withPublicationLock <| mod.restorePromoted? trace (localHashOf handedOnly)
    else
      mod.withPublicationLock <| mod.restorePromoted? (← mod.retrace handedOnly s) (localHashOf handedOnly)
  promotionRun s msg mod.pkg (s.mixTimeout presetup.trace).hash
    (mod.serviceRequest presetup s usage source? incompatibleSetup? (handed? := some handed)) restore?
    (retryInvalid? := source?.map mod.retrySourceByPath) fun result => do
  if let some changed ← mod.sourceChanged? presetup then
    return .error (.failed (msg
      s!"{changed}; the promotion wrote nothing (build again to compile the current version)"))
  let outputFiles := mod.remoteOutputFiles usage
  let mut found := #[]
  for o in result.outputs do
    let some (_, ext, file) := outputFiles.find? (·.1 == o.rel)
      | return .error (.failed (msg s!"the build service returned an unexpected output {o.rel}"))
    found := found.push (ext, o.digest, file, o.executable)
  if usage then
    if let some rel := mod.missingRemoteUsage? result then
      return .error (.failed (msg s!"the build service did not return output {rel}"))
  let inputs? ← inlineUsageInputs? source?
  -- the promotion writes the module's outputs and records: the rest of the build reads them again
  withUsageMemoDropped mod.name do
  -- whether the module had outputs from before in this tree, whose importers are then about to be decided
  let prior ← mod.oleanFile.pathExists
  -- Publication, under the module's lock until the trace is written (`Module.lockPublication`): the old trace goes
  -- first, so that a kill from here on leaves no trace that describes other outputs
  mod.withPublicationLockUntil fun published => do
  -- the trace written below keeps the log of the trace it replaces
  let oldLog := (← readTraceFile mod.traceFile).log
  removeFileIfExists mod.traceFile
  let materializeEpoch ← remoteEpoch
  -- A service record of an earlier compile never stands for this one's (`Module.serviceReads`)
  removeFileIfExists mod.serviceReadsFile
  let materialized ← materializeFiles s materializeEpoch (eagerRemoteOutputs prior found)
  -- The files can hold other bytes now
  mod.clearOutputHashes
  if let .error e := materialized then
    return .error (.ofError e materializeEpoch (msg s!"materializing failed: {e.message}"))
  mod.fetchRemoteRecords s prior found
  let hadLtar ← mod.ltarFile.pathExists
  removeFileIfExists mod.ltarFile
  removeFileIfExists mod.usepackFile
  unless usage do
    removeFileIfExists mod.usageFile
    removeFileIfExists mod.resolvedFile
  removeFileIfExists mod.usekeyFile
  removeFileIfExists mod.usebindFile
  -- The compile's read record in Lake's terms, as `Module.buildRemote` reads it
  let reads ← mod.withHandedUnchanged presetup changedBefore? (← mod.serviceReads (← handed.get)) (libs := false)
  reads.save mod.readsFile
  let promoted := presetup.withReads reads (← reads.trace?)
  let record := RemoteExec.Record.ofOutputs result.action (found.map fun (ext, d, _, x) => (ext, d, x))
  let (arts, depTrace) ← mod.finishRemoteArtifacts promoted s record usage inputs? (pure oldLog) prior
  let arts := arts.cacheIfKnown reads
  let arts ← if arts.untraced then pure arts else do
    writeBuildTrace mod.traceFile depTrace (toJson arts.descrs) oldLog
      (localHash? := localHashOf promoted) (remote? := some record)
    published
    mod.cacheRemoteOutputs promoted depTrace.hash arts record usage
  published
  let arts ← mod.notePromoted depTrace hadLtar arts
  return .ok {record, promoted? := some arts}

/-- The `run` request of the module's action with its head (`remoteHead`, `Module.remoteRunRequest`), and each input
that it takes by digest with its local path. An import's file whose digest is one of `byPath` goes by path; a plugin or
dynlib of the head that the request takes by digest stays so. -/
partial def Module.serviceRequest (mod : Module) (presetup : ModulePreSetup) (s : RemoteSession)
    (usage : Bool) (source? : Option InlineModuleSource) (setup? : Option ModuleSetup)
    (handed? : Option (IO.Ref ServiceHanded) := none) (byPath : Array RemoteExec.Digest) :
    JobM (Except PromotionError (Json × Array (RemoteExec.Digest × FilePath))) := do
  match ← remoteHead presetup s with
  | .ok head => mod.remoteRunRequest presetup head s usage source? setup? (handed? := handed?) byPath
  | .error e => return .error e

/--
Settles the imports before reusing a record. Compare with the artifacts the job saw, not the older
action that made its outputs. Paths alone cannot show a change: promotion can replace a file in place.
-/
partial def serviceImportsUnchanged (importArts : NameMap ImportArtifacts) (s : RemoteSession) :
    JobM (Except PromotionError Bool) := do
  for (n, a) in importArts do
    let some imp ← findModule? n | continue
    match ← imp.serviceFor s with
    | .ok {promoted? := some arts, ..} =>
      let some old ← (← imp.elabArts.fetch).wait?
        | return .error (.failed s!"{imp.name}: its build failed")
      if old.changedImports arts a then return .ok false
    | .ok _ => pure ()
    | .error e => return .error e
  return .ok true

/--
The exact module-compile `run` request (contract C2.1): relative paths, `setup.json` inline, the toolchain as a
platform property, and the plugins and dynlibs of `head`. Each workspace import goes in with the outputs that its
service record describes (`Module.serviceFor`, which promotes an import that has none first), so that no local output
is an input: each of its files by the digest and executable bit of its output in that record, as `head` takes a
plugin, and by path when the record holds no such output or the digest is one of `byPath` (an input that the service
lost, `remakeLost`). The names in the input root, and so the action, are the same either way. With the usage cutoff
(`usage`), the compile writes `.usage` and `.resolved` (`--usage`), which are declared outputs. The source goes inline,
with its local path as `path` and, when it has one, its executable bit as `executable: true`, only while `source?` is
inline and the client reads that `path` (`remoteInlineSourcePath`); otherwise `source?` turns by-path, so that the
compile writes no usage key. The source is in the input root under two names when they differ, by path or inline
alike: first `src/<Module/Path>.lean` (`remoteClientSrcPath`), by which the client finds the module's root and its
declarations, then its path relative to the package's directory (`remoteSrcPath`), which `lean` is handed with a
leading `./`, so that `Core.Context.fileName` is a local compile's. An inline request also saves its by-path form in the source state, using the same
promoted inputs. Returns the request and the inputs that it takes by digest, each with its local path. It fails when
one of its names in the input root is absolute or has a `..` component (`checkInputRootNames`), which a module's or a
package's name can make.
-/
partial def Module.remoteRunRequest (mod : Module) (presetup : ModulePreSetup) (head : RemoteHead)
    (s : RemoteSession) (usage : Bool) (source? : Option InlineModuleSource) (setup? : Option ModuleSetup)
    (handed? : Option (IO.Ref ServiceHanded) := none) (byPath : Array RemoteExec.Digest) :
    JobM (Except PromotionError (Json × Array (RemoteExec.Digest × FilePath))) := do
  let setup ← timedStep mod.name "req.setup" <| setup?.getDM (mkModuleSetup mod presetup)
  noteStepCount mod.name "closure" fun _ => setup.importArts.size
  let mut serviceArts := setup.importArts
  -- Whether a promotion replaced an import's artifacts: the build's memo does not describe those (`memoRoots?`)
  let mut replaced := false
  -- The output on the service of each import file, by the file's name in the input root (`rewriteImportArts`)
  let mut serviceOutputs : Std.HashMap String RemoteExec.RecordOutput := {}
  let settleStart ← stepClock
  for (n, a) in setup.importArts do
    let some imp ← findModule? n | continue
    match ← imp.serviceFor s with
    | .ok service =>
      if let some arts := service.promoted? then
        serviceArts := serviceArts.insert n (arts.importArtifacts a)
        replaced := true
      for ext in importArtExts.flatten do
        if let some o := service.record.outputs.get? ext then
          serviceOutputs := serviceOutputs.insert (remoteLibPath imp ext) o
    | .error e => return .error e
  noteStepSince mod.name "req.settle" settleStart
  let (importArts, importFiles) ← timedStep mod.name "req.rewrite" <| rewriteImportArts serviceArts
  let mut importPaths : Array (FilePath × String) := #[]
  let mut importDigests : Array (FilePath × String × RemoteExec.RecordOutput) := #[]
  for (path, rel) in importFiles do
    match serviceOutputs[rel]? with
    | some o =>
      if byPath.contains o.digest then
        importPaths := importPaths.push (path, rel)
      else
        importDigests := importDigests.push (path, rel, o)
    | none => importPaths := importPaths.push (path, rel)
  let newSetup : ModuleSetup := {setup with
    importArts
    dynlibs := head.dynlibs.map FilePath.mk
    plugins := head.plugins.map fun p => Lean.Plugin.ofFilePath (FilePath.mk p)}
  let setupJson := (toJson newSetup).compress
  let srcRel := remoteSrcPath mod presetup.srcFile
  -- The client's name of the source, which it requires first (`remoteClientSrcPath`); a second entry when it differs
  let clientRel := remoteClientSrcPath mod
  let srcRels := if clientRel == srcRel then #[srcRel] else #[clientRel, srcRel]
  let oleanRel := remoteLibPath mod "olean"
  let ileanRel := remoteLibPath mod "ilean"
  let cRel := remoteIrPath mod "c"
  let bcRel := remoteIrPath mod "bc"
  let hasLLVM := Lean.Internal.hasLLVMBackend ()
  -- As `compileLeanModule` (`Build/Actions.lean`): code generation is postponed only for a module.
  let postpone := presetup.isModule && presetup.postponeCompile
  let mut argv := #[s!"{head.sysroot}/bin/lean"]
  argv := argv ++ mod.weakLeanArgs ++ mod.leanArgs
  if usage then
    argv := argv ++ #[s!"--usage={remoteLibPath mod "usage"}", s!"--usekey={remoteUsekeyPartName}",
      s!"--usage-compact={remoteUsageCompactName}", s!"--usekey-views={remoteUsekeyViewsName}"]
  argv := argv.push (mkRelPathString (FilePath.join "." (FilePath.mk srcRel)))
  argv := argv ++ #["-o", oleanRel, "-i", ileanRel]
  unless postpone do
    argv := argv ++ #["-c", cRel]
  if hasLLVM then
    argv := argv ++ #["-b", bcRel]
  -- Every compile writes its read record, as a local one does (`Module.buildLean`): at a fixed name in the input root, a
  -- declared output (`serviceReadsName`). The record leaves out the header's loads of the import artifacts the
  -- request hands (`--reads-handed`, the setup's `importArts`): the action's input digests hold their bytes, and Lake
  -- keys such a load by its name (`ModuleReads.classify`)
  argv := argv ++ #["--setup", "setup.json", "--json", s!"--reads={serviceReadsName}", "--reads-handed"]
  let mut outs := #[oleanRel, ileanRel]
  if presetup.isModule then
    outs := outs ++ #[remoteLibPath mod "olean.server", remoteLibPath mod "olean.private"]
    unless postpone do
      outs := outs ++ #[remoteLibPath mod "ir.sig", remoteLibPath mod "ir"]
  unless postpone do
    outs := outs.push cRel
  if hasLLVM then
    outs := outs.push bcRel
  if usage then
    outs := outs ++ (mod.remoteUsageFiles.map (·.1)).toArray
  outs := outs.push serviceReadsName
  outs := outs.qsort (fun a b => compare a b == .lt)
  let inline? : Option InlineModuleSource ← id do
    let some source := source? | return none
    unless (← source.state.get) matches .inline _ do return none
    -- A client that ignores `path` would find no `lean-remote.json` declaration for the module
    unless ← remoteInlineSourcePath do
      source.state.set .byPath
      return none
    return some source
  -- The files of the library's `needs` under the package's directory that compile-time code may read, exactly as the
  -- key took them (`ModulePreSetup.neededFiles`: one absent then is not staged), at their paths relative to that
  -- directory, as the source is: a read of one by the name a local compile uses (`lean` runs in the package's
  -- directory) finds it in the input root
  let needed := presetup.neededFiles.filterMap fun (p, h?) =>
    let rel := remoteSrcPath mod p
    if h?.isNone || (FilePath.mk rel).isAbsolute || rel.startsWith ".." then none else some (p, rel)
  let inputs := if inline?.isSome then importPaths ++ head.inputFiles ++ needed else
    srcRels.map (presetup.srcFile, ·) ++ importPaths ++ head.inputFiles ++ needed
  let digestInputs := importDigests ++ head.digestInputs
  let names := inputs.map (·.2)
  let names := if inline?.isSome then names ++ srcRels else names
  let names := names ++ digestInputs.map (·.2.1) ++ outs
  -- whether every name the request hands is in normal form (`ServiceHanded.plain`); `LEAN_PATH` is split as the
  -- service splits it (a key with `:` makes an entry of its own), and its entries are not handed files
  let plain ← match checkInputRootNames mod.name.toString names,
      checkInputRootNames mod.name.toString (head.leanPath.splitOn ":").toArray with
    | .error e, _ | _, .error e => return .error e
    | .ok plain, .ok _ => pure plain
  let inputsJson := inputs.map (fun (path, rel) => remoteInputByPath rel path) ++
    digestInputs.map fun (_, rel, o) => remoteInputByDigest rel o
  -- What the request hands the action, by its name in the input root (`Module.serviceReads`): an inline source under
  -- each of its names too
  if let some ref := handed? then
    let srcNames := if inline?.isSome then srcRels.map ((·, presetup.srcFile)) else #[]
    ref.set {
      names := inputs.map (fun (path, rel) => (rel, path)) ++ srcNames ++
        digestInputs.map (fun (path, rel, _) => (rel, path)) ++ #[("setup.json", mod.setupFile)] ++
        (mod.remoteOutputFiles usage).toArray.map (fun (rel, _, path) => (rel, path))
      imports := importFiles.map (·.2)
      sources := srcRels
      outputs := outs
      sysroot := head.sysroot
      cutoff := usage
      plain := plain && (mod.remoteOutputFiles usage).toArray.all fun (rel, _, _) => inputRootNameKind rel == .plain
    }
  let setupFiles := #[Json.mkObj [("rel", "setup.json"), ("contents", setupJson)]]
  let files := match inline? with
    | some source =>
      -- The client reads `path` only to find the module's root, from the entry with its name; it is not part of the
      -- action
      srcRels.foldl (init := setupFiles) fun files rel =>
        let entry : List (String × Json) := [("rel", toJson rel), ("contents", toJson source.text)] ++
          (if rel == clientRel then [("path", toJson presetup.srcFile.toString)] else [])
        files.push (Json.mkObj (if source.executable then entry ++ [("executable", (true : Json))] else entry))
    | none => setupFiles
  let fields : List (String × Json) := [
    ("argv", (toJson argv : Json)),
    -- The environment of a local compile (`compileLeanModule`): `LEAN_PATH` and the variables of `LAKE_LEAN_ENV`
    ("env", Json.mkObj <| ("LEAN_PATH", toJson head.leanPath) ::
      ((← getLakeEnv).leanEnv.toList.map fun (n, v) => (n, toJson v)) ++
      -- The test hooks that hold a compile, the usage recorders' test-only switches and the runtime's variables
      -- (`Module.buildLean`), as for a local compile
      ((← IO.getEnv "LAKE_TEST_HOLD_AFTER").toList.map fun v => ("LEAN_TEST_HOLD_AFTER", toJson v)) ++
      (((← usageTestEnv) ++ (← leanRuntimeEnv)).toList.map fun (n, v) => (n, toJson v))),
    ("workingDirectory", ""),
    ("inputDirs", Json.arr #[]),
    ("outputs", (toJson outs : Json)),
    ("platform", s.platformJson),
    ("timeoutSecs", (toJson s.cfg.timeoutSecs : Json)),
    ("mnemonic", "LeanModule"),
    ("target", mod.name.toString)]
  let mkParams (inputs files : Array Json) :=
    Json.mkObj (("inputs", Json.arr inputs) :: ("files", Json.arr files) :: fields)
  let params := mkParams inputsJson files
  if let some source := inline? then
    let roots? := if replaced then none else memoRoots? presetup
    let untrusted ← timedStep mod.name "req.untrustedBefore" <|
      untrustedBefore serviceArts (who := mod.name) (roots? := roots?)
    let srcByPath := mkParams (srcRels.map (remoteInputByPath · presetup.srcFile) ++ inputsJson) setupFiles
    source.state.set (.inline (some ({importArts := serviceArts, untrusted, roots?}, srcByPath)))
  return .ok (params, digestInputs.map fun (file, _, o) => (o.digest, file))

end

/-- The outputs of a module that a service action made (`Module.buildRemote`): their artifacts, the
service's record of them, the module's line, the trace of the module's inputs after the request promoted them
(`Module.retrace`), and the local hash of the module's inputs with the compile's read record (`ModulePreSetup.withReads`),
which its trace and its usage key record. -/
structure RemoteBuild where
  arts : ModuleOutputArtifacts
  record : RemoteExec.Record
  outcome : RemoteOutcome
  depTrace : BuildTrace
  localHash : Hash

instance : ToOutputJson RemoteBuild := ⟨(ToOutputJson.toOutputJson ·.arts)⟩

/--
The build action of `fetchRemote`: `run` the module's action, replay Lean's output and fail on a bad
exit, as a local compile does, then materialize the outputs and hash them, and compute the module's trace
again from its inputs after their promotion (`Module.finishRemoteArtifacts`). The request's imports and
plugins that have no service record are promoted first, and an input that the service lost is made
again or sent by path (`runRetryingLost`). An inline source that the service refuses as `INVALID` goes again by path
(`Module.retrySourceByPath`). A request that answers `UNAVAILABLE`, or a promotion whose request does,
leaves through `remoteUnavailable`. With the usage cutoff (`usage`), a run that the sandbox ended for its memory, time
or disk leaves no old usage record (`Module.discardFailedUsage`), and a compile that returned no `.usage` or
`.resolved` fails. The service's result counts once, when it is the
module's: before Lean's output fails the module (a compile that failed on the service was executed
there), once the outputs are here, or before `materialize` fails for another reason; not when the
fallback is about to compile the module instead, or the module sends its request again
(`retryWhileUnavailable`). Each step sets the line the module writes if it fails there (`outcome`).

The outputs, records and trace are published as one unit, as a local compile's are (`Module.buildLean`): once the run
returned, the action takes the module's publication lock (`Module.lockPublication`) into `lock`, which the caller
releases after `buildAction` has written the trace; the old trace goes first (on a successful run), then the old
outputs and records, and the new ones are written: a kill at any point leaves no trace that describes other outputs.
-/
def Module.buildRemote (mod : Module) (presetup : ModulePreSetup) (s : RemoteSession)
    (outcome : IO.Ref RemoteOutcome) (attempt : ServiceAttempt) (usage : Bool)
    (source? : Option InlineModuleSource) (setup? : Option ModuleSetup) (lock : IO.Ref (Option IO.FS.Handle)) :
    JobM RemoteBuild := do
  let pos ← getLogPos
  outcome.set (.error "request")
  -- The request stages handed files by path (`Module.withHandedUnchanged`)
  let changedBefore? ← presetup.handedChanged?
  let handed ← IO.mkRef ({} : ServiceHanded)
  let (runEpoch, r) ← match ← timedStep mod.name "run" <| runRetryingLost s
      (fun byPath => timedStep mod.name "request" <|
        mod.serviceRequest presetup s usage source? setup? byPath (handed? := some handed))
      (retryInvalid? := source?.map mod.retrySourceByPath) with
    | .ok r => pure r
    | .error e => e.leave s outcome attempt pos
  let result ← match r with
    | .ok r => pure r
    | .error e =>
      -- The service ran the compile and it failed there (contract C5.1): its terminal record is `compileFailed`
      if e.code == .oom || e.code == .timeout || e.code == .diskLimit then
        mod.noteDecisionProgress ({· with compiling := true})
        if usage then mod.discardFailedUsage
      leaveRunError s outcome attempt pos runEpoch mod.name.toString recordRemoteModule e
  let locMap := mod.remoteOutputFiles usage
  let found ← result.outputs.mapM fun o =>
    match locMap.find? (·.1 == o.rel) with
    | some (_, ext, path) => pure (ext, o.digest, path, o.executable)
    | none => do
      outcome.set ((RemoteOutcome.ofRun result #[]).asError "undeclared-output")
      error s!"the build service returned an unexpected output {o.rel} for {mod.name}"
  let run := RemoteOutcome.ofRun result (found.map fun (ext, d, _, _) => (ext, d))
  let inputs? ← inlineUsageInputs? source?
  -- whether the module had outputs from before in this tree, whose importers are then about to be decided
  let prior ← mod.oleanFile.pathExists
  lock.set (some (← mod.lockPublication))
  if result.exitCode == 0 then
    removeFileIfExists mod.traceFile
  mod.clearOutputArtifacts
  mod.clearOutputHashes
  -- A service record of an earlier compile never stands for this one's (`Module.serviceReads`)
  removeFileIfExists mod.serviceReadsFile
  -- Replay the compile's output and fail on a bad exit, as a local compile does.
  let out : IO.Process.Output := {
    exitCode := (if result.exitCode < 0 then 255 else result.exitCode.toNat).toUInt32
    stdout := result.stdout, stderr := result.stderr}
  try
    withLogErrorPos <| logLeanOutput out (FilePath.join "." (relPathFrom mod.pkg.dir presetup.srcFile))
  catch e =>
    recordRemoteModule result.cached
    outcome.set run
    -- The service's compile failed (or the service answered with the result of one that did, `result.cached`): its
    -- terminal record is `compileFailed`, as a local compile's is
    if result.exitCode != 0 then mod.noteDecisionProgress ({· with compiling := true})
    throw e
  -- From here on, a failure is the module's with the run's fields
  outcome.set (run.asError "materialize")
  if usage then
    if let some rel := mod.missingRemoteUsage? result then
      recordRemoteModule result.cached
      error s!"the build service did not return output {rel} for {mod.name}"
  timedStep mod.name "materialize" <|
  materializeOrLeave s outcome attempt pos mod.name.toString recordRemoteModule result.cached
    (eagerRemoteOutputs prior found)
  timedStep mod.name "materialize.records" <| mod.fetchRemoteRecords s prior found
  outcome.set (run.asError "source-changed")
  timedStep mod.name "checkSource" <| mod.checkSourceUnchanged presetup
  outcome.set (run.asError "materialize")
  -- The compile's read record in Lake's terms (`Module.serviceReads`): with only handed inputs read, a known record,
  -- which keys the module as a local compile's does; with a file of the input root that Lake did not hand (one the
  -- client staged), a record that is not known, whose key no other build computes: the next build in service mode
  -- sends the request again and the service's action digest decides, a tree outside service mode compiles the module,
  -- and the outputs get no Lake cache entry (`ModulePreSetup.readsKnown`, `ModuleOutputArtifacts.cacheIfKnown`)
  let reads ← mod.withHandedUnchanged presetup changedBefore? (← mod.serviceReads (← handed.get))
  reads.save mod.readsFile
  let presetup := presetup.withReads reads (← reads.trace?)
  let record := RemoteExec.Record.ofOutputs result.action (found.map fun (ext, d, _, x) => (ext, d, x))
  -- the log that `buildAction` saves in the trace: every entry from the request on
  let (arts, depTrace) ← timedStep mod.name "finish" <| mod.finishRemoteArtifacts presetup s record usage inputs?
    (do return (← getLog).takeFrom pos) prior
  return {arts := arts.cacheIfKnown reads, record, outcome := run, depTrace, localHash := presetup.localTrace.hash}

/--
Whether outputs go to the service, given the record of those that the caller would use and whether they come from an
archive or carry its mark (`SavedTrace.fromArchive`, `fetchFromCache?`): with a record never; else, when the build uses
the service, those, and with the usage cutoff (`usage`) on all others, whose setting is an input of the trace, so the
build's setting is the outputs'.
-/
def needServiceRecord (s : RemoteSession) (usage : Bool) (remote? : Option RemoteExec.Record) (fromArchive : Bool) :
    JobM Bool := do
  if remote?.isSome then return false
  if fromArchive || usage then buildUsesService s else pure false

/--
Fetch a module's outputs from the build service (contract C5.1): replay an up-to-date trace with no request, its
outputs taken as the cache restores them (`Module.keepOutputs?`) or once `atRest` found each the trace's bytes
(`Module.outputsAtRest`), else restore them from the local Lake cache with no request (`fromCache`). Outputs with no
service record go to the service
instead of a replay or a restore when `needServiceRecord` says so. Then, with the usage cutoff on and
`LAKE_USAGE_CUTOFF_KEEP` not off, the cutoff may keep a stale module whose saved trace has a service record and no
archive mark, or restore a usage-index entry with a record when the trace is missing, unreadable or stale
(`Module.skipOrBuild` with `requireRecord`); a trace without a record or with an archive mark gets only the
usage-index lookup. A keep writes the line `kept` with the kept outputs' record and counts in the usage-cutoff line
(`recordRemoteKept`). Otherwise `run` the action (`buildRemote`), write the trace and save the outputs to the local
Lake cache when the package writes it (`cacheRemoteOutputs`), both with the service's record and under the hash of
the module's inputs after the request promoted them; its `-o` entry takes that hash too (`serviceInputHashes`).
Untraced outputs (`ModuleOutputArtifacts.untraced`) get none of these: this build alone uses them, with their record
(`untracedServiceRecords`). Records the outputs stamp (`stamp`) after a replay, of the replayed trace's descriptions,
and after the service's run, of the descriptions of its outputs. Returns `none` when the fallback `local` applies
(`useService`, `retryWhileUnavailable`): the caller then fetches the module on this machine (`fetchLocal`) and sets
the module's line. Every other path sets the line (`line`).

A service compile's outputs carry its read record in Lake's terms (`Module.serviceReads`). With only handed inputs read,
they are traced and cached under the key of the module's inputs after the request promoted them, with that known
record; a tree that has no record of the module (it never built it) looks the key with an empty record up in the Lake
cache too, after its own: a hit is an exact replay of the same service action, whose key covers every input the action
was given. A compile that read a file of the input root that Lake did not hand it (one the client staged) has a record
that is not known: its key is one no other build computes, so the next build sends the request again, and its outputs
get no Lake cache entry, so no other tree restores them without the service deciding.
-/
def Module.fetchRemote (mod : Module) (presetup : ModulePreSetup) (s : RemoteSession) (line : ModuleLine)
    (savedTrace : SavedTrace)
    (fromCache : SavedTrace → (Option RemoteExec.Record → Bool → JobM Bool) → Option (ModulePreSetup × Hash) →
      JobM (Option ModuleOutputArtifacts))
    (stamp : ModuleOutputDescrs → JobM Unit)
    (atRest : SavedTrace → JobM (Option (Array (FilePath × FileObj)))) : JobM (Option ModuleOutputArtifacts) := do
  let fetchStart ← stepClock
  let depTrace ← getTrace
  let inputHash := depTrace.hash
  -- A replay or a restore that fails did not bring the outputs into the tree
  line.outcome.set (.error "materialize")
  let usage ← usageCutoffEnabled
  let cacheWith? ← if usage && (← mod.pkg.isArtifactCacheWritable) then
    some <$> mod.pkg.restoreAllArtifacts else pure none
  -- The outputs are checked before the saved log is replayed, so a module that is rebuilt because
  -- an output went missing does not print its messages twice.
  let outputsHere ← mod.checkArtifactsExist presetup.isModule presetup.postponeCompile
  let traced := match savedTrace with
    | .ok data => data.depHash == inputHash
    | _ => false
  let needRecord := needServiceRecord s usage
  let restore : JobM (Option ModuleOutputArtifacts) := do
    line.found.set none
    if let some arts ← timedStep mod.name "restore" <| fromCache savedTrace needRecord none then
      line.outcome.set ((← line.found.get).getD (.ofRecord "local-cache" none))
      return some arts
    -- With no record of the module here, the key of a service compile of its inputs that read only what the request
    -- handed it, which a Lake cache entry of another tree's service build has
    unless (← mod.readsFile.pathExists) do
      let handedOnly := presetup.withReads {} none
      let handedTrace ← mod.retrace handedOnly s
      line.found.set none
      if let some arts ← fromCache savedTrace needRecord (some (handedOnly, handedTrace.hash)) then
        setTrace handedTrace
        serviceInputHashes.atomically (m := BaseIO) (modify (·.insert mod.name handedTrace.hash))
        line.outcome.set ((← line.found.get).getD (.ofRecord "local-cache" none))
        return some arts
    return none
  let cacheFirst := cacheWith? == some false
  if cacheFirst then
    if let some arts ← restore then return some arts
  let toService ← do
    if !outputsHere || !traced then pure false else needRecord savedTrace.remote? savedTrace.fromArchive
  unless toService do
    if outputsHere && traced then
      let arts? ← if cacheFirst then
        mod.keepOutputs? presetup.isModule presetup.postponeCompile savedTrace.moduleOutputDescrs? cacheWith?
      else pure none
      -- Else replayed on their trusted hashes only while the outputs are the trace's at rest, as a local replay is
      -- (`atRest`, `Module.outputsAtRest`, which removes any that is not): the module is then restored or built
      let objs? ← if cacheFirst then pure none else atRest savedTrace
      if arts?.isSome || objs?.isSome then
        if ← savedTrace.replayCachedIfUpToDate inputHash then
          let remote? := savedTrace.remote?
          let arts ← match arts? with
            | some arts => do
              unless (← getNoBuild) || arts.cacheSkipped do
                (← getLakeCache).writeOutputs mod.pkg.cacheScope inputHash arts.descrs
                  (log := savedTrace.log) (remote? := remote?) (fromArchive := savedTrace.fromArchive)
              pure arts
            | none => do
              let arts ← mod.computeArtifacts presetup.isModule presetup.postponeCompile
              pure (arts.withObjs (objs?.getD #[]))
          if let some descrs := savedTrace.moduleOutputDescrs? then stamp descrs
          line.outcome.set (.ofRecord "local-cache" remote?)
          mod.noteTerminal "traceReuse" (keepArchive := true)
          return some arts
    unless cacheFirst do
      if let some arts ← restore then return some arts
  let compile (setup? : Option ModuleSetup) : JobM (Option ModuleOutputArtifacts) := do
    -- `buildAction` fails before any request under `--no-build`.
    let noBuild ← getNoBuild
    if noBuild then
      line.outcome.set (.error "no-build")
    else if !(← useService s line.outcome) then
      return none
    let source? ← if usage && !noBuild then timedStep mod.name "inlineSource" presetup.inlineSource? else pure none
    let localHash? := if usage then some presetup.localTrace.hash else none
    let prevAction ← if usage then JobState.action <$> getThe JobState else pure .unknown
    let some b ← retryWhileUnavailable s line.outcome fun attempt => do
        -- The publication lock that `Module.buildRemote` takes, held until `buildAction` has written the trace
        let lock ← IO.mkRef (none : Option IO.FS.Handle)
        try
          timedStep mod.name "buildAction" <|
          buildAction depTrace mod.traceFile (mod.buildRemote presetup s line.outcome attempt usage source? setup? lock)
            (localHash? := localHash?) (remote? := (some ·.record)) (finalTrace := (·.depTrace))
            (finalLocalHash := fun b => localHash?.map fun _ => b.localHash)
            (saveTrace := fun b => !b.arts.untraced)
        finally
          if let some h ← lock.swap none then discard <| h.unlock.toBaseIO
      | do
        -- Do not let the abandoned service attempt mask a replay in the fallback.
        if usage then modify fun st => {st with action := prevAction}
        return none
    line.outcome.set b.outcome
    mod.noteTerminal "serviceHit"
    if b.arts.untraced then
      untracedServiceRecords.atomically (m := BaseIO) (modify (·.insert mod.name b.record))
      return some b.arts
    serviceInputHashes.atomically (m := BaseIO) (modify (·.insert mod.name b.depTrace.hash))
    let arts ← timedStep mod.name "cacheRemote" <| mod.cacheRemoteOutputs presetup b.depTrace.hash b.arts b.record usage
    timedStep mod.name "stamp" <| stamp b.arts.descrs
    noteStepSince mod.name "fetchRemote" fetchStart
    return some arts
  unless usage && !traced && (← getLakeEnv).usageCutoffKeep do return ← compile none
  if s.cfg.fallback == .compileLocally && !(← getNoBuild) then
    match ← remoteDecision? with
    | some (.unreachable _) | some (.toolchainMismatch _) => return none
    | _ => pure ()
  let decisionTrace : SavedTrace := match savedTrace with
    | .ok data => if data.remote?.isSome && !data.fromArchive then savedTrace else .missing
    | _ => savedTrace
  match ← mod.skipOrBuild presetup decisionTrace depTrace cacheWith?
      (fun decided? _ => compile (decided?.map (·.2))) (requireRecord := true) (line? := some line) with
  | .continued result => return result
  | .kept arts remote? =>
    unless (← getNoBuild) do
      if let some restore := cacheWith? then
        mod.writeServiceOutputs presetup inputHash {arts with ltar? := none} restore
          (← readTraceFile mod.traceFile).log remote?
    line.outcome.set (.ofRecord "kept" remote?)
    recordRemoteKept
    return some arts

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
    usepack? := ← descrs.usepack?.mapM (art · mod.usepackFile)
    usage? := ← descrs.usage?.mapM (art · mod.usageFile)
    resolved? := ← descrs.resolved?.mapM (art · mod.resolvedFile)
    usekey? := ← descrs.usekey?.mapM (art · mod.usekeyFile)
    reads? := ← descrs.reads?.mapM (art · mod.readsFile)
  }

/--
Whether `descrs` describes the outputs that `Module.computeArtifacts` (for `isModule` and `skipIR`)
reads from the build directory, with their `.hash` files, and no usage-cutoff record. The trace's own
archive is not one of those outputs.
-/
def ModuleOutputDescrs.isComputed (descrs : ModuleOutputDescrs) (isModule skipIR : Bool) : Bool :=
  descrs.isModule == isModule &&
  descrs.oleanServer?.isSome == isModule && descrs.oleanPrivate?.isSome == isModule &&
  descrs.irSig?.isSome == (isModule && !skipIR) && descrs.ir?.isSome == (isModule && !skipIR) &&
  descrs.c?.isSome == !(isModule && skipIR) && descrs.bc?.isSome == Lean.Internal.hasLLVMBackend () &&
  descrs.usepack?.isNone && descrs.usage?.isNone && descrs.resolved?.isNone && descrs.usekey?.isNone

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
        -- compiles, or is fetched again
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
  let reject (descr : ArtifactDescr) (path : FilePath) : JobM Unit := do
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
      -- The job writes the module's outputs and records: the rest of the build reads them again (`dropUsageMemo`)
      match ← withUsageMemoDropped mod.name (fetchCore presetup sawDone line?) with
      | .done arts =>
        if let some mt := moduleTimes? then
          -- Only a compile (a `.build` action) records its time: a skip and a cache restore record nothing.
          let ms := (← getThe JobState).buildTime - before
          if (← compiled) && ms > 0 then
            let imports := presetup.directImports.filterMap (·.module?.map (·.name))
            mt.record {name := mod.name, ms, imports}
        return .done (← adjustMTime arts mod.traceFile)
      | .wait wait => return .wait wait
  let job ← mod.writeDecisionTerminal job
  if let some line := line?.filter (·.log?.isSome) then mod.writeUnwrittenLine line job else return job
where
  /- Restores the module's outputs from the Lake cache, unless `needRecord` (`Module.fetchRemote`'s rule) answers
  `true` for the hit's service record and whether it is an archive or has the mark (`CacheHit.fromArchive`; an archive
  hit has no record): then it restores nothing, so that the caller builds the module. The trace of a restored entry,
  and the entry of an unpacked archive, keep the mark of the entry or of the unpacked trace (`Module.unpackLtar`). -/
  fetchFromCache? presetup savedTrace restoreAll (line? : Option ModuleLine) (inputHash? : Option Hash := none)
      (remoteRead := true) (needRecord : Option RemoteExec.Record → Bool → JobM Bool := fun _ _ => pure false) :
      JobM ModuleFetchState := do
    let inputHash := inputHash?.getD (← getTrace).hash
    -- An entry's key covers every input of its compile, so a hit is an exact replay. Outside service mode (`line?`
    -- none), a module whose read record is not known restores nothing: such a record is lost, or the record of a
    -- service compile that read files the client staged, which no tree receives without the service deciding. In
    -- service mode the hit is the same service action (`Module.fetchRemote`).
    unless presetup.readsKnown || line?.isSome do return .incomplete savedTrace none
    -- An archive of this input that this process could not unpack is not tried again.
    if (← rejectedArchives.atomically (return (← get).contains (mod.archiveKey inputHash)) : Bool) then
      return .incomplete savedTrace none
    let some (hit : CacheHit ModuleOutputs) ←
      getArtifacts? inputHash savedTrace mod.pkg mod.name.toString (some presetup.srcHash) remoteRead
      | return .incomplete savedTrace none
    let archive := hit.arts matches .ltar ..
    if (← needRecord (if archive then none else hit.remote?) (archive || hit.fromArchive)) then
      return .incomplete savedTrace none
    -- Under the publication lock, as a compile publishes: no other build's outputs or trace mix with these
    mod.withPublicationLock do
    match hit.arts with
    | .ltar ltar records =>
      updateAction .unpack
      -- The archive's outputs, and its trace, replace the module's: the `.hash` files of the old
      -- outputs go too, or they would describe the new ones (`fetchFileHash` trusts them)
      mod.clearOutputArtifacts
      mod.clearOutputHashes
      removeFileIfExists mod.traceFile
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
      if let .error log ← mod.tryUnpackLtar ltar.path inputHash then
        mod.rejectArchive inputHash ltar.path witness? log
        discard <| (removeFileIfExists (witness?.getD "")).toBaseIO
        return .incomplete .missing none
      discard <| (removeFileIfExists (witness?.getD "")).toBaseIO
      if inputHash?.isNone then mod.noteTerminal "archiveUnpack"
      -- An archive of `lake build -o` ships no usage-cutoff records, so the entry's go to the build directory, from
      -- which the entry below is rewritten. (An archive that `lake cache push` packed holds them itself, its pack or,
      -- before packs, its three files, and its entry names none.)
      if let some art := records.usepack? then discard <| restoreArtifact mod.usepackFile art (writeHash := false)
      if let some art := records.usage? then discard <| restoreArtifact mod.usageFile art
      if let some art := records.resolved? then discard <| restoreArtifact mod.resolvedFile art
      if let some art := records.usekey? then discard <| restoreArtifact mod.usekeyFile art
      -- The `.usekey` of a compile records its input hash. A pushed archive whose key records another
      -- input carries some other compile's records: the module then keeps no key, so nothing keeps it
      -- or names that compile from it (`queueKeptAlias`). Only a build with usage cutoff reads keys
      if (← usageCutoffEnabled) && records.usepack?.isNone && records.usage?.isNone && records.resolved?.isNone &&
          records.usekey?.isNone then
        if let some recorded ← usekeyInputHash? mod.usekeyFile then
          if recorded != inputHash then
            logVerbose s!"{← UsagePack.sidecarFile mod.usekeyFile}: records input {recorded}, not {inputHash}; \
              dropping it"
            for file in #[mod.usepackFile, mod.usageFile, mod.resolvedFile, mod.usekeyFile,
                mod.usekeyViewsRecordFile] do
              removeFileIfExists file
      -- Note: This branch implies that only the ltar output is (validly) cached.
      -- Thus, we use only the new trace unpacked from the ltar to resolve further artifacts.
      let savedTrace ← readTraceFile mod.traceFile
      -- The unpacked outputs are the module's, whether they restore here or the caller replays the
      -- unpacked trace; an archive keeps no service record
      ModuleLine.noteFound line? none hit.fromRemoteCache
      let arts? ← getArtifactsUsingTrace? inputHash savedTrace mod.pkg
      if let some (arts : ModuleOutputArtifacts) := arts? then
        -- The archive's trace holds the log of the module's build
        savedTrace.log.replay
        -- On initial unpack from cache ensure all artifacts uniformly
        -- end up in the build directory and, if writable, the cache
        let arts ← mod.restoreAllArtifacts {arts with ltar? := some ltar}
        if (← mod.pkg.isArtifactCacheWritable) then
          let arts ← mod.cacheOutputArtifacts presetup.isModule restoreAll presetup.postponeCompile
          -- Note: Cache service metadata is not preserved on an output update because it would
          -- result in downloading module outputs that are not available on the remote.
          unless arts.cacheSkipped do
            (← getLakeCache).writeOutputs mod.pkg.cacheScope inputHash arts.descrs
              (log := savedTrace.log) (overwrite := true) (fromArchive := savedTrace.fromArchive)
          mod.indexUsage presetup arts restoreAll savedTrace.log
          return .complete arts
        else
          return .complete arts
      else
        let ltar ← if restoreAll then restoreArtifact mod.ltarFile ltar else pure ltar
        return .incomplete savedTrace (some ltar)
    | .arts arts =>
      unless (← savedTrace.replayCachedIfUpToDate inputHash) do
        mod.clearOutputArtifacts
        -- The usage-cutoff records stay out of the trace, which the archives of `lake build -o` include, so that
        -- such an archive holds only outputs: a `.usekey` records the input hash of its compile.
        -- The local hash is this build's only for this build's own input.
        writeFetchTrace mod.traceFile inputHash
          (toJson arts.descrs.withoutRecords) hit.log
          (if inputHash?.isNone then some presetup.localTrace.hash else none) (remote? := hit.remote?)
          (fromArchive := hit.fromArchive)
      ModuleLine.noteFound line? hit.remote? hit.fromRemoteCache
      if inputHash?.isNone then mod.noteTerminal "inputHashRestore"
      let arts ←
        if restoreAll then
          mod.restoreAllArtifacts arts
        else
          mod.restoreNeededArtifacts arts
      -- Reuse a previously packed ltar if one exists and still is the one packed
      if arts.ltar?.isNone then
        if let some ltar ← mod.verifiedLocalLtar? then
          return .complete {arts with ltar? := some ltar}
      return .complete arts
  /-
  A tree with no previous build of a module that usage cutoff can apply to takes, as its previous
  build, the compile whose outputs a writer of the shared remote cache kept for this input, if the
  remote cache has the alias of the input (`readRemoteAlias?`): it restores that compile, under
  that compile's own input hash, as a restore from the cache does. The cutoff's same-tree decision
  (`Module.skipOrBuild`) then checks it against the module's current imports, so the alias vouches
  for nothing. Not with `--old`, which would take the restored files as up to date by their
  modification times, and not unless the build restores artifacts, which the check needs in the
  build directory (as the usage index needs, `Module.skipOrBuild`). Returns the saved trace and
  archive to go on with, and, if the compile is now the module's previous build, its input hash.
  -/
  aliasedPrevious? (presetup : ModulePreSetup) (savedTrace : SavedTrace) (ltar? : Option Artifact)
      (restore : Bool) (depTrace : BuildTrace) :
      JobM (SavedTrace × Option Artifact × Option Hash) := do
    let skip := return (savedTrace, ltar?, none)
    if (← getLakeEnv).remoteCache?.isNone || (← getNoBuild) || (← getIsOldMode) || !restore then
      return ← skip
    unless (← mod.usageIndexApplies) do return ← skip
    unless (← getLakeEnv).usageCutoffKeep do return ← skip
    if savedTrace matches .ok _ then
      if (← mod.checkArtifactsExist presetup.isModule presetup.postponeCompile) then return ← skip
    let some compiledFor ← readRemoteAlias? depTrace.hash mod.pkg mod.name.toString presetup.srcHash
      | skip
    -- The read gave this job's worker up, in which another job's failure can have ended the build
    cancelIfBuildCanceled
    if compiledFor == depTrace.hash then return ← skip
    -- A restore of an archive that leaves its outputs in the build directory with the trace it
    -- unpacked ends `incomplete`, as a restore by input hash does before its replay: either way the
    -- build directory now holds the compile, if its trace names it. A restore replays the
    -- compile's log, the log of another input: only the decision that keeps it replays that log
    let logPos ← getLogPos
    -- The candidate is not the module's outputs yet, so the restore notes nothing for its line
    discard <| fetchFromCache? presetup savedTrace restore none (inputHash? := some compiledFor)
    for entry in (← takeLogFrom logPos).entries do
      if entry.level == .trace then logEntry entry
    -- The candidate is the named compile of this module only if its `.usekey` says so: a local
    -- mapping of `compiledFor` is read without the remote mapping's module and source checks
    let candidate ← readTraceFile mod.traceFile
    if let .ok data := candidate then
      if candidate.moduleOutputDescrs?.isSome && data.depHash == compiledFor &&
          (← mod.checkArtifactsExist presetup.isModule presetup.postponeCompile) &&
          (← usekeyIdentity? mod.usekeyFile) == some (presetup.localTrace.hash, some compiledFor) then
        return (candidate, none, some compiledFor)
    logVerbose s!"remote cache alias: input {depTrace.hash} names input {compiledFor}, \
      which could not be restored"
    -- Whatever the restore left is not this module's previous build
    mod.clearOutputArtifacts
    mod.clearOutputHashes
    removeFileIfExists mod.traceFile
    removeFileIfExists mod.ltarFile
    clearFileHash mod.ltarFile
    return (.missing, none, none)
  /-
  Queues the alias of the module's outputs `arts`, which this build kept for the input `inputHash`
  without compiling them (a usage skip or a restore from the usage index): the input hash of the
  compile that made them, which their `.usekey` records (`usekeyInputHash?`).
  -/
  queueKeptAlias (presetup : ModulePreSetup) (arts : ModuleOutputArtifacts) (inputHash : Hash) : JobM Unit := do
    unless (← getLakeEnv).remoteCacheAliases do return
    unless (← mod.usageIndexApplies) do return
    let some usekey := arts.usekeyPath? | return
    let some compiledFor ← usekeyInputHash? usekey | return
    if compiledFor == inputHash then return
    queueRemoteAlias mod.pkg inputHash mod.name.toString presetup.srcHash compiledFor
  fromLocalCache (presetup : ModulePreSetup) (line : ModuleLine) (savedTrace : SavedTrace)
      (needRecord : Option RemoteExec.Record → Bool → JobM Bool)
      (other? : Option (ModulePreSetup × Hash) := none) : JobM (Option ModuleOutputArtifacts) := do
    -- `other?`: the pre-setup and input hash of the key of a service compile (`Module.fetchRemote`)
    let (presetup, inputHash?) := match other? with
      | some (p, h) => (p, some h)
      | none => (presetup, none)
    let restore? : Option Bool ←
      if (← mod.pkg.isArtifactCacheWritable) then some <$> mod.pkg.restoreAllArtifacts
      else if (← mod.pkg.isArtifactCacheReadable) then pure (some true)
      else pure none
    let some restore := restore? | return none
    match ← fetchFromCache? presetup savedTrace restore (some line) (remoteRead := false)
        (needRecord := needRecord) (inputHash? := inputHash?) with
    | .complete arts => return some arts
    | .incomplete savedTrace (some ltar) =>
      -- An archive can contain every output without separate cache entries. Its trace and bytes
      -- must still verify before those unpacked outputs can be reused.
      let .ok data := savedTrace | return none
      let inputHash := inputHash?.getD (← getTrace).hash
      unless data.depHash == inputHash do return none
      let writable ← mod.pkg.isArtifactCacheWritable
      let cacheWith? := if writable then some restore else none
      let some arts ← mod.keepOutputs? presetup.isModule presetup.postponeCompile
          savedTrace.moduleOutputDescrs? cacheWith?
        | return none
      line.outcome.set (.error "source-changed")
      mod.checkSourceUnchanged presetup
      line.outcome.set (.error "materialize")
      data.log.replay
      let arts := {arts with ltar? := some ltar}
      if writable then
        unless arts.cacheSkipped do
          (← getLakeCache).writeOutputs mod.pkg.cacheScope inputHash arts.descrs (log := data.log)
            (fromArchive := data.fromArchive)
        mod.indexUsage presetup arts restore data.log
      return some arts
    | .incomplete _ none => return none
  /- In service mode (`line?`), fetches through the service, and writes the job's line when the job is
  done or fails here; a run that waits for a claim writes none. -/
  fetchCore (presetup : ModulePreSetup) (sawDone : Bool) (line? : Option ModuleLine) :
      JobM (ClaimLoop ModuleOutputArtifacts) := do
    let some line := line? | fetchLocal presetup sawDone none
    let some s ← remoteSession? | fetchLocal presetup sawDone none
    modifyTrace s.mixTimeout
    withRemoteLine mod.name.toString (line.write mod) line.outcome (fetchService presetup sawDone s line)
      (done := (· matches .done _))
  fetchService (presetup : ModulePreSetup) (sawDone : Bool) (s : RemoteSession) (line : ModuleLine) :
      JobM (ClaimLoop ModuleOutputArtifacts) := do
    line.outcome.set (.error "setup")
    let savedTrace ← readTraceFile mod.traceFile
    let stamps ← usesOutputsStamp
    if stamps then
      -- A replay that fails did not bring the outputs into the tree
      line.outcome.set (.error "materialize")
      if let some arts ← stampedOutputs? presetup s savedTrace then
        line.outcome.set (.ofRecord "stamp" savedTrace.remote?)
        mod.noteTerminal "traceReuse" (keepArchive := true)
        return .done arts
    if let some arts ← mod.fetchRemote presetup s line savedTrace
        (fun t needRecord other? => fromLocalCache presetup line t needRecord other?)
        (fun descrs => do if stamps then mod.stampOutputDescrs descrs (hashFiles := true)) mod.outputsAtRest then
      return .done arts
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
    return (← mod.pkg.isArtifactCacheWritable) && (← mod.pkg.restoreAllArtifacts)
  /- The outputs-stamp check of `fetchLocal` (`Module.unchangedOutputs?`) in service mode, before
  `Module.fetchRemote`, for outputs that its replay would take as they are (the outputs that
  `Module.computeArtifacts` gives, with the `.hash` files it reads) and that `needServiceRecord` sends
  to no service. -/
  stampedOutputs? (presetup : ModulePreSetup) (s : RemoteSession) (savedTrace : SavedTrace) :
      JobM (Option ModuleOutputArtifacts) := do
    let some descrs := savedTrace.moduleOutputDescrs? | return none
    unless descrs.isComputed presetup.isModule presetup.postponeCompile do return none
    let admit : JobM Bool := do
      return !(← needServiceRecord s (← usageCutoffEnabled) savedTrace.remote? savedTrace.fromArchive)
    mod.unchangedOutputs? savedTrace (← getTrace).hash (hashFiles := true) (admit := admit)
  fetchLocal (presetup : ModulePreSetup) (sawDone : Bool) (line? : Option ModuleLine) :
      JobM (ClaimLoop ModuleOutputArtifacts) := do
    -- Whether this call compiles the module (not an earlier action of the job it continues)
    let compiledHere ← trackBuilds
    let depTrace ← getTrace
    have : GetMTime Module := ⟨(·.getMTime presetup.isModule presetup.postponeCompile)⟩
    have : CheckExists Module := ⟨(·.checkExists presetup.isModule presetup.postponeCompile)⟩
    let savedTrace ← readTraceFile mod.traceFile
    if (← mod.pkg.isArtifactCacheWritable) then
      let restore ← mod.pkg.restoreAllArtifacts
      if restore then
        if let some arts ← mod.unchangedOutputs? savedTrace depTrace.hash then
          ModuleLine.noteReplay line? savedTrace.remote?
          mod.noteTerminal "traceReuse" (keepArchive := true)
          return .done arts
      match (← fetchFromCache? presetup savedTrace restore line?) with
      | .complete arts =>
        if restore then mod.stampOutputs savedTrace depTrace.hash
        return .done arts
      | .incomplete savedTrace ltar? =>
        let (savedTrace, ltar?, alias?) ← aliasedPrevious? presetup savedTrace ltar? restore depTrace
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
            if let some lock ← held.swap none then lock.release
        -- Maps the input to the cached outputs `arts`; `skippedOrBuilt` if a usage skip or build gave them
        let cacheOutputs (arts : ModuleOutputArtifacts) (ltar? : Option Artifact)
            (claim? : Option HeldClaim) (skippedOrBuilt : Bool) :
            JobM (ClaimLoop ModuleOutputArtifacts) := do
          let arts := {arts with ltar? := arts.ltar? <|> ltar?}
          -- The trace holds the log of the action that produced the outputs (their replay, restore
          -- by input hash or from the usage index, unpack or build), and their archive mark
          let current ← readTraceFile mod.traceFile
          let log := current.log
          let currentRemote? := if (← usageCutoffEnabled) then current.remote? else none
          -- Queued before the local mapping is written: a build that finds the mapping never
          -- compiles (or queues) this input. After a crash between the two, the next build
          -- restores the outputs through the trace without queueing them, so they stay queued once.
          -- A queue line or a mapping would name artifacts that the cache does not hold. The supersede
          -- rule (`Cache.writeOutputsCore`) keeps accepted outputs until a source compile replaces them.
          -- Outputs of a compile whose read record is not the one the key covers (`Module.buildLean`) get no mapping,
          -- no queue line and no index entry: the key does not describe them
          -- A compile with no key gets no cache entry
          let keyed := (← ModuleReads.load mod.readsFile (fresh := false)).known
          unless arts.cacheSkipped || !keyed do
            if (← compiledHere) then
              -- `lake cache push` packs the per-file outputs into the archive it uploads
              queueCompiledOutputs claim? mod.pkg depTrace.hash mod.name.toString
                (some presetup.srcHash) (toJson {arts.descrs with ltar? := none}) log
            else if skippedOrBuilt && alias?.isNone then
              queueKeptAlias presetup arts depTrace.hash
            (← getLakeCache).writeOutputs mod.pkg.cacheScope depTrace.hash arts.descrs (log := log)
              (remote? := currentRemote?) (fromArchive := current.fromArchive)
          if keyed then mod.indexUsage presetup arts restore log (remote? := currentRemote?)
          return .done arts
        let uncacheable (ltar? : Option Artifact) : JobM (ClaimLoop ModuleOutputArtifacts) := do
          let arts ← mod.computeArtifacts presetup.isModule presetup.postponeCompile
          return .done {arts with ltar? := arts.ltar? <|> ltar?}
        if !status.isUpToDate then
          -- Before it compiles, a build that writes the shared remote cache claims the input.
          -- While another build holds the claim, the job waits, then fetches again. `withLock`
          -- releases the input lock before the wait: the run after it takes the lock again.
          withLock fun savedTrace ltar? => do
            match ← claimInput mod.pkg depTrace.hash sawDone with
            | .wait wait => return .wait wait
            | .compile claim? =>
              withClaim claim? do
                -- The outputs of a usage skip or build, already in the cache.
                let arts ← skipOrBuildLocal presetup savedTrace depTrace (some restore) line?
                if let some compiledFor := alias? then
                  -- The outputs are the alias's compile only if no other decision gave them: not a compile,
                  -- and not another compile from the usage index (each compile's `.usekey` records its own
                  -- input hash)
                  let usekeyInput? ← match arts.usekeyPath? with
                    | some usekey => usekeyInputHash? usekey
                    | none => pure none
                  if !(← compiledHere) && usekeyInput? == some compiledFor then
                    logVerbose s!"remote cache alias: restored the compile of input {compiledFor} \
                      for input {depTrace.hash}"
                  else
                    logVerbose s!"remote cache alias: the compile of input {compiledFor} does not pass \
                      for input {depTrace.hash}"
                cacheOutputs arts ltar? claim? true
        else
          -- Whether the build directory holds the outputs the saved trace describes
          let exist ← mod.checkArtifactsExist presetup.isModule presetup.postponeCompile
          if exist then
            ModuleLine.noteReplay line? savedTrace.remote?
            mod.noteTerminal "traceReuse" (keepArchive := true)
            let kept? ← withClaim none do
              unless status.isCacheable do return some (← uncacheable ltar?)
              let some arts ← mod.keepOutputs? presetup.isModule presetup.postponeCompile
                  savedTrace.moduleOutputDescrs? (cacheWith? := some restore)
                | return none
              some <$> cacheOutputs arts ltar? none false
            if let some r := kept? then return r
          -- The unpack or rebuild and the caching count as a running compile (`withClaim`); the
          -- wait for the input lock does not
          withLock fun _ ltar? => withClaim none do
            -- Restoring from the archive stamps the trace with the current input hash, so only
            -- missing outputs after a verified hash match are restored
            if !exist && status == .hashUpToDate then
              unless (← unpackLocalLtar depTrace.hash) do
                discard <| mod.buildLean presetup
            else
              -- Rebuilds outputs that exist, which `keepOutputs?` rejected, and missing ones after
              -- an mtime-only match, which leaves the hash unconfirmed
              discard <| mod.buildLean presetup
            if status.isCacheable then
              cacheOutputs (← mod.cacheCompiledArtifacts presetup restore) ltar? none false
            else
              uncacheable ltar?
    else .done <$> do
      let status ← savedTrace.replayIfUpToDate' (oldTrace := presetup.srcMTime) mod depTrace
      if status.isUpToDate then
        if (← mod.checkArtifactsExist presetup.isModule presetup.postponeCompile) then
          -- Replayed on its trusted hashes only while its outputs are the trace's (else they are removed)
          if let some objs ← mod.outputsAtRest savedTrace then
            ModuleLine.noteReplay line? savedTrace.remote?
            mod.noteTerminal "traceReuse" (keepArchive := true)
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
        if (← mod.pkg.isArtifactCacheReadable) then
          match (← fetchFromCache? presetup savedTrace true line?) with
          | .complete arts =>
              return arts
          | .incomplete savedTrace ltar? =>
            if (← savedTrace.replayIfUpToDate (oldTrace := presetup.srcMTime) mod depTrace) then
              if let some objs ← mod.outputsAtRest savedTrace then
                ModuleLine.noteReplay line? savedTrace.remote?
                mod.noteTerminal "traceReuse" (keepArchive := true)
                let arts ← mod.computeArtifacts presetup.isModule presetup.postponeCompile
                return {arts.withObjs objs with ltar? := arts.ltar? <|> ltar?}
            skipOrBuildLocal presetup savedTrace depTrace none line?
        else
          skipOrBuildLocal presetup savedTrace depTrace none line?
  /-
  The usage cutoff's decision for a module that this machine builds (`Module.skipOrBuild`), with the compile it falls
  back to: `Module.buildLean` with the verdict's setup and what the decision read, and with `cacheWith?` the outputs
  saved to the cache. A keep notes `kept` with the kept outputs' record on the module's line (`ModuleLine.noteKept`).
  -/
  skipOrBuildLocal (presetup : ModulePreSetup) (savedTrace : SavedTrace) (depTrace : BuildTrace)
      (cacheWith? : Option Bool) (line? : Option ModuleLine) : JobM ModuleOutputArtifacts := do
    let compile decided? hashes? : JobM ModuleOutputArtifacts := do
      let arts ← mod.buildLean presetup (decided?.map (·.2)) hashes?
      match cacheWith? with
      | some useLocalFile => mod.cacheCompiledArtifacts presetup useLocalFile
      | none => return arts
    match ← mod.skipOrBuild presetup savedTrace depTrace cacheWith? compile with
    | .continued arts => return arts
    | .kept arts remote? =>
      ModuleLine.noteKept line? remote?
      return arts
  -- Unpacks the module's own `.ltar` (stamped with `inputHash`) into the build directory and
  -- returns whether it did. The archive carries its own trace, which vouches only for the archive,
  -- so it must still have the hash recorded when it was packed; if it does not, or none is
  -- recorded, it is removed instead (the caller then rebuilds). The old trace and outputs (but not
  -- the archive) are removed first: leantar skips members that already exist when the trace's
  -- input hash matches, and an unpack that is killed must not leave outputs that are not the
  -- archive's next to its trace. The usage-cutoff sidecars stay, because only an archive that
  -- `lake cache push` packed holds them: a killed unpack can leave old ones, which then do not bind
  -- the unpacked `.olean` (`.usekey`), so the cutoff compiles the module. If the unpack fails, the
  -- module's outputs, their `.hash` files and its trace are removed, so that a retry cannot replay
  -- a partial result.
  unpackLocalLtar (inputHash : Hash) : JobM Bool := do
    -- No archive (as when the outputs check removed an output that the trace still describes): the module compiles
    unless (← mod.ltarFile.pathExists) do return false
    let expected? ← Hash.load? (mod.ltarFile.toString ++ ".hash")
    unless expected? == some (← computeFileHash mod.ltarFile) do
      logWarning s!"{mod.ltarFile}: does not match the hash recorded when it was packed; rebuilding"
      removeFileIfExists mod.ltarFile
      clearFileHash mod.ltarFile
      return false
    removeFileIfExists mod.traceFile
    for file in #[mod.oleanFile, mod.oleanServerFile, mod.oleanPrivateFile, mod.ileanFile,
        mod.irSigFile, mod.irFile, mod.cFile, mod.bcFile] do
      removeFileIfExists file
      clearFileHash file
    try mod.unpackLtar mod.ltarFile inputHash catch e =>
      mod.clearOutputArtifacts
      mod.clearOutputHashes
      removeFileIfExists mod.traceFile
      throw e
    mod.noteTerminal "archiveUnpack"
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
Otherwise, `leanir` runs once elaboration (`elabArts`) has produced the `.olean`.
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
    let upToDate ← buildUnlessUpToDate? (oldTrace := presetup.srcMTime) mod.irFile depTrace mod.irTraceFile do
      createParentDirs mod.irSetupFile
      -- `leanir` imports at the `.exported` level whatever the options (`LeanIR`)
      let irSetup ← mkModuleSetup mod presetup .leanir (atServer := false)
      UsagePlan.writeSetupFile irSetup mod.irSetupFile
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
  outputs computes them afresh.
  -/
  trackOutputsIfEnabled (jobHash : Hash) arts : JobM ModuleOutputArtifacts := do
    if arts.untraced || arts.cacheSkipped then return arts
    if let some ref ← Internal.getOutputsRef? mod.pkg then
      unless (← ModuleReads.load mod.readsFile (fresh := false)).known do return arts
      let inputHash := (← serviceInputHashes.atomically (m := BaseIO) (return (← get).find? mod.name)).getD
        jobHash
      let (arts, ltar) ← id do
        if let some ltar := arts.ltar? then pure (arts, ltar) else
        let ltar ← mod.packLtar arts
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
def Module.serviceC? (mod : Module) (s : RemoteSession) : JobM (Except PromotionError (Option Artifact)) :=
  return (← mod.serviceFor s).map (·.promoted?.bind (·.c?))

/--
Recursively build the module's object file from its C file produced by `lean`
with `-DLEAN_EXPORTING` set, which exports Lean symbols defined within the C files.
In service mode, `buildModuleO` builds it (`CCompile`).
-/
def Module.recBuildLeanCToOExport (self : Module) : FetchM (Job FilePath) := do
  let suffix := if (← getIsVerbose) then " (with exports)" else ""
  withRegisterJob s!"{self.name}:c.o{suffix}" <| withCurrPackage self.pkg do
  -- TODO: add option to pass a target triplet for cross compilation
  let leancArgs := self.leancArgs ++ #["-DLEAN_EXPORTING"]
  let leanIncludeDir? ← self.pkg.getLeanIncludeDir?
  buildModuleO self "c.o.export" self.coExportFile (← self.c.fetch) self.weakLeancArgs leancArgs
    leanIncludeDir? (srcName? := self.cFile) (promote := self.serviceC?)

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
  -- TODO: add option to pass a target triplet for cross compilation
  let leanIncludeDir? ← self.pkg.getLeanIncludeDir?
  buildModuleO self "c.o.noexport" self.coNoExportFile (← self.c.fetch) self.weakLeancArgs
    self.leancArgs leanIncludeDir? (srcName? := self.cFile) (promote := self.serviceC?)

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
  -- TODO: add option to pass a target triplet for cross compilation
  buildLeanO self.bcoFile (← self.bc.fetch) self.weakLeancArgs self.leancArgs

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
  buildNativeSharedLib .linkShared s!"{mod.name}:dynlib" (remoteBuildPath mod.pkg mod.dynlibFile)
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
    let level := UsagePlan.importerLevel header.isModule
    let transImpArts ← fetchTransImportArts mod.name directImports level .server
    let s : UsagePlan.StaticSetup := {name := mod.name, level, package? := mod.pkg.id?, options := mod.serverOptions}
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
    let level := UsagePlan.importerLevel header.isModule
    let transImpArts ← fetchTransImportArts .anonymous imports level .server
    let s : UsagePlan.StaticSetup := {name := `_unknown, level, package? := none, options := leanOpts}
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
      mkSpawnArgs path (← mkModuleSetup mod presetup .server) mod.leanArgs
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
