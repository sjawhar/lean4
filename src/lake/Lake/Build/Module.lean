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
import Lake.Build.UsageCutoff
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
import Init.Data.Iterators.Consumers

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

/-- A source's identity as its stamp (`Module.sourceStampFile`) records it. -/
def sourceStampIdentity (m : IO.FS.Metadata) : String :=
  s!"{m.device} {m.inode} {m.byteSize} {m.modified.sec} {m.modified.nsec} \
    {m.statusChanged.sec} {m.statusChanged.nsec}"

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
def Module.fetchSourceInfo (mod : Module) (mdata : IO.FS.Metadata) (start : ClockReading) :
    JobM (Hash × ModuleHeader) := do
  let ident := sourceStampIdentity mdata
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

builtin_initialize inputSourceIdentities : Std.Mutex (Std.HashMap (FilePath × Hash) String) ←
  Std.Mutex.new {}

/-- Parse the header of a Lean file from its source. -/
def Module.recFetchInput (mod : Module) : FetchM (Job ModuleInput) := Job.async do
  let path := mod.leanFile
  -- The metadata, then the contents: a stamp never pairs an identity with older contents, and
  -- `buildLean` compares the modification time after `lean` exits
  let start ← ClockReading.now
  let mdata ← path.metadata
  let (hash, header) ← mod.fetchSourceInfo mdata start
  let identity := sourceStampIdentity mdata
  if let .ok after ← path.metadata.toBaseIO then
    if sourceStampIdentity after == identity then
      inputSourceIdentities.atomically (m := BaseIO) (modify (·.insert (path, hash) identity))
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
        | .ok impSet s =>
          let impSet := impSet.appendArray transImps
          let impSet := if imp.includeSelf then impSet.insert imp.module else impSet
          .ok impSet s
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
Computes the transitive dynamic libraries of a module's imports.
Modules from the same library are loaded individually, while modules
from other libraries are loaded as part of the whole library.
-/
def Module.fetchImportLibs
  (self : Module) (imps : Array Module)
  (precompileModules : Bool) (precompileImports : Bool)
: FetchM (Array (Job Dynlib)) := do
  let (_, jobs) ← imps.foldlM (init := (({} : NameSet), #[])) fun (libs, jobs) imp => do
    if libs.contains imp.lib.name then
      return (libs, jobs)
    else if self.lib.name = imp.lib.name then
      -- The library as a whole cannot be loaded here, as it includes the module itself.
      if precompileModules then
        let job ← imp.dynlib.fetch
        return (libs, jobs.push job)
      else
        return (libs, jobs)
    else if precompileImports || imp.lib.shouldPrecompile then
      let jobs ← jobs.push <$> imp.lib.shared.fetch
      return (libs.insert imp.lib.name, jobs)
    else
      return (libs, jobs)
  return jobs

/--
Fetches the library dynlibs of a list of non-local imports.
Modules are loaded as part of their whole library.
-/
def fetchImportLibs
  (mods : Array Module) : FetchM (Job (Array Dynlib))
:= do
  let (_, jobs) ← mods.foldlM (init := (({} : NameSet), #[])) fun (libs, jobs) imp => do
    if libs.contains imp.lib.name then
      return (libs, jobs)
    else if imp.lib.shouldPrecompile then
      let jobs ← jobs.push <$> imp.lib.shared.fetch
      return (libs.insert imp.lib.name, jobs)
    else
      return (libs, jobs)
  return Job.collectArray jobs "import dynlibs"

/--
Topologically sorts the library dependency tree by name.
Libraries come *after* their dependencies.
-/
partial def mkLoadOrder (libs : Array Dynlib) : FetchM (Array Dynlib) := do
  let r := libs.foldlM (m := Except (Cycle String)) (init := ({}, #[])) fun (v, o) lib =>
    go lib [] v o
  match r with
  | .ok (_, order) => pure order
  | .error cycle => error s!"library dependency cycle:\n{formatCycle cycle}"
where
  go lib (ps : List String) (v : Std.TreeSet String compare) (o : Array Dynlib) := do
    if v.contains lib.name then
      return (v, o)
    if ps.contains lib.name then
      throw (lib.name :: ps)
    let ps := lib.name :: ps
    let v := v.insert lib.name
    let step := fun (v, o) lib =>
      go lib ps v o
    let (v, o) ← lib.deps.foldlM step (v, o)
    let (v, o) ← lib.runtimeOnlyDeps.foldlM step (v, o)
    let o := o.push lib
    return (v, o)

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
  let mut dynlibs := externLibs ++ dynlibs
  let mut plugins := plugins
  for impLib in impLibs do
    if impLib.plugin then
      plugins := plugins.push impLib
    else
      dynlibs := dynlibs.push impLib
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
  if (Platform.isLinux || Platform.isOSX) && !(plugins.isEmpty && dynlibs.isEmpty) then
    plugins := plugins.insertIdx 0 (← getLakeInstall).sharedDynlib
  return {dynlibs, plugins}

structure TransImportEntry where
  mod : Module
  /-- Whether to include all module artifacts and traverse the module's direct imports. -/
  importAll : Bool
  /-- Whether this module has been transitively imported by a `meta import`. -/
  needsMeta : Bool

partial def fetchTransImportArts
  (directImports : Array ModuleImport) (directArts : NameMap ImportArtifacts) (nonModule : Bool)
: FetchM (NameMap ImportArtifacts) := do
  let snap ← getBuildStoreSnapshot
  let q ← directImports.foldrM (init := #[]) fun imp q => do
    let some mod := imp.module? | return q
    let input ← (← fetchFrom snap mod.input).await
    let importAll := strictOr nonModule imp.importAll
    return enqueue importAll imp.isMeta input q
  walk snap directArts {} {} q
where
  walk (snap : BuildStore) s (allVisited metaVisited : NameSet) (q : Array TransImportEntry) := do
    if h : 0 < q.size then
      let {mod, importAll, needsMeta} := q.back
      let q := q.pop
      /-
      A module system `import` may need to be promoted to a
      wider import (`meta import`, `import all`) on another branch.

      Track the two import dimensions separately: `allVisited` = raised to `.private` by
      `import all`; `metaVisited` = made meta-reachable by a `meta import`. An `import all` visit
      must not mark a module meta-visited, otherwise a later `meta` visit is skipped and the
      module's children never inherit the meta requirement.
      -/
      let doAll := importAll && !allVisited.contains mod.name
      let doMeta := needsMeta && !metaVisited.contains mod.name
      let existing? := s.find? mod.name
      -- Re-process an existing entry only to widen a module-system entry (`.server` present) with a
      -- newly-required dimension. Otherwise, leave it untouched (nothing new, or a non-module entry).
      if let some arts := existing? then
        unless arts.oleanServer?.isSome && (doAll || doMeta) do
          return ← walk snap s allVisited metaVisited q
      let allVisited := if importAll then allVisited.insert mod.name else allVisited
      let metaVisited := if needsMeta then metaVisited.insert mod.name else metaVisited
      -- Widest level seen so far, never below an existing entry's (no demotion).
      let wantAll := allVisited.contains mod.name || existing?.any (·.oleanPrivate?.isSome)
      let info ← (← mod.fetchExportInfo snap).await
      let s := s.insert mod.name (if wantAll then info.allArts else info.arts)
      let input ← (← fetchFrom snap mod.input).await
      -- `import all`/`meta import` are transitive. Propagate both flags to children.
      let q := enqueue importAll needsMeta input q
      walk snap s allVisited metaVisited q
    else
      return s
  enqueue importAll needsMeta input q :=
    input.imports.foldr (init := q) fun imp q =>
      if let some mod := imp.module? then
        let reachable := importAll || imp.isExported
        let importAll := nonModule || (importAll && imp.importAll)
        let needsMeta := needsMeta || (reachable && imp.isMeta)
        if reachable || needsMeta then
          q.push {mod, importAll, needsMeta}
        else q
      else q

/-- The build's cell of `mod` (`ModuleCell`): the one `fresh` (made by this walk) or `facts` (the build's) holds, else
one made now from the jobs `fetchTransImportArts` awaits for `mod`, added to `fresh`. -/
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
    findable := (← findModule? mod.name).isSome
  }
  return (c, fresh.insert mod.name c)

/--
`fetchTransImportArts` of a non-`module` importer (`nonModule`) with the usage cutoff on (`mkModuleSetup`), from the
build's cells of the modules it reaches (`ModuleCell`, `BuildContext.usageFacts`), each made once per build from the
jobs that walk awaits. A non-`module` importer imports every module its imports reach, each at the private level
(`allArts`): the map starts from `directArts`, and a module the walk reaches gets its cell's `allArts` and its imports
are walked, unless the map holds it already with an entry that is not a `module` file's, as in `fetchTransImportArts`.
So the map has the same entries, and the walk waits on the same jobs the first time it meets a module. The cells it
made are published in one batch.
-/
def fetchNonModuleImportArts (directImports : Array ModuleImport) (directArts : NameMap ImportArtifacts) :
    FetchM (NameMap ImportArtifacts) := do
  let snap ← getBuildStoreSnapshot
  let facts ← usageFactsSnapshot
  let mut fresh : Std.HashMap Name ModuleCell := {}
  let mut q : Array Module := #[]
  for imp in directImports do
    let some mod := imp.module? | continue
    let (c, f) ← cellFor snap facts fresh mod
    fresh := f
    q := q ++ c.children
  let mut s := directArts
  let mut visited : Std.HashSet Name := {}
  while h : 0 < q.size do
    let mod := q.back
    q := q.pop
    if let some arts := s.find? mod.name then
      unless arts.oleanServer?.isSome do continue
    if visited.contains mod.name then continue
    visited := visited.insert mod.name
    let (c, f) ← cellFor snap facts fresh mod
    fresh := f
    s := s.insert mod.name c.allArts
    q := q ++ c.children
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

def ModuleMetaExportInfo.disambiguationHash
  (self : ModuleMetaExportInfo) (nonModule : Bool) (imp : Import)
: Hash :=
  if nonModule then
    self.legacyTransTrace.hash.mix self.allArtsTrace.hash
  else if imp.importAll then
    self.allTransTrace.hash.mix self.allArtsTrace.hash
  else if imp.isMeta then
    self.metaTransTrace.hash.mix self.metaArtsTrace.hash
  else
    self.transTrace.hash.mix self.artsTrace.hash

def ModuleImportInfo.addImport
  (info : ModuleImportInfo) (nonModule : Bool)
  (imp : Import) (expInfo : ModuleMetaExportInfo)
: ModuleImportInfo :=
  let info :=
    if nonModule then
      {info with
        directArts := info.directArts.insert imp.module expInfo.allArts
        trace := info.trace.mix expInfo.legacyTransTrace |>.mix expInfo.allArtsTrace.withoutInputs
      }
    else if imp.importAll then
      {info with
        directArts := info.directArts.insert imp.module expInfo.allArts
        trace := info.trace.mix expInfo.allTransTrace |>.mix expInfo.allArtsTrace.withoutInputs
      }
    else
      let info :=
        if !info.directArts.contains imp.module  then -- do not demote `import all`
          {info with directArts := info.directArts.insert imp.module expInfo.arts}
        else
          info
      {info with trace :=
        if imp.isMeta then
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
        info.allTransTrace
        |>.mix expInfo.allTransTrace
        |>.mix expInfo.allArtsTrace.withoutInputs
        |>.withoutInputs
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
      if nonModule || imp.importAll then
        info.irSigTrace
        |>.mix expInfo.allTransTrace
        |>.mix expInfo.allArtsTrace.withoutInputs
      else
        info.irSigTrace
        |>.mix expInfo.irSigTransTrace
        |>.mix expInfo.irSigArtsTrace.withoutInputs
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
in order. It is the same job as one `s.zipWith (sync := true) (·.addImport nonModule imp ·) job` per
import, but it adds them in one task once all the jobs are done, which keeps the fold linear in the
number of imports (see `Job.zipWithAll`).
-/
def ModuleImportInfo.addImports
  (nonModule : Bool) (s : Job ModuleImportInfo) (imps : Array (Import × Job ModuleMetaExportInfo))
: Job ModuleImportInfo :=
  if imps.isEmpty then s else
  let rs := Task.mapList (sync := true) id (imps.toList.map (·.2.task))
  Job.ofTask <| s.task.bind (sync := true) fun r =>
  rs.map (sync := true) fun rs =>
    (imps.toList.zip rs).foldl (init := r) fun r ((imp, _), ri) =>
      Job.zipResults (·.addImport nonModule imp ·) r ri

set_option linter.unusedVariables.funArgs false in
def fetchImportInfo
  (fileName : String) (pkgName modName : Name) (header : ModuleHeader)
  (allowNonModules : Bool := false)
: FetchM (Job ModuleImportInfo) := do
  let nonModule := !header.isModule
  -- The fold below reaches an import's own imports only after it awaits that import's header. Fetched here first,
  -- the headers of all the imports are read side by side instead of one after another. A header is fetched only
  -- once its library's extra dependencies (`needs`, `extraDepTargets`) have finished, as `Module.recFetchPreSetup`
  -- awaits them before it reads the source, and not at all when they failed, as then that does not read it either.
  let mut libs : Array (Name × Name × Job Unit) := #[]
  let mut mods : Array Module := #[]
  for imp in header.imports do
    unless modName = imp.module do
      for mod in ← findModules imp.module do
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
    if modName = imp.module then
      logError s!"{fileName}: module imports itself"
      return (.error, #[])
    let mods ← findModules imp.module
    if nonModule && !allowNonModules then
      if let some mod := mods.find? (·.requiresModuleSystem) then
        if pkgName == mod.pkg.keyName then
          logWarning s!"{fileName}: missing `module` header as required \
            by the `requiresModuleSystem` option"
        else
          logWarning s!"{fileName}: imports `{imp.module}` from package \
            `{mod.pkg.prettyName}`, which is designed for use with the module \
            system; consider adding `module` to the start of this file"
    let n := mods.size
    if h : n = 0 then
      return (s, pending)
    else if n = 1 then -- common fast path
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
      let s := ModuleImportInfo.addImports nonModule s pending
      let mods : Vector Module n := .mk mods rfl
      let expInfosJob ← Job.collectVector <$> mods.mapM (·.fetchExportInfo)
      let s ← s.bindM (sync := true) fun impInfo => do
        expInfosJob.mapM (sync := true) fun expInfos => do
          let expInfo := expInfos[0]
          let impHash := expInfo.disambiguationHash nonModule imp
          let allEquiv := expInfos.toArray.all (start := 1) fun expInfo =>
            impHash == expInfo.disambiguationHash nonModule imp
          unless allEquiv do
            let msg := s!"{fileName}: could not disambiguate the module `{imp.module}`; \
              multiple packages provide distinct definitions:"
            let msg := n.fold (init := msg) fun i h s =>
              let hash := expInfos[i].disambiguationHash nonModule imp
              s!"{s}\n  {mods[i].pkg.discriminant} (hash: {hash})"
            error msg
          return impInfo.addImport nonModule imp expInfo
      return (s, #[])
  return ModuleImportInfo.addImports nonModule s pending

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

/-- The export info of the module `modName` from its source's trace, its `.olean` and its import info. -/
def mkExportInfo (modName : Name) (srcTrace : BuildTrace) (olean : Artifact) (importInfo : ModuleImportInfo) :
    ModuleExportInfo where
  srcTrace
  arts := ⟨#[#[olean.path]]⟩
  artsTrace := BuildTrace.nil s!"{modName}:importArts" |>.mix olean.trace
  transTrace := importInfo.transTrace

/-- Computes the import artifacts and transitive import trace of a module's imports. -/
def Module.computeExportInfo (mod : Module) : FetchM (Job ModuleExportInfo) := do
  (← mod.elabArts.fetch).mapM (sync := true) fun arts => do
    let input ← (← mod.input.fetch).await
    let importInfo ← (← mod.importInfo.fetch).await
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
  if arts.isModule then
    let some oleanServer := arts.oleanServer?
      | throw noServerOLeanError
    let some oleanPrivate := arts.oleanPrivate?
      | throw noPrivateOLeanError
    let some irSig := arts.irSig?
      | throw noIRSigError
    let some ir := arts.ir?
      | throw noIRError
    return {info with
      -- NOTE: always includes `.server` and full `.ir` as this data is used by the server and we
      -- do not distinguish between it and cmdline build here (TODO: this is too dangerous!)
      arts := .ofArrays #[#[arts.olean.path, oleanServer.path], #[irSig.path, ir.path]]
      metaArtsTrace := metaArtsTrace.mix arts.olean.trace |>.mix irSig.trace |>.mix ir.trace
      irSigArtsTrace := irSigArtsTrace.mix arts.olean.trace |>.mix irSig.trace
      allArts := .ofArrays #[#[arts.olean.path, oleanServer.path, oleanPrivate.path], #[irSig.path, ir.path]]
      allArtsTrace := allArtsTrace.mix
        arts.olean.trace |>.mix oleanServer.trace |>.mix oleanPrivate.trace
        |>.mix irSig.trace |>.mix ir.trace
      transTrace := importInfo.transTrace
      metaTransTrace := importInfo.metaTransTrace
      allTransTrace := importInfo.allTransTrace
      legacyTransTrace := importInfo.legacyTransTrace
      irSigTransTrace := importInfo.irSigTransTrace
    }
  else
    return {info with
      metaArtsTrace := metaArtsTrace.mix arts.olean.trace
      irSigArtsTrace := irSigArtsTrace.mix arts.olean.trace
      allArts := ⟨#[#[arts.olean.path]]⟩
      allArtsTrace:= allArtsTrace.mix arts.olean.trace
      transTrace := importInfo.transTrace
      metaTransTrace := importInfo.metaTransTrace
      allTransTrace := importInfo.allTransTrace
      legacyTransTrace := importInfo.legacyTransTrace
      irSigTransTrace := importInfo.irSigTransTrace
    }

/-- Like `computeExportInfo`, but includes IR produced by a postponed code generation. -/
def Module.computeMetaExportInfo (mod : Module) : FetchM (Job ModuleMetaExportInfo) := do
  let irJob ← mod.irArts.fetch
  let expInfoJob ← mod.exportInfo.fetch
  irJob.bindM (sync := true) fun arts =>
  expInfoJob.mapM (sync := true) fun info => do
    let importInfo ← (← mod.importInfo.fetch).await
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
Whether usage cutoff is on (`Lake.Env.usageCutoff`). Only with it on does Lean write usage data
(`Module.buildLean`), so the setting is part of every module's trace: the two settings never reuse
each other's outputs (traces or cache entries, both keyed by the input hash), and a build that
switches compiles each module again.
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
    let trace := BuildTrace.nil "deps"
    let depTrace := trace.mix extraDepJob.getTrace |>.mix info.trace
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
    let extra := (← getLeanOptOverrides).find? mod.pkg.baseName |>.getD {}
    let leanOptions := mod.leanOptions ++ extra
    -- Every input of the module's trace except `depTrace` (the imports' `info.trace` and `extraDepJob`'s trace,
    -- which `localTrace` mixes in separately), the usage-cutoff setting last (`ModulePreSetup.localHashWithCutoff`
    -- swaps it).
    let localInputs := libTraces ++ #[
      ← getLeanTrace, input.trace, traceOptions leanOptions "options",
      pureTrace input.header.isModule "isModule", pureTrace mod.name "Module.name",
      pureTrace mod.pkg.id? "Package.id?", pureTrace mod.leanArgs "Module.leanArgs",
      usageCutoffTrace (← usageCutoffEnabled)]
    addTrace depTrace
    localInputs.forM addTrace
    let localTrace := localInputs.foldl (·.mix ·) ((BuildTrace.nil "local").mix extraDepJob.getTrace)
    return {
      trace := ← getTrace
      localTrace
      srcFile := input.path
      srcMTime := input.trace.mtime
      srcHash := input.trace.hash
      isModule := input.header.isModule
      directImports := input.imports
      directImportArts := info.directArts
      irSigTrace := info.irSigTrace
      dynlibs, plugins, leanOptions
    }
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

def mkModuleSetup (mod : Module) (presetup : ModulePreSetup) : FetchM ModuleSetup := do
  -- The cells serve the cutoff's checks only: with the cutoff off, no check reads them
  let importArts ← if !presetup.isModule && (← usageCutoffEnabled) then
      fetchNonModuleImportArts presetup.directImports presetup.directImportArts
    else
      fetchTransImportArts presetup.directImports presetup.directImportArts !presetup.isModule
  return {
    name := mod.name
    isModule := presetup.isModule
    package? := mod.pkg.id?
    imports? := none
    importArts
    dynlibs := presetup.dynlibs.map (·.path)
    plugins := presetup.plugins.map (·.path)
    options := presetup.leanOptions
  }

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
    keptFrom? := descrs.keptFrom?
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
Resolves a module's cached outputs: the archive alone (a string, or `{"l": <archive>, "kf": <hash>}`
for kept outputs, as `lake build -o` records them), or the outputs' descriptions.
-/
def resolveModuleOutputs (out : CacheOutput) : JobM ModuleOutputs := do
  let archive? := match out.data with
    | .str descr => some descr
    | data => if (data.getObjVal? "o").isOk then none else
      match data.getObjVal? "l" with
      | .ok (.str descr) => some descr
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
      keptFrom? := descrs.keptFrom?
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

def Module.withOutputStaging (mod : Module) (files : Array FilePath)
    (act : (FilePath → FilePath) → JobM α) : JobM α := do
  withStagedFilesOutside files (mod.pkg.leanLibDir :: (← getAugmentedLeanPath)) act

def Module.mapOutputArtifacts (mod : Module) (arts : ModuleOutputArtifacts)
    (f : FilePath → Artifact → JobM Artifact) : JobM ModuleOutputArtifacts := do
  return {arts with
    oleanServer? := ← arts.oleanServer?.mapM (f mod.oleanServerFile)
    oleanPrivate? := ← arts.oleanPrivate?.mapM (f mod.oleanPrivateFile)
    ilean := ← f mod.ileanFile arts.ilean
    irSig? := ← arts.irSig?.mapM (f mod.irSigFile)
    ir? := ← arts.ir?.mapM (f mod.irFile)
    c? := ← arts.c?.mapM (f mod.cFile)
    bc? := ← arts.bc?.mapM (f mod.bcFile)
    ltar? := ← arts.ltar?.mapM (f mod.ltarFile)
    usepack? := ← arts.usepack?.mapM (f mod.usepackFile)
    usage? := ← arts.usage?.mapM (f mod.usageFile)
    resolved? := ← arts.resolved?.mapM (f mod.resolvedFile)
    usekey? := ← arts.usekey?.mapM (f mod.usekeyFile)
    olean := ← f mod.oleanFile arts.olean
  }

def fileMatchesHash (file : FilePath) (hash : Hash) : BaseIO Bool := do
  return (← (computeBinFileHash file).toBaseIO).toOption == some hash

def stageRestoreArtifact (tmp : FilePath) (art : Artifact) : JobM Artifact :=
  restoreArtifact tmp art (writeHash := false) (replace := true)

def Module.restoreAllArtifacts (mod : Module) (cached : ModuleOutputArtifacts)
    (restoreAll := true) (replacePresent := false) (beforePublish : JobM Unit := pure ()) :
    JobM ModuleOutputArtifacts := do
  -- The caller holds the publication lock, including the existence checks for restore-off.
  mod.withOutputStaging #[mod.ileanFile, mod.cFile, mod.ltarFile] fun stage => do
    let requested ← mod.mapOutputArtifacts cached fun file art => do
      let useLocal := restoreAll || file == mod.ileanFile
      if !useLocal && !(replacePresent && (← file.pathExists)) then return art
      if (← (file.isSameFile art.path).toBaseIO) matches .ok true then
        return if useLocal then art.useLocalFile file else art
      let relink ← fileMatchesHash file art.hash
      let tmp := if relink then (stage file).addExtension "relink" else stage file
      try
        discard <| stageRestoreArtifact tmp art
      catch e =>
        unless relink do throw e
        dropLogFrom e
        logWarning s!"{art.path}: could not stage the cache entry, keeping {file}"
        return art.useLocalFile file
      unless ← fileMatchesHash tmp art.hash do
        unless relink do error s!"{art.path}: cached artifact does not match its content hash"
        logWarning s!"{art.path}: cached artifact does not match its content hash; {← quarantineEntry art}"
        removeFileIfExists tmp
        return art.useLocalFile file
      return if useLocal then art.useLocalFile file else art
    beforePublish
    mod.mapOutputArtifacts requested fun file art => do
      let tmp := stage file
      let relink := tmp.addExtension "relink"
      if ← relink.pathExists then
        if let .error e ← (publishStagedFile relink file).toBaseIO then
          unless ← fileMatchesHash file art.hash do IO.ofExcept (.error e)
          -- An overlayfs rename can fail even when both files have the right bytes.
          logVerbose s!"could not relink {file} to its cache entry, keeping the file: {e}"
          let r := {read := true, write := false, execution := false}
          IO.setAccessRights file ⟨r, r, r⟩
        if file != mod.usepackFile then writeFileHash file art.hash
      else if ← tmp.pathExists then
        discard <| publishStagedArtifact file tmp art (useLocalFile := true)
          (writeHash := file != mod.usepackFile) (linkCache := false)
      return art

def Module.removeObsoleteArtifacts (mod : Module) (arts : ModuleOutputArtifacts) : IO Unit := do
  removeStamp mod.outputsStampFile mod.name.toString
  for (file, art?) in #[(mod.ltarFile, arts.ltar?), (mod.oleanServerFile, arts.oleanServer?),
      (mod.oleanPrivateFile, arts.oleanPrivate?), (mod.usageFile, arts.usage?),
      (mod.resolvedFile, arts.resolved?), (mod.usekeyFile, arts.usekey?)] do
    if art?.isNone then removeOutputFile file
  if arts.usepack?.isNone then removeFileIfExists mod.usepackFile
  unless arts.isModule do
    removeOutputFile mod.irSigFile
    removeOutputFile mod.irFile
  if arts.bc?.isNone then removeOutputFile mod.bcFile

/--
Restores into the build directory the module's usage-cutoff records (its pack, `Lake.UsagePack`, or, for an entry
written before packs, each of its `.usage`, `.resolved` and `.usekey` files) that the build directory lacks, if the
cache's mapping of the input `inputHash` names them, describes the same `.olean` (`olean`, the hash of the module's),
and the local cache holds an entry whose bytes have the hash the mapping names. A module's trace usually names no
records (`fetchFromCache?` and a compile write it without them; a kept-module check's accept names them), so a
restore through the trace brings none back, while the mapping, written when the outputs were cached, names those they
had.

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

def describePublishedArtifact (file : FilePath) (ext : String)
    (descr? : Option ArtifactDescr) : JobM Artifact := do
  let descr ← descr?.getDM do return artifactWithExt (← computeBinFileHash file) ext
  let mtime := (← (getMTime file).toBaseIO).toOption.getD 0
  return {descr, path := file, name := file.toString, mtime}

def Module.computeIRArtifacts
  (mod : Module) (elabArts : ModuleOutputArtifacts) (reuse : Bool)
  (descrs? : Option ModuleOutputDescrs := none)
: FetchM ModuleOutputArtifacts :=
  return {elabArts with
    irSig? := some <| ← describePublishedArtifact mod.irSigFile "ir.sig" (descrs?.bind (·.irSig?))
    ir? := some <| ← describePublishedArtifact mod.irFile "ir" (descrs?.bind (·.ir?))
    c? := some <| ← describePublishedArtifact mod.cFile "c" (descrs?.bind (·.c?))
    ltar? := if reuse then elabArts.ltar? else none
  }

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
      fileMatchesHash mod.ltarFile hash
    if intact then
      let mtime := (← getMTime mod.ltarFile |>.toBaseIO).toOption.getD 0
      let art : Artifact := {
        descr := artifactWithExt hash "ltar"
        name := mod.ltarFile.toString
        path := mod.ltarFile
        mtime
      }
      return some art
  if !(← getNoBuild) then
    logWarning s!"{mod.ltarFile}: does not match the hash recorded when it was packed; \
      discarding it"
    removeFileIfExists mod.ltarFile
    clearFileHash mod.ltarFile
  return none

def Module.computeArtifacts
  (mod : Module) (isModule : Bool) (skipIR : Bool) (oleanHash? : Option Hash := none)
  (descrs? : Option ModuleOutputDescrs := none)
: FetchM ModuleOutputArtifacts :=
  return {
    isModule
    olean := ← match oleanHash? with
      | some hash => computeArtifactOfHash mod.oleanFile hash "olean"
      | none => describePublishedArtifact mod.oleanFile "olean" (descrs?.map (·.olean))
    oleanServer? := ← computeIf isModule mod.oleanServerFile "olean.server" (descrs?.bind (·.oleanServer?))
    oleanPrivate? := ← computeIf isModule mod.oleanPrivateFile "olean.private" (descrs?.bind (·.oleanPrivate?))
    ilean := ← describePublishedArtifact mod.ileanFile "ilean" (descrs?.map (·.ilean))
    irSig? := ← computeIf (isModule && !skipIR) mod.irSigFile "ir.sig" (descrs?.bind (·.irSig?))
    ir? := ← computeIf (isModule && !skipIR) mod.irFile "ir" (descrs?.bind (·.ir?))
    c? := ← computeIf (!(isModule && skipIR)) mod.cFile "c" (descrs?.bind (·.c?))
    bc? := ← computeIf (Lean.Internal.hasLLVMBackend ()) mod.bcFile "bc" (descrs?.bind (·.bc?))
    ltar? := ← mod.verifiedLocalLtar?
    keptFrom? := descrs?.bind (·.keptFrom?)
  }
where
  computeIf c file ext descr? := do
    if c then return some (← describePublishedArtifact file ext descr?) else return none

instance : ToOutputJson ModuleOutputArtifacts := ⟨(toJson ·.descrs)⟩

/--
Decodes a module's output descriptors (as recorded by `buildAction`/`writeFetchTrace`, see
`ToOutputJson ModuleOutputArtifacts`) from a saved trace, if present and well-formed.
-/
def SavedTrace.moduleOutputDescrs? (self : SavedTrace) : Option ModuleOutputDescrs := do
  let .ok data := self | none
  let some outputs := data.outputs? | none
  (ModuleOutputDescrs.fromJson? outputs).toOption

/-- The `keptFrom?` recorded with a saved trace's module outputs. -/
def SavedTrace.keptFrom? (self : SavedTrace) : Option Hash :=
  self.moduleOutputDescrs?.bind (·.keptFrom?)

/--
The message `<file>: source file was modified during the build` if the module's source changed since `recFetchInput`
read it: the input hash covers the source as read then, while `lean` reads it again and a usage skip keeps old outputs.
-/
def Module.sourceChanged? (mod : Module) (presetup : ModulePreSetup) (mtimeOnly := false) :
    JobM (Option String) := do
  -- A rewrite can keep the modification time (`cp -p`, `rsync -a`, or a read part-way through one
  -- in-place `write`), so compare the contents too.
  let changed ← match ← (getMTime presetup.srcFile).toBaseIO with
    | .ok mtime =>
      if mtime != presetup.srcMTime then pure true
      else if mtimeOnly then pure false
      else
        match ← (IO.FS.readFile presetup.srcFile).toBaseIO with
        | .ok contents => pure (Hash.ofText contents != presetup.srcHash)
        | .error (.noFileOrDirectory ..) => pure true
        | .error e => IO.ofExcept (.error e)
    | .error (.noFileOrDirectory ..) => pure true
    | .error e => IO.ofExcept (.error e)
  if changed then
    let relSrcFile := relPathFrom mod.pkg.dir presetup.srcFile
    return some s!"{relSrcFile}: source file was modified during the build"
  return none

/-- Rejects this attempt if the module's source changed since `recFetchInput` read it. -/
def Module.checkSourceUnchanged (mod : Module) (presetup : ModulePreSetup) (mtimeOnly := false) :
    JobM Unit := do
  if let some msg ← mod.sourceChanged? presetup mtimeOnly then
    removeStamp mod.sourceStampFile mod.name.toString
    error s!"{msg} (build again to compile the current version)"

def Module.withPublicationLock (mod : Module) (act : JobM α) : JobM α := do
  let file := mod.traceFile.addExtension "lock"
  createParentDirs file
  let handle ← IO.FS.Handle.mk file .append
  unless (← handle.tryLock) do
    IO.ofExcept <| ← IO.wait <| ← IO.asTask (prio := .dedicated) handle.lock
  try act finally discard <| handle.unlock.toBaseIO

def publicationFileIdentity (m : IO.FS.Metadata) : String :=
  s!"{m.device} {m.inode} {m.byteSize} {m.modified.sec} {m.modified.nsec}"

def stagePublishedFile (file staged : FilePath) : IO Unit := do
  let target ← IO.FS.realPath file
  let parent ← IO.FS.realPath (file.parent.getD ".")
  -- The lock protects this directory entry, so copy a symlink's target into an independent file.
  if target.normalize != (parent / file.fileName.getD file.toString).normalize then
    IO.FS.writeBinFile staged (← IO.FS.readBinFile target)
  else
    match ← (IO.FS.hardLink target staged).toBaseIO with
    | .ok _ => pure ()
    | .error e@(.noFileOrDirectory ..) => throw e
    | .error _ => IO.FS.writeBinFile staged (← IO.FS.readBinFile target)

def Module.sourceChangedError (mod : Module) (file : FilePath) : JobM α := do
  removeStamp mod.sourceStampFile mod.name.toString
  error s!"{relPathFrom mod.pkg.dir file}: source file was modified during the build \
    (build again to compile the current version)"

def Module.readBuildSource (mod : Module) (presetup : ModulePreSetup) : JobM String := do
  let contents ← match ← (IO.FS.readFile presetup.srcFile).toBaseIO with
    | .ok contents => pure contents
    | .error (.noFileOrDirectory ..) => mod.sourceChangedError presetup.srcFile
    | .error e => IO.ofExcept (.error e)
  unless Hash.ofText contents == presetup.srcHash do mod.sourceChangedError presetup.srcFile
  return contents

def Module.withReplayLock (mod : Module) (act : SavedTrace → JobM α) : JobM α := do
  let read : JobM α := do act (← readTraceFile mod.traceFile)
  if ← getNoBuild then read else mod.withPublicationLock read

def Module.captureReplayedArtifacts? (mod : Module) (presetup : ModulePreSetup)
    (replay : SavedTrace → JobM Bool) : JobM (Option (ModuleOutputArtifacts × SavedTrace)) :=
  mod.withReplayLock fun current => do
    unless ← mod.checkArtifactsExist presetup.isModule presetup.postponeCompile do return none
    unless ← replay current do return none
    let arts ← mod.computeArtifacts presetup.isModule presetup.postponeCompile
      (descrs? := current.moduleOutputDescrs?)
    return some (arts, current)

def ModuleOutputArtifacts.importArtifact? (arts : ModuleOutputArtifacts) (ext : String) :
    Option Artifact :=
  match ext with
  | "olean" => some arts.olean
  | "olean.server" => arts.oleanServer?
  | "olean.private" => arts.oleanPrivate?
  | "ir.sig" => arts.irSig?
  | "ir" => arts.ir?
  | _ => none

builtin_initialize logImportHashReads : Bool ← do
  return (← IO.getEnv "LAKE_LOG_IMPORT_HASH_READS").isSome

def verifyImportBytes (file : FilePath) (before : IO.FS.Metadata) (expected : Hash) : BaseIO Bool := do
  let .ok bytes ← (IO.FS.readBinFile file).toBaseIO | return false
  if logImportHashReads then
    discard <| (IO.eprintln s!"lake: import hash read {bytes.size} bytes: {file}").toBaseIO
  let .ok after ← file.metadata.toBaseIO | return false
  return sourceStampIdentity before == sourceStampIdentity after && Hash.ofByteArray bytes == expected

builtin_initialize verifiedCacheImports :
    Std.Mutex (Std.HashMap (FilePath × String × Hash) (IO.Promise Bool)) ← Std.Mutex.new {}

def verifyCacheImport (entry : FilePath) (expected : Hash) : BaseIO Bool := do
  let .ok before ← entry.metadata.toBaseIO | return false
  let identity := sourceStampIdentity before
  let key := (entry, identity, expected)
  let (promise, owner) ← verifiedCacheImports.atomically (m := BaseIO) do
    if let some promise := (← get)[key]? then return (promise, false)
    let promise ← IO.Promise.new
    modify (·.insert key promise)
    return (promise, true)
  if owner then
    promise.resolve (← verifyImportBytes entry before expected)
  unless (← IO.wait promise.result?).getD false do return false
  let .ok after ← entry.metadata.toBaseIO | return false
  return sourceStampIdentity after == identity

structure LinkedImport where
  source : FilePath
  dest : FilePath
  hash : Hash

abbrev ImportPinScope := IO.Ref (Array (Module × IO.Ref (Array LinkedImport)))

builtin_initialize verifiedPublishedImports :
    Std.Mutex (Std.HashMap FilePath (String × Hash)) ← Std.Mutex.new {}

def publishedImportVerified (file : FilePath) (m : IO.FS.Metadata) (hash : Hash) : BaseIO Bool :=
  verifiedPublishedImports.atomically do
    return (← get)[file]? == some (sourceStampIdentity m, hash)

def noteVerifiedImport (file : FilePath) (m : IO.FS.Metadata) (hash : Hash) : BaseIO Unit :=
  verifiedPublishedImports.atomically (modify (·.insert file (sourceStampIdentity m, hash)))

def captureImport (art : Artifact) (dest : FilePath) (links : IO.Ref (Array LinkedImport)) :
    JobM Bool := do
  let .ok source ← (IO.FS.realPath art.path).toBaseIO | return false
  let .ok before ← source.metadata.toBaseIO | return false
  let known ← publishedImportVerified source before art.hash
  createParentDirs dest
  match ← (stagePublishedFile art.path dest).toBaseIO with
  | .ok _ => pure ()
  | .error (.noFileOrDirectory ..) => return false
  | .error e => IO.ofExcept (.error e)
  let .ok pin ← dest.metadata.toBaseIO | return false
  let .ok after ← source.metadata.toBaseIO | return ← verifyImportBytes dest pin art.hash
  -- Linking advances ctime. Transfer verification only across this link operation, under the
  -- producer lock, when the newly linked inode is still the file that we inspected.
  let linked := publicationFileIdentity before == publicationFileIdentity after &&
    after.numLinks == before.numLinks + 1 && sourceStampIdentity pin == sourceStampIdentity after
  unless linked && known do
    unless ← verifyImportBytes dest pin art.hash do return false
  if linked then
    noteVerifiedImport source after art.hash
    links.modify (·.push {source, dest, hash := art.hash})
  return true

def releaseImport (link : LinkedImport) : IO Unit := do
  let before? := (← link.source.metadata.toBaseIO).toOption
  let pin? := (← link.dest.metadata.toBaseIO).toOption
  removeFileIfExists link.dest
  let some before := before? | return
  let some pin := pin? | return
  unless sourceStampIdentity pin == sourceStampIdentity before do return
  unless ← publishedImportVerified link.source before link.hash do return
  let .ok after ← link.source.metadata.toBaseIO | return
  if publicationFileIdentity before == publicationFileIdentity after &&
      before.numLinks == after.numLinks + 1 then
    noteVerifiedImport link.source after link.hash

def withImportPins (act : ImportPinScope → JobM α) : JobM α := do
  let scope ← IO.mkRef #[]
  try act scope finally
    for (producer, pins) in ← scope.get do
      let pins ← pins.get
      unless pins.isEmpty do
        try
          producer.withPublicationLock do
            for link in pins do releaseImport link
        catch e =>
          -- The staging scope still removes any remaining paths.
          dropLogFrom e

def Module.withPinnedOutputStaging (mod : Module) (files : Array FilePath)
    (act : (FilePath → FilePath) → ImportPinScope → JobM α) : JobM α :=
  mod.withOutputStaging files fun stage => withImportPins (act stage)

structure CheckedImportSource where
  mod : Module
  path : FilePath
  hash : Hash
  identity? : Option String

def Module.importSources (mod : Module) : JobM (Array CheckedImportSource) := do
  let deps ← (← mod.transImports.fetch).await
  let inputs ← (#[mod] ++ deps).mapM fun dep => do
    return (dep, ← (← dep.input.fetch).await)
  let identities ← inputSourceIdentities.atomically (m := BaseIO) get
  return inputs.map fun (dep, input) =>
    ⟨dep, input.path, input.trace.hash, identities[(input.path, input.trace.hash)]?⟩

def checkImportSource (src : CheckedImportSource) : JobM Unit := do
  match ← src.path.metadata.toBaseIO with
  | .ok m => unless src.identity? == some (sourceStampIdentity m) do hashSource
  | .error (.noFileOrDirectory ..) => src.mod.sourceChangedError src.path
  | .error e => IO.ofExcept (.error e)
where
  hashSource : JobM Unit := do
    match ← (IO.FS.readFile src.path).toBaseIO with
    | .ok contents =>
      unless Hash.ofText contents == src.hash do src.mod.sourceChangedError src.path
    | .error (.noFileOrDirectory ..) => src.mod.sourceChangedError src.path
    | .error e => IO.ofExcept (.error e)

def Module.checkImportSources (mod : Module) : JobM Unit := do
  (← mod.importSources).forM checkImportSource

def Module.withInputPublication (mod : Module) (inputHash : Hash) (act : SavedTrace → JobM α)
    (traceFile := mod.traceFile) : JobM α := do
  let committed? ← mod.withPublicationLock do
    let current ← readTraceFile traceFile
    if conflicts current then return none
    some <$> act current
  if let some result := committed? then return result
  -- Fetching the input jobs can wait for other modules. Only filesystem validation goes under
  -- this module's publication lock, and only if the conflicting generation is still present.
  let sources ← mod.importSources
  mod.withPublicationLock do
    let current ← readTraceFile traceFile
    if conflicts current then sources.forM checkImportSource
    act current
where
  conflicts : SavedTrace → Bool
    | .ok data => data.depHash != inputHash
    | _ => false

def pinImportArtifacts (imports : NameMap ImportArtifacts) (dir : FilePath) (scope : ImportPinScope)
    (overrides : NameMap (Module × ModuleOutputArtifacts) := {}) : JobM (NameMap ImportArtifacts) := do
  let cache ← getLakeCache
  let cacheDir? := (← (IO.FS.realPath cache.artifactDir).toBaseIO).toOption
  let mut pinned : NameMap ImportArtifacts := {}
  for (name, shape) in imports do
    let (imp, arts) ← match overrides.find? name with
      | some result => pure result
      | none => do
        let some imp ← findModule? name | error s!"import {name} of a setup is not a module of the workspace"
        -- The same facet result supplies the artifacts that `mkMetaExportInfo` hashes.
        pure (imp, ← (← imp.irArts.fetch).await)
    let mut pending : Array (Artifact × FilePath) := #[]
    let mut rows := #[]
    for i in [:shape.toArrays.size] do
      let mut row := #[]
      for j in [:shape.toArrays[i]!.size] do
        let ext := importArtExts[i]![j]!
        let path := shape.toArrays[i]![j]!
        let some art := arts.importArtifact? ext | pinFailed imp path
        unless art.path == path || overrides.contains name do pinFailed imp path
        let entry := cache.artifactDir / art.descr.relPath
        let verifiedEntry? ← if art.descr.relPath.components.length == 1 &&
            (art.path == entry || (← imp.pkg.isArtifactCacheReadable)) then
          if let some cacheDir := cacheDir? then
            let expected := cacheDir / art.descr.relPath
            let physical? := (← (IO.FS.realPath entry).toBaseIO).toOption
            if physical? == some expected then
              if ← verifyCacheImport expected art.hash then pure (some expected) else pure none
            else pure none
          else pure none
        else pure none
        if let some entry := verifiedEntry? then
          row := row.push entry
        else
          let dest := Lean.modToFilePath dir name ext
          pending := pending.push (art, dest)
          row := row.push dest
      rows := rows.push row
    unless pending.isEmpty do
      let links ← IO.mkRef #[]
      scope.modify (·.push (imp, links))
      let failed? ← imp.withPublicationLock do
        for (art, dest) in pending do
          unless ← captureImport art dest links do return some art.path
        return none
      if let some path := failed? then pinFailed imp path
    pinned := pinned.insert name (.ofArrays rows)
  return pinned
where
  pinFailed {α : Type} (imp : Module) (file : FilePath) : JobM α := do
    imp.checkImportSources
    error s!"{imp.name}: could not pin import artifact {file} (build again to compile the current version)"

/--
The outputs that a module's archive (`.ltar`) holds after its trace, in archive order, each with
the base directory it is relative to: `false` for the library directory (the `.olean` parts,
`.ilean` and IR), `true` for the IR directory (the `.c` and `.bc`).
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

def Module.packLtar
  (self : Module) (arts : ModuleOutputArtifacts)
: JobM Artifact := do
  let files ← match arts.descrs.ltarFiles with
    | .ok files => pure files
    | .error e => error e
  let paths := files.map fun (descr, inIrDir) =>
    (if inIrDir then self.irDir else self.leanLibDir) / self.fileName descr.ext
  let bundle := paths.push self.traceFile
  self.withOutputStaging (bundle ++ #[self.cFile, self.ltarFile]) fun stage => do
    let identities ← self.withPublicationLock do
      let current ← readTraceFile self.traceFile
      if let some descrs := current.moduleOutputDescrs? then
        unless descrs.olean.hash == arts.olean.hash do changed
      unless ← self.checkArtifactsExist arts.isModule arts.c?.isNone do
        discard <| self.restoreAllArtifacts arts
      bundle.mapM fun file => do
        stagePublishedFile file (stage file)
        return publicationFileIdentity (← file.metadata)
    for ((descr, _), file) in files.zip paths do
      unless (← computeBinFileHash (stage file)) == descr.hash do changed
    let tmp := stage self.ltarFile
    let libDir := (stage self.traceFile).parent.getD "."
    let irDir := (stage self.cFile).parent.getD "."
    let args := ltarPackArgs files self.fileName libDir irDir tmp
    withBuildSlot <| proc (quiet := true) (lend := true) {cmd := (← getLeantar).toString, args}
    let cache ← self.pkg.isArtifactCacheWritable
    let art ← prepareStagedArtifact tmp "ltar" cache
    let useLocalFile := !cache || (← self.pkg.restoreAllArtifacts)
    self.withPublicationLock do
      for (file, identity) in bundle.zip identities do
        let now := (← file.metadata.toBaseIO).toOption.map publicationFileIdentity
        unless now == some identity do changed
      publishStagedArtifact self.ltarFile tmp art useLocalFile
where
  changed : JobM Unit :=
    error s!"{self.name}: module outputs changed before the archive could be published"

def Module.stagedBuildFiles (mod : Module) : Array FilePath :=
  #[mod.oleanFile, mod.oleanServerFile, mod.oleanPrivateFile, mod.ileanFile,
    mod.irSigFile, mod.irFile, mod.cFile, mod.bcFile, mod.setupFile, mod.usepackFile,
    mod.usageFile, mod.resolvedFile, mod.usekeyFile, mod.ltarFile]

def Module.prepareStagedOutputs (mod : Module) (stage : FilePath → FilePath)
    (isModule postpone cache : Bool) (oleanHash? : Option Hash := none) :
    JobM ModuleOutputArtifacts := do
  return {
    isModule
    olean := ← prepareStagedArtifact (stage mod.oleanFile) "olean" cache oleanHash?
    oleanServer? := ← prepareIf isModule mod.oleanServerFile "olean.server"
    oleanPrivate? := ← prepareIf isModule mod.oleanPrivateFile "olean.private"
    ilean := ← prepare mod.ileanFile "ilean"
    irSig? := ← prepareIf (isModule && !postpone) mod.irSigFile "ir.sig"
    ir? := ← prepareIf (isModule && !postpone) mod.irFile "ir"
    c? := ← prepareIf (!(isModule && postpone)) mod.cFile "c"
    bc? := ← prepareIf (Lean.Internal.hasLLVMBackend ()) mod.bcFile "bc"
    usepack? := ← prepareIf (← (stage mod.usepackFile).pathExists) mod.usepackFile UsagePack.ext
  }
where
  prepare file ext := prepareStagedArtifact (stage file) ext cache
  prepareIf c file ext := if c then some <$> prepare file ext else pure none

def Module.publishStagedOutputs (mod : Module) (stage : FilePath → FilePath)
    (arts : ModuleOutputArtifacts) (useLocalFile : Bool) : JobM ModuleOutputArtifacts := do
  mod.removeObsoleteArtifacts arts
  let publish file art := publishStagedArtifact file (stage file) art
    useLocalFile (writeHash := file != mod.usepackFile)
  return {arts with
    oleanServer? := ← arts.oleanServer?.mapM (publish mod.oleanServerFile)
    oleanPrivate? := ← arts.oleanPrivate?.mapM (publish mod.oleanPrivateFile)
    ilean := ← publish mod.ileanFile arts.ilean
    irSig? := ← arts.irSig?.mapM (publish mod.irSigFile)
    ir? := ← arts.ir?.mapM (publish mod.irFile)
    c? := ← arts.c?.mapM (publish mod.cFile)
    bc? := ← arts.bc?.mapM (publish mod.bcFile)
    usepack? := ← arts.usepack?.mapM (publish mod.usepackFile)
    usage? := ← arts.usage?.mapM (publish mod.usageFile)
    resolved? := ← arts.resolved?.mapM (publish mod.resolvedFile)
    usekey? := ← arts.usekey?.mapM (publish mod.usekeyFile)
    ltar? := ← arts.ltar?.mapM (publish mod.ltarFile)
    olean := ← publish mod.oleanFile arts.olean
  }

def Module.publishBuiltOutputs (mod : Module) (presetup : ModulePreSetup) (stage : FilePath → FilePath)
    (arts : ModuleOutputArtifacts) (useLocalFile : Bool) (inputHash : Hash)
    (saveTrace : ModuleOutputArtifacts → JobM Unit) : JobM ModuleOutputArtifacts :=
  mod.withInputPublication inputHash fun _ => do
    mod.checkSourceUnchanged presetup
    removeFileIfExists mod.traceFile
    let arts ← mod.publishStagedOutputs stage arts useLocalFile
    if ← (stage mod.setupFile).pathExists then
      publishStagedFile (stage mod.setupFile) mod.setupFile
    saveTrace arts
    return arts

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
  /-- How the job found its outputs without a compile (a restore by `fetchFromCache?`, a replay). -/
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

/-- Writes the job's line `o`, unless the job wrote its line already. -/
def ModuleLine.write (line : ModuleLine) (mod : Module) (o : RemoteOutcome) : IO Unit := do
  let some log := line.log? | return
  if ← line.written.swap true then return
  let start ← match ← line.start.get with
    | some s => pure s
    | none => RemoteLogStart.now
  appendRemoteLog log "lean" mod.name.toString start o

/--
Writes the line of a module job that ended before `fetchCore` wrote one: its presetup failed, so
`Job.bindM` never ran the job's work, or `--fail-fast` canceled the job before or between its runs. The
line is `import-failed` when a job of one of the module's direct imports that the presetup waits on
failed (an import that was only canceled did not, as the presetup's import fold takes it): its
`elabArts`, its presetup, or, while the build's cancellation token is unset, its `metaExportInfo`
(`fetchImportInfo`), which also waits on its `irArts`. Else the line is `error` with code `canceled` for
a canceled job, else `error` with code `setup`. It reads only jobs that have finished, and waits for
none: an import's job whose failure failed the presetup has finished, or the import's presetup has (then
that job fails too). The line is written before any reader sees the job's result. A module whose import
failed is no failure of its own (`failedOnlyForService`), so the job logs no error; a line it cannot
append is a warning in its log.
-/
def Module.writeUnwrittenLine (mod : Module) (line : ModuleLine) (job : Job ModuleOutputArtifacts) :
    SpawnM (Job ModuleOutputArtifacts) := .ofFn fun _ _ _ store ctx _ =>
  job.bindTask fun task => BaseIO.mapTask (t := task) (sync := true) fun r => do
    let .error e s := r | return r
    if ← line.written.get then return r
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
        -- Not a self-import: the module's own presetup, which it fails, would make the line
        -- `import-failed`, not `error` with code `setup`
        input.imports.filter (·.module != mod.name) |>.flatMap (ctx.workspace.findModules ·.module)
      | _ => #[]
    -- Once the cancellation token is set, an import's `metaExportInfo` also fails when the token canceled a
    -- continuation it waits on (its `irArts`, after its `elabArts` succeeded), which the renewed state of a
    -- registered job no longer says: so it counts only while the token is unset
    let importFailed ← imports.anyM fun imp =>
      failed (snap.getInfo? imp.elabArts) <||> failed (snap.getInfo? imp.presetup) <||>
        (if canceling then pure false else failed (snap.getInfo? imp.metaExportInfo))
    -- A job that failed with no error of its own logged once the build was canceled was canceled
    -- too, as a fetch is (`isCanceledFetch`)
    let canceled := s.canceled || (canceling && !(s.log.hasEntries && s.log.maxLv ≥ .error))
    let o : RemoteOutcome :=
      if importFailed then {result := "import-failed"}
      else if canceled then .error "canceled"
      else .error "setup"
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
  (remoteIrPath mod "bc", "bc", mod.bcFile)]

def Module.recordRemoteOutputs (mod : Module) (inputHash : Hash)
    (arts : ModuleOutputArtifacts) (record : RemoteExec.Record) (log : Log) : JobM Unit := do
  if !(← mod.pkg.isArtifactCacheWritable) || arts.cacheSkipped then return
  try
    (← getLakeCache).writeOutputs mod.pkg.cacheScope inputHash arts.descrs
      (log := log) (remote? := some record)
  catch e =>
    let log ← takeLogFrom e
    let details := log.entries.foldl (fun msg entry => s!"{msg}\n- {entry.message}") ""
    logWarning s!"{mod.name}: could not save build-service outputs to the local cache; \
      keeping the build outputs:{details}"

def Module.prepareStagedRemoteOutputs (mod : Module) (stage : FilePath → FilePath)
    (presetup : ModulePreSetup) : JobM (ModuleOutputArtifacts × Bool) := do
  let cache ← mod.pkg.isArtifactCacheWritable
  let restore ← mod.pkg.restoreAllArtifacts
  let prepare cache := mod.prepareStagedOutputs stage presetup.isModule presetup.postponeCompile cache
  let arts ← withBuildSlot do
    try prepare cache catch e =>
      unless cache do throw e
      let log ← takeLogFrom e
      let details := log.entries.foldl (fun msg entry => s!"{msg}\n- {entry.message}") ""
      logWarning s!"{mod.name}: could not save build-service outputs to the local cache; \
        keeping the build outputs:{details}"
      let arts ← prepare false
      pure {arts with olean := {arts.olean with cacheSkipped := true}}
  return (arts, !cache || restore)

/--
Ends a promotion of the module (`Module.promote`, `Module.restorePromoted?`), whose files now hold the outputs `arts`
with the service's bytes and whose trace is written under `depTrace`, the module's trace after the promotion of its
inputs (`Module.retrace`): the trace of a `--no-build` run goes. When the old `.ltar` existed (`hadLtar`) or the build
writes `-o` mappings, the archive is packed again from the outputs. Then, in one step after the last step that can
fail, `serviceInputHashes` takes `depTrace`'s hash, the module's `-o` entry, which its job wrote before any promotion
of the module (`trackOutputsIfEnabled`), becomes `depTrace`'s hash mapped to that archive, with no kept lineage, and
`promotedModules` notes the outputs. Returns them.
-/
def Module.notePromoted (mod : Module) (depTrace : BuildTrace) (hadLtar : Bool)
    (arts : ModuleOutputArtifacts) : JobM ModuleOutputArtifacts := do
  let outputsRef? ← Internal.getOutputsRef? mod.pkg
  let mut arts := arts
  if hadLtar || outputsRef?.isSome then
    -- After the trace, which the archive holds
    arts := {arts with ltar? := some (← mod.packLtar arts)}
  -- The key of `trackOutputsIfEnabled` for a module that its job did not build on the service
  let jobHash := (← mod.elabArts.fetch).getTrace.hash
  -- `serviceInputHashes`, the `-o` entry and `promotedModules` change in one step, after the last step that can fail
  serviceInputHashes.atomically (m := BaseIO) do
    let oldHash := ((← get).find? mod.name).getD jobHash
    modify (·.insert mod.name depTrace.hash)
    if let (some ref, some ltar) := (outputsRef?, arts.ltar?) then
      ref.replace oldHash depTrace.hash ltar.descr (mod.platformIndependent.getD false)
    promotedModules.atomically (m := BaseIO) (modify (·.insert mod.name arts))
  return arts

/--
Another Lake process's promotion of the module, if the Lake cache entry of `depTrace`, the module's trace after the
promotion of its inputs (`Module.retrace`), has the service's record (`Module.promote` reads it under the input lock):
restores the entry's outputs over the module's files, writes the trace as a promotion does, with that record, and ends
the promotion as `Module.promote` does (`Module.notePromoted`).
-/
def Module.restorePromoted? (mod : Module) (presetup : ModulePreSetup) (inputHash : Hash)
    (depTrace : BuildTrace) : JobM (Option ModuleService) := do
  let out? ← try (← getLakeCache).readOutputs? mod.pkg.cacheScope depTrace.hash catch e => do
    dropLogFrom e
    pure none
  let some out := out? | return none
  let some record := out.remote? | return none
  let arts? ← try some <$> resolveModuleOutputArtifacts (.ofData out.data) catch e => do
    dropLogFrom e
    pure none
  let some arts := arts? | return none
  mod.checkSourceUnchanged presetup
  let (arts, hadLtar) ← mod.withInputPublication depTrace.hash fun current => do
    mod.checkSourceUnchanged presetup (mtimeOnly := true)
    let log := match current with
      | .ok data => if data.depHash == inputHash || data.depHash == depTrace.hash then data.log else out.log?.getD {}
      | _ => out.log?.getD {}
    let hadLtar ← mod.ltarFile.pathExists
    let arts ← mod.restoreAllArtifacts arts (beforePublish := do
      mod.checkSourceUnchanged presetup
      removeFileIfExists mod.traceFile)
    mod.removeObsoleteArtifacts arts
    writeBuildTrace mod.traceFile depTrace (toJson arts.descrs) log (remote? := some record)
    removeFileIfExists (mod.traceFile.addExtension "nobuild")
    return (arts, hadLtar)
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
  let nonModule := !isModule
  let mut info := ModuleImportInfo.nil modName
  let mut changed := false
  for imp in imports do
    -- The first module of the name, as `fetchImportInfo` takes it
    let some mod := imp.module? | continue
    match ← expInfo? mod with
    | some expInfo =>
      changed := true
      info := info.addImport nonModule imp.toImport expInfo
    | none =>
      info := info.addImport nonModule imp.toImport (← awaitBuilt mod.name.toString (← mod.metaExportInfo.fetch))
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
build's jobs hashed (`promotedImportInfo?`, `Module.promotedLibTrace?`). A request whose
promoted inputs cannot be traced cannot publish outputs under the pre-promotion hash.
-/
def Module.retrace (mod : Module) (presetup : ModulePreSetup) (s : RemoteSession) : JobM BuildTrace := do
  let retrace : ExceptT String JobM BuildTrace := do
    let promoted ← promotedModules.atomically (m := BaseIO) get
    -- Only the promotion of a transitive import changes the module's import info
    let importPromoted ← if promoted.isEmpty then pure false else do
      let imps ← awaitBuilt mod.name.toString (← mod.transImports.fetch)
      pure (imps.any (promoted.contains ·.name))
    let info? ← if importPromoted then
        (promotedImportInfo? promoted mod.name presetup.isModule presetup.directImports).run' {}
      else pure none
    let libTrace? ← mod.promotedLibTrace? presetup
    if info?.isNone && libTrace?.isNone then return presetup.trace
    let malformed := "its trace is not the one that its setup makes"
    -- `recFetchPreSetup` mixes the imports' trace into the first input of the module's trace, after the library's
    -- extra dependencies' trace, and the library trace is its second input
    let mut inputs := presetup.trace.inputs
    if let some info := info? then
      let some deps := inputs[0]? | throwThe String malformed
      let (built, _) ← (mixImportInfo mod.name presetup.isModule presetup.directImports fun _ => pure none).run' {}
      unless deps.inputs[1]?.map (·.hash) == some built.trace.hash do
        throwThe String "its imports' trace is not the one that its setup made"
      let some deps := deps.withInput? 1 info.trace | throwThe String malformed
      inputs := inputs.set! 0 deps
    if let some libTrace := libTrace? then
      inputs := inputs.set! 1 libTrace
    let some trace := presetup.trace.withInputs? inputs | throwThe String malformed
    return trace
  match ← retrace.run with
  | .ok trace => return s.mixTimeout trace
  | .error why => error s!"{mod.name}: could not trace its promoted inputs: {why}"

mutual

/--
The module's outputs as a service action takes them, found once in this process (`promoteOnce`): its job's outputs
with their service record if its trace has one that describes them (`Module.serviceRecordOf?`), else the outputs of
its promotion (`Module.promote`).
-/
partial def Module.serviceFor (mod : Module) (s : RemoteSession) : JobM (Except PromotionError ModuleService) :=
  promoteOnce modulePromotions mod.name do
    let some arts ← (← mod.elabArts.fetch).wait?
      | return .error (.failed s!"{mod.name}: its build failed")
    if let some record ← mod.serviceRecordOf? arts then
      return .ok {record}
    mod.promote s

/--
Promotes the module (see "Promotion of the inputs of service actions" in `Lake.Build.RemoteExec`): runs its own action
on the service, its imports and plugins promoted first (`Module.remoteRunRequest`, `remoteHead`), and materializes the
outputs over its files. The `.hash` files, the trace and the Lake cache entry (`recordRemoteOutputs`) then follow the
service's bytes, with the service's record, the trace and the entry under the hash of the module's inputs after their
promotion (`Module.retrace`); the old `.ltar` (packed from the old outputs), the usage records (which only a local
compile writes) and the trace of a `--no-build` run go, which also ends a kept lineage. When the old `.ltar` existed or
the build writes `-o` mappings, the archive is packed again from the promoted outputs, and the module's `-o` entry, which
its `irArts` job wrote before any promotion of the module (`trackOutputsIfEnabled`), becomes the hash of the trace
mapped to that archive (`Module.notePromoted`). The run, the materialize and the writes hold the input lock of the
module's input under the hash from before that promotion, which the module's build takes (`promotionRun`); under it, a
cache entry that has the service's record (another process promoted the module) is restored instead, with no request,
and leaves the same records (`Module.restorePromoted?`). The module's job wrote its one line already, and the promotion
replays none of Lean's messages and counts in no statistic. When the module's source changed since the build hashed it
(`Module.sourceChanged?`), the run may have read the new source, so the promotion fails with that message and writes
nothing.
-/
partial def Module.promote (mod : Module) (s : RemoteSession) : JobM (Except PromotionError ModuleService) := do
  let some presetup ← (← mod.presetup.fetch).wait?
    | return .error (.failed s!"{mod.name}: its setup failed")
  let msg (what : String) := s!"promoting {mod.name}: {what}"
  let inputHash := (s.mixTimeout presetup.trace).hash
  mod.withPinnedOutputStaging mod.stagedBuildFiles fun stage pins => do
  let requestDir := (stage mod.setupFile).parent.getD "."
  promotionRun s msg mod.pkg inputHash (mod.serviceRequest presetup s requestDir pins)
    (some (do mod.restorePromoted? presetup inputHash (← mod.retrace presetup s))) fun result => do
  if let some changed ← mod.sourceChanged? presetup then
    return .error (.failed (msg
      s!"{changed}; the promotion wrote nothing (build again to compile the current version)"))
  let outputFiles := mod.remoteOutputFiles
  let mut found := #[]
  for o in result.outputs do
    let some (_, ext, file) := outputFiles.find? (·.1 == o.rel)
      | return .error (.failed (msg s!"the build service returned an unexpected output {o.rel}"))
    found := found.push (ext, o.digest, file, o.executable)
  let materializeEpoch ← remoteEpoch
  if let .error e ← materializeFiles s materializeEpoch (found.map fun (_, d, file, x) => (d, stage file, x)) then
    return .error (.ofError e materializeEpoch (msg s!"materializing failed: {e.message}"))
  if let some changed ← mod.sourceChanged? presetup then
    return .error (.failed (msg changed))
  let (arts, useLocalFile) ← mod.prepareStagedRemoteOutputs stage presetup
  let record := RemoteExec.Record.ofOutputs result.action (found.map fun (ext, d, _, x) => (ext, d, x))
  let depTrace ← mod.retrace presetup s
  let commit (current : SavedTrace) : JobM (Except PromotionError (ModuleOutputArtifacts × Bool × Log)) := do
    if let some changed ← mod.sourceChanged? presetup then
      return .error (.failed (msg changed))
    let log := match current with
      | .ok data => if data.depHash == inputHash || data.depHash == depTrace.hash then data.log else {}
      | _ => {}
    let hadLtar ← mod.ltarFile.pathExists
    removeFileIfExists mod.traceFile
    let arts ← mod.publishStagedOutputs stage arts useLocalFile
    writeBuildTrace mod.traceFile depTrace (toJson arts.descrs) log (remote? := some record)
    removeFileIfExists (mod.traceFile.addExtension "nobuild")
    return .ok (arts, hadLtar, log)
  let published ← mod.withInputPublication depTrace.hash commit
  match published with
  | .error e => return .error e
  | .ok (arts, hadLtar, log) =>
    mod.recordRemoteOutputs depTrace.hash arts record log
    let arts ← mod.notePromoted depTrace hadLtar arts
    return .ok {record, promoted? := some arts}

/-- The `run` request of the module's action with its head (`remoteHead`, `Module.remoteRunRequest`), and each input
that it takes by digest with its local path. -/
partial def Module.serviceRequest (mod : Module) (presetup : ModulePreSetup) (s : RemoteSession)
    (dir : FilePath) (pins : ImportPinScope) :
    JobM (Except PromotionError (Json × Array (RemoteExec.Digest × FilePath))) := do
  match ← remoteHead presetup s with
  | .ok head => mod.remoteRunRequest presetup head s dir pins
  | .error e => return .error e

/--
The exact module-compile `run` request (contract C2.1): relative paths, `setup.json` inline, the toolchain as a
platform property, and the plugins and dynlibs of `head`. Workspace imports go in by path, using
the artifact descriptors of this build's jobs or their promotions. Returns the request and the
inputs that it takes by digest, each with its local path. It fails
when one of its names in the input root is absolute or has a `..` component (`checkInputRootNames`), which a
module's or a package's name can make.
-/
partial def Module.remoteRunRequest (mod : Module) (presetup : ModulePreSetup) (head : RemoteHead)
    (s : RemoteSession) (dir : FilePath) (pins : ImportPinScope) :
    JobM (Except PromotionError (Json × Array (RemoteExec.Digest × FilePath))) := do
  let setup ← mkModuleSetup mod presetup
  let mut promoted : NameMap (Module × ModuleOutputArtifacts) := {}
  for (n, _) in setup.importArts do
    let some imp ← findModule? n | continue
    match ← imp.serviceFor s with
    | .ok {promoted? := some arts, ..} =>
      let arts ← if arts.c?.isSome then pure arts else do
        let irArts ← (← imp.irArts.fetch).await
        pure {irArts with
          olean := arts.olean
          oleanServer? := arts.oleanServer?
          oleanPrivate? := arts.oleanPrivate?}
      promoted := promoted.insert n (imp, arts)
    | .ok _ => pure ()
    | .error e => return .error e
  let requestDir := dir / ("request" ++ (← uniqueTmpSuffix))
  let pinned ← pinImportArtifacts setup.importArts (requestDir / "imports") pins promoted
  let (importArts, importFiles) ← rewriteImportArts pinned
  let newSetup : ModuleSetup := {setup with
    importArts
    dynlibs := head.dynlibs.map FilePath.mk
    plugins := head.plugins.map fun p => Lean.Plugin.ofFilePath (FilePath.mk p)}
  let setupJson := (toJson newSetup).compress
  let srcRel := remoteSrcPath mod
  let oleanRel := remoteLibPath mod "olean"
  let ileanRel := remoteLibPath mod "ilean"
  let cRel := remoteIrPath mod "c"
  let bcRel := remoteIrPath mod "bc"
  let hasLLVM := Lean.Internal.hasLLVMBackend ()
  -- As `compileLeanModule` (`Build/Actions.lean`): code generation is postponed only for a module.
  let postpone := presetup.isModule && presetup.postponeCompile
  let mut argv := #[s!"{head.sysroot}/bin/lean"]
  argv := argv ++ mod.weakLeanArgs ++ mod.leanArgs
  argv := argv.push srcRel
  argv := argv ++ #["-o", oleanRel, "-i", ileanRel]
  unless postpone do
    argv := argv ++ #["-c", cRel]
  if hasLLVM then
    argv := argv ++ #["-b", bcRel]
  argv := argv ++ #["--setup", "setup.json", "--json"]
  let mut outs := #[oleanRel, ileanRel]
  if presetup.isModule then
    outs := outs ++ #[remoteLibPath mod "olean.server", remoteLibPath mod "olean.private"]
    unless postpone do
      outs := outs ++ #[remoteLibPath mod "ir.sig", remoteLibPath mod "ir"]
  unless postpone do
    outs := outs.push cRel
  if hasLLVM then
    outs := outs.push bcRel
  outs := outs.qsort (fun a b => compare a b == .lt)
  let source := requestDir / "source.lean"
  let contents ← mod.readBuildSource presetup
  createParentDirs source
  IO.FS.writeFile source contents
  let inputs := #[(source, srcRel)] ++ importFiles ++ head.inputFiles
  -- `LEAN_PATH` split as the service splits it: a key with `:` makes an entry of its own
  let names := inputs.map (·.2) ++ head.digestInputs.map (·.2.1) ++ outs ++ (head.leanPath.splitOn ":").toArray
  if let .error e := checkInputRootNames mod.name.toString names then
    return .error e
  let inputsJson := inputs.map (fun (path, rel) => remoteInputByPath rel path) ++
    head.digestInputs.map fun (_, rel, o) => remoteInputByDigest rel o
  let params := Json.mkObj [
    ("argv", (toJson argv : Json)),
    ("env", Json.mkObj [("LEAN_PATH", head.leanPath)]),
    ("workingDirectory", ""),
    ("inputs", Json.arr inputsJson),
    ("inputDirs", Json.arr #[]),
    ("files", Json.arr #[Json.mkObj [("rel", "setup.json"), ("contents", setupJson)]]),
    ("outputs", (toJson outs : Json)),
    ("platform", s.platformJson),
    ("timeoutSecs", (toJson s.cfg.timeoutSecs : Json)),
    ("mnemonic", "LeanModule"),
    ("target", mod.name.toString)]
  return .ok (params, head.digestInputs.map fun (file, _, o) => (o.digest, file))

end

/-- The outputs of a module that a service action made (`Module.buildRemote`): their artifacts, the
service's record of them, the module's line, and the trace of the module's inputs after the request promoted them
(`Module.retrace`). -/
structure RemoteBuild where
  arts : ModuleOutputArtifacts
  record : RemoteExec.Record
  outcome : RemoteOutcome
  depTrace : BuildTrace
  log : Log

instance : ToOutputJson RemoteBuild := ⟨(ToOutputJson.toOutputJson ·.arts)⟩

/--
The build action of `fetchRemote`: `run` the module's action, replay Lean's output and fail on a bad
exit, as a local compile does, then materialize the outputs and hash them, and compute the module's trace
again from its inputs after their promotion (`Module.retrace`). The request's imports and
plugins that have no service record are promoted first, and an input that the service lost is made
again (`runRetryingLost`). A request that answers `UNAVAILABLE`, or a promotion whose request does,
leaves through `remoteUnavailable`. The service's result counts once, when it is the
module's: before Lean's output fails the module (a compile that failed on the service was executed
there), once the outputs are here, or before `materialize` fails for another reason; not when the
fallback is about to compile the module instead. Each step sets the line the module writes if it
fails there (`outcome`).
-/
def Module.buildRemote (mod : Module) (presetup : ModulePreSetup) (s : RemoteSession)
    (outcome : IO.Ref RemoteOutcome) (why : IO.Ref (Option (String × Nat)))
    (saveTrace : RemoteBuild → JobM Unit) : JobM RemoteBuild := do
  let pos ← getLogPos
  outcome.set (.error "request")
  mod.withPinnedOutputStaging mod.stagedBuildFiles fun stage pins => do
  let requestDir := (stage mod.setupFile).parent.getD "."
  let (runEpoch, r) ← match ← runRetryingLost s (mod.serviceRequest presetup s requestDir pins) with
    | .ok r => pure r
    | .error e => e.leave s outcome why pos
  let result ← match r with
    | .ok r => pure r
    | .error e => leaveRunError s outcome why pos runEpoch mod.name.toString recordRemoteModule e
  let locMap := mod.remoteOutputFiles
  let found ← result.outputs.mapM fun o =>
    match locMap.find? (·.1 == o.rel) with
    | some (_, ext, path) => pure (ext, o.digest, path, o.executable)
    | none => do
      outcome.set ((RemoteOutcome.ofRun result #[]).asError "undeclared-output")
      error s!"the build service returned an unexpected output {o.rel} for {mod.name}"
  let run := RemoteOutcome.ofRun result (found.map fun (ext, d, _, _) => (ext, d))
  -- Replay the compile's output and fail on a bad exit, as a local compile does.
  let out : IO.Process.Output := {
    exitCode := (if result.exitCode < 0 then 255 else result.exitCode.toNat).toUInt32
    stdout := result.stdout, stderr := result.stderr}
  try
    withLogErrorPos <| logLeanOutput out (relPathFrom mod.pkg.dir presetup.srcFile)
  catch e =>
    recordRemoteModule result.cached
    outcome.set run
    throw e
  outcome.set (run.asError "materialize")
  materializeOrLeave s outcome why pos mod.name.toString recordRemoteModule result.cached
    (found.map fun (_, d, p, x) => (d, stage p, x))
  outcome.set (run.asError "source-changed")
  mod.checkSourceUnchanged presetup
  outcome.set (run.asError "materialize")
  let (arts, useLocalFile) ← mod.prepareStagedRemoteOutputs stage presetup
  let record := RemoteExec.Record.ofOutputs result.action (found.map fun (ext, d, _, x) => (ext, d, x))
  let depTrace ← mod.retrace presetup s
  let log := (← getLog).takeFrom pos
  outcome.set (run.asError "source-changed")
  mod.withInputPublication depTrace.hash fun _ => do
    mod.checkSourceUnchanged presetup
    outcome.set (run.asError "materialize")
    removeFileIfExists mod.traceFile
    let arts ← mod.publishStagedOutputs stage arts useLocalFile
    let built : RemoteBuild := {arts, record, outcome := run, depTrace, log}
    saveTrace built
    return built

/--
Fetch a module's outputs from the build service (contract C5.1): replay an up-to-date trace with no request, else
restore them from the local Lake cache with no request (`fromCache`), otherwise `run` the action (`buildRemote`), write
the trace and save the outputs to the local Lake cache when the package writes it (`recordRemoteOutputs`), both with the
service's record and under the hash of the module's inputs after the request promoted them (`Module.retrace`); its `-o`
entry takes that hash too (`serviceInputHashes`). Outputs with no service record go to the service instead of a replay
or a restore when `needRecord` says so (its comment states the rule). Returns `none` when the fallback `local` applies
(`useService`, `retryWhileUnavailable`): the caller then fetches the module on this machine (`fetchLocal`) and sets the
module's line. Every other path sets the line (`line`).
-/
def Module.fetchRemote (mod : Module) (presetup : ModulePreSetup) (s : RemoteSession) (line : ModuleLine)
    (savedTrace : SavedTrace)
    (fromCache : SavedTrace → (Option RemoteExec.Record → Bool → JobM Bool) → JobM (Option ModuleOutputArtifacts)) :
    JobM (Option ModuleOutputArtifacts) := do
  let depTrace ← getTrace
  let inputHash := depTrace.hash
  -- A replay or a restore that fails did not bring the outputs into the tree
  line.outcome.set (.error "materialize")
  -- Whether outputs go to the service, given the record of those that the caller would use and whether they come
  -- from an archive or carry its mark (`SavedTrace.fromArchive`, `fetchFromCache?`): with a record never; else, when
  -- the build uses the service, those, and with the usage cutoff on all others, whose setting is an input of the
  -- trace, so the build's setting is the outputs'.
  let cutoff ← usageCutoffEnabled
  let needsDecision (remote? : Option RemoteExec.Record) (fromArchive : Bool) :=
    remote?.isNone && (fromArchive || cutoff)
  let needRecord (remote? : Option RemoteExec.Record) (fromArchive : Bool) : JobM Bool := do
    if needsDecision remote? fromArchive then buildUsesService s else pure false
  let serviceRequired? ← if (savedTrace.forInput inputHash) matches .ok _ then do
      if needsDecision savedTrace.remote? savedTrace.fromArchive &&
          (← mod.checkArtifactsExist presetup.isModule presetup.postponeCompile) then
        some <$> buildUsesService s
      else pure none
    else pure none
  let (toService, replayed?) ← mod.withReplayLock fun current => do
    unless savedTrace matches .ok _ do return (false, none)
    let .ok data := current.forInput inputHash | return (false, none)
    unless ← mod.checkArtifactsExist presetup.isModule presetup.postponeCompile do
      return (false, none)
    if needsDecision current.remote? current.fromArchive then
      match serviceRequired? with
      | some false => pure ()
      | some true => return (true, none)
      | none => return (false, none)
    discard <| current.replayCachedIfUpToDate inputHash
    let arts ← mod.computeArtifacts presetup.isModule presetup.postponeCompile
      (descrs? := current.moduleOutputDescrs?)
    return (false, some (arts, data.remote?))
  if let some (arts, record?) := replayed? then
    line.outcome.set (.ofRecord "local-cache" record?)
    return some arts
  unless toService do
    line.found.set none
    if let some arts ← fromCache savedTrace needRecord then
      line.outcome.set ((← line.found.get).getD (.ofRecord "local-cache" none))
      return some arts
  -- Under `--no-build` the action fails before any request (`buildAction`): no `hello`, no wait.
  if (← getNoBuild) then
    line.outcome.set (.error "no-build")
  else if !(← useService s line.outcome) then
    return none
  let some b ← retryWhileUnavailable s line.outcome fun why =>
      buildActionWith depTrace mod.traceFile (mod.buildRemote presetup s line.outcome why)
        (remote? := (some ·.record)) (finalTrace := (·.depTrace))
    | return none
  line.outcome.set b.outcome
  serviceInputHashes.atomically (m := BaseIO) (modify (·.insert mod.name b.depTrace.hash))
  mod.recordRemoteOutputs b.depTrace.hash b.arts b.record b.log
  return some b.arts

end RemoteExec


/--
The outputs the saved trace describes (`descrs`) that are not in the build directory with the bytes recorded for
them, hashed as the cache hashes a module output (`computeBinFileHash`), each with the description recorded for it
(`none` if `descrs` describes no such output). With `sidecars`, the usage-cutoff records count as outputs too: the
pack (`.usepack`), or, for outputs described before packs, the `.usage`, `.resolved` and `.usekey`. Empty if every
output matches.
-/
def Module.outputMismatches (mod : Module) (isModule postponesCompile : Bool) (descrs : ModuleOutputDescrs)
    (sidecars := false) (stage : FilePath → FilePath := id) : JobM (Array (FilePath × Option ArtifactDescr)) := do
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
      match (← (computeBinFileHash (stage file)).toBaseIO) with
      | .ok hash => unless hash == descr.hash do mismatches := mismatches.push (file, some descr)
      | .error _ => mismatches := mismatches.push (file, some descr)
  return mismatches

/--
Keeps the module's outputs for a build that does not compile it, if each is still what the saved trace describes
(`descrs?`): with `cacheWith? = some useLocalFile`, saves them to the cache, checking each while saving
(`recacheOutputArtifacts?`); otherwise checks their bytes (`outputMismatches`). Either way the outputs keep the
lineage the trace records (`ModuleOutputDescrs.keptFrom?`), so kept outputs stay kept wherever they are recorded
next (a trace, a cache mapping, an `-o` entry). Returns `none` if the trace records no outputs or any output differs,
so that the caller builds. Every path that keeps outputs it then vouches for under a new input hash, or caches, goes
through here: an up-to-date replay that caches its outputs, a usage skip (`Module.skipOrBuild`), and a kept-module
check's accept (`acceptKept`). (Outputs restored from the usage index, which come from the cache, are checked as
they are restored, `Module.restoreFromUsageIndex?`.)
-/
def Module.keepOutputs? (mod : Module) (isModule postponesCompile : Bool) (descrs? : Option ModuleOutputDescrs)
    (cacheWith? : Option Bool) : JobM (Option ModuleOutputArtifacts) := do
  let some descrs := descrs? | return none
  match cacheWith? with
  | some useLocalFile => mod.recacheOutputArtifacts? isModule useLocalFile postponesCompile descrs
  | none =>
    unless (← mod.outputMismatches isModule postponesCompile descrs).isEmpty do return none
    some <$> mod.computeArtifacts isModule postponesCompile (descrs? := some descrs)


/--
Gives `arts` the `keptFrom?` that the module's trace file records: outputs described again from the
build directory lack it, while the trace written for them (by a compile, a kept-module check, or a
restore) records it.
-/
def Module.withSavedKeptFrom (mod : Module) (inputHash : Hash) (arts : ModuleOutputArtifacts) :
    JobM ModuleOutputArtifacts := do
  if arts.keptFrom?.isSome then return arts
  return {arts with keptFrom? := ((← readTraceFile mod.traceFile).forInput inputHash).keptFrom?}

/--
Extracts an archive into private paths before `publish` can touch the build directory. In service mode,
the staged trace keeps leantar's format and gains the archive mark (`BuildMetadata.fromArchive`).
-/
def Module.unpackLtar (self : Module) (ltar : FilePath) (inputHash : Hash)
    (publish : (FilePath → FilePath) → JobM α) (excludeKept := false)
    (recover : JobM Bool → JobM Bool := id) : JobM (Option α) := do
  -- Archive has no `depHash` (packed with `-s`); supply it via `-j -` JSON stdin.
  let input := Json.arr #[Json.mkObj [
    ("file", toJson ltar.toString),
    ("hash", toJson inputHash.hex)
  ]]
  self.withOutputStaging (self.stagedBuildFiles.push self.traceFile) fun stage => do
    let unpacked ← recover do
      let traceFile := stage self.traceFile
      let libDir := traceFile.parent.getD "."
      let irDir := (stage self.cFile).parent.getD "."
      let args := #["-C", libDir.toString, "-C", irDir.toString, "-x", "-j", "-"]
      withBuildSlot <| proc (quiet := true) (input? := input.compress) (lend := true)
        {cmd := (← getLeantar).toString, args}
      let contents ← IO.FS.readFile traceFile
      if excludeKept && (← readTraceFile traceFile).keptFrom?.isSome then return false
      for file in #[self.ileanFile, self.oleanFile] do
        unless ← (stage file).pathExists do error s!"{ltar}: does not contain {file}"
      if (← getLakeEnv).remoteExec?.isSome then
        if let .ok trace@(.obj _) := Json.parse contents then
          IO.FS.writeFile traceFile (trace.setObjVal! "fromArchive" true).pretty
      return true
    if unpacked then some <$> publish stage else pure none

def Module.publishUnpackedLtar (self : Module) (stage : FilePath → FilePath)
    (clearMissingRecords := false) (archive? : Option Artifact := none)
    (keepTrace := false) : JobM Unit := do
  let records := #[self.usepackFile, self.usageFile, self.resolvedFile, self.usekeyFile]
  let files := #[self.oleanServerFile, self.oleanPrivateFile, self.irSigFile, self.irFile,
    self.cFile, self.bcFile, self.ileanFile, self.oleanFile]
  unless keepTrace do removeFileIfExists self.traceFile
  removeStamp self.outputsStampFile self.name.toString
  for file in records ++ files do
    if ← (stage file).pathExists then
      clearFileHash file
      publishStagedFile (stage file) file
    else if clearMissingRecords || !records.contains file then
      removeOutputFile file
  if let some archive := archive? then
    discard <| publishStagedArtifact self.ltarFile (stage self.ltarFile) archive
      (useLocalFile := true) (linkCache := false)
  else if clearMissingRecords then
    removeOutputFile self.ltarFile
  unless keepTrace do publishStagedFile (stage self.traceFile) self.traceFile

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



def packUsageRecords (pack usage resolved : FilePath) (usekey? : Option ByteArray) : IO Unit := do
  let usage? ← readIfExists usage
  let resolved? ← readIfExists resolved
  if usekey?.isNone && usage?.isNone && resolved?.isNone then return
  UsagePack.write pack usekey? usage? resolved?
where
  readIfExists (file : FilePath) : IO (Option ByteArray) := do
    match (← (IO.FS.readBinFile file).toBaseIO) with
    | .ok bytes => return some bytes
    | .error (.noFileOrDirectory ..) => return none
    | .error e => throw e

/--
Compiles the module. `setup?` is its `ModuleSetup` if the caller already computed it
(`Module.skipOrBuild`); otherwise it is computed here. Only with usage cutoff enabled does Lean
record usage (`--usage`: digests in the `.olean`, the `.usage` and the `.resolved`) and Lake make the `.usekey`; Lake
then packs the three into the module's `.usepack`. The `modsysHash` the
key compares with the closure's after the compile is taken from `hashes?`, the module's decision before the compile
(`Module.skipOrBuild`), if given: the files it hashed were read before the compile, which makes the comparison
stricter (`usekeyBefore`).
-/
def Module.buildLean
  (mod : Module) (presetup : ModulePreSetup) (setup? : Option ModuleSetup := none)
  (hashes? : Option ContentHashes := none) (cacheWith? : Option Bool := none)
: JobM ModuleOutputArtifacts := do
  let depTrace ← getTrace
  letI : ToOutputJson ModuleOutputArtifacts := ⟨(toJson ·.descrs.withoutRecords)⟩
  buildActionWith depTrace mod.traceFile (localHash? := some presetup.localTrace.hash) fun saveTrace => do
  let usage ← usageCutoffEnabled
  let relSrcFile := relPathFrom mod.pkg.dir presetup.srcFile
  let setup ← setup?.getDM (mkModuleSetup mod presetup)
  let outputPaths := mod.mkArtifacts presetup.srcFile presetup.isModule
  let leanPath ← getLeanPath
  withLeanOutputArgs (mod.weakLeanArgs ++ mod.leanArgs)
      (excludeRoots := mod.pkg.leanLibDir :: (← getAugmentedLeanPath)) fun args =>
  mod.withPinnedOutputStaging mod.stagedBuildFiles fun stage pins => do
    let importsDir := (stage mod.setupFile).parent.getD "." / "imports"
    let importArts ← pinImportArtifacts setup.importArts importsDir pins
    let compilerSetup := {setup with importArts}
    let before? ← if usage then some <$> usekeyBefore setup.importArts hashes? else pure none
    let args := if usage then args.push s!"--usage={stage mod.usageFile}" else args
    withJobBuildSlot do
      mod.checkSourceUnchanged presetup (mtimeOnly := true)
      let contents ← mod.readBuildSource presetup
      compileLeanModuleTo presetup.srcFile relSrcFile compilerSetup mod.setupFile
        (stage mod.setupFile) (stageModuleOutputs outputPaths stage) args
        leanPath (← getLean) (takeSlot := false) (source? := some contents)
    mod.checkSourceUnchanged presetup
    IO.FS.writeFile (stage mod.setupFile) (toJson setup).pretty
    let olean? ← if usage then some <$> IO.FS.readBinFile (stage mod.oleanFile) else pure none
    if let some (modsysBefore, untrustedBefore?) := before? then
      -- The sidecars live beside the logical artifacts. Bind their module-system hash to the
      -- files the compiler read before recording a key from those sidecars.
      let pinnedModsys ← modsysHash (← ContentHashes.new) importArts
      let key? ← if pinnedModsys == modsysBefore then
        mod.writeUsekey presetup setup.importArts modsysBefore untrustedBefore?
          (olean?.map ModuleUsage.fileDigestOfBytes) (inputHash? := some depTrace.hash)
          (usageFile := stage mod.usageFile)
      else pure none
      packUsageRecords (stage mod.usepackFile) (stage mod.usageFile) (stage mod.resolvedFile) key?
    let arts ← mod.prepareStagedOutputs stage setup.isModule presetup.postponeCompile cacheWith?.isSome
      (olean?.map Hash.ofByteArray)
    mod.publishBuiltOutputs presetup stage arts (cacheWith?.getD true) depTrace.hash saveTrace

/--
Reads a usage-index file (`Cache.writeUsageIndex`): the module outputs it records and the log of their compile, or
`none` if it cannot be read or parsed (e.g., another process removed it).
-/
def readUsageIndexEntry? (file : FilePath) : BaseIO (Option (ModuleOutputDescrs × Log)) := do
  let .ok contents ← (IO.FS.readFile file).toBaseIO | return none
  let .ok (out : CacheOutput) := Json.parse contents >>= fromJson? | return none
  let .ok descrs := ModuleOutputDescrs.fromJson? out.data | return none
  return some (descrs, out.log?.getD {})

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
name (`usageIndexName`), its outputs in the cache and the log of its compile; the first one `accept` takes
ends the lookup. A candidate whose outputs a kept-module check accepted (`ModuleOutputDescrs.keptFrom?`) is offered
only if no compile passes: a compile of the same `.olean` passes whenever the kept outputs do, and a kept key makes
the module's importers distrust its digests (`importUsage?`). A candidate that cannot be read or resolved, that is a
module-system file's (`m`), that names no `.usage` or `.usekey`, or, unless `kept`, whose outputs were kept, is
skipped, and so is one whose cached files cannot be read during its check (e.g., another process removed an entry
after the resolve). A candidate whose check found its `.olean` is not the one its key records has that cache entry
checked (`checkUsageIndexEntry`).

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
    (hashes : ContentHashes) (kept : Bool)
    (accept : String → ModuleOutputArtifacts → Log → JobM (Option α)) :
    JobM (Option α) := do
  let candidates ← (← getLakeCache).usageCandidates mod.pkg.cacheScope presetup.localTrace.hash
  if candidates.isEmpty then return none
  -- The views this lookup added, with wall and current-thread CPU nanoseconds spent reading them
  let views ← IO.mkRef ((0, 0, 0) : Nat × Nat × Nat)
  let memo ← IO.mkRef ({} : UsageMemo)
  let headerRejected ← IO.mkRef 0
  let boundBefore := (← hashes.imports.get).size
  -- An importee as the module's decision bound it, if it did, else as the build's view of it
  let importee? (m : Name) : JobM (Option (Option ModuleUsage.Digest × UsageImport)) := do
    if let some read := (← hashes.imports.get)[m]? then
      let .ok (some (olean, imp)) := read.2 | return none
      if (importArts.find? m).any (·.oleanServer?.isSome) then return some (none, imp)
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
      JobM (Option (ModuleOutputArtifacts × Log × UsageFiles × ModuleUsage.Digest) × Bool) := do
    if ← headerRejects (Cache.usageIndexCompactFile file) (← memo.get) then
      headerRejected.modify (· + 1)
      return (none, true)
    let some (descrs, log) ← readUsageIndexEntry? file | return (none, false)
    if descrs.isModule || (!kept && descrs.keptFrom?.isSome) then return (none, false)
    let arts? : Option ModuleOutputArtifacts ← id do
      try
        return some (← descrs.resolve none none)
      catch e =>
        dropLogFrom e
        return none
    let some arts := arts? | return (none, false)
    let (some usage, some usekey) := (arts.usagePath?, arts.usekeyPath?) | return (none, false)
    match (← usagePrefilter presetup importArts hashes importee? usekey usage
        (Cache.usageIndexCompactFile file) memo) with
    | .key => return (none, false)
    | .usage => return (none, true)
    | .passed keyOlean =>
      return (some (arts, log, {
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
  -- Kept outputs that passed, in the order they passed, offered once no compile has been taken
  let mut keptPassed : Array (String × ModuleOutputArtifacts × Log × Nat) := #[]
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
    let some (arts, log, files, keyOlean) := passed? | continue
    checked := checked + 1
    let checkCpuStart ← IO.threadCpuNanosNow
    let verdict ← id do
      try
        mod.usageVerdict presetup importArts hashes files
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
    if arts.keptFrom?.isSome then
      keptPassed := keptPassed.push (name, arts, log, rank)
      continue
    if let some result ← accept name arts log then
      logVerbose s!"usage index: restored {name} \
        ({← stats parsed checked prefilterNs prefilterCpuNs checkNs checkCpuNs}) at rank {rank}"
      return some result
  for (name, arts, log, keptRank) in keptPassed do
    if let some result ← accept name arts log then
      logVerbose s!"usage index: restored {name} \
        ({← stats parsed checked prefilterNs prefilterCpuNs checkNs checkCpuNs}) at rank {keptRank}"
      return some result
  logVerbose s!"usage index: no match \
    ({← stats parsed checked prefilterNs prefilterCpuNs checkNs checkCpuNs})"
  return none

/--
Restores the outputs of a compile of the module that the usage index offers (`Module.lookupUsageIndex`), when its
build missed the cache by input hash, instead of compiling it: a candidate that passes the usage cutoff's check
against the module's current imports (`importArts`, in `hashes`, the module's decision), the most recent compile
before any kept outputs, replaces the module's outputs and trace after checking the staged files, sidecars
included, against their descriptors. A file that does not match has its cache entry checked (`checkUsageIndexEntry`).
A failed check or restore takes the next candidate. Outputs a kept-module check accepted keep that lineage
(`ModuleOutputDescrs.keptFrom?`); a module excluded from kept checks takes none of them. Fails, as a usage skip does,
if the module's source changed during the build (`Module.checkSourceUnchanged`). Replays the log of the restored
compile and writes the module's trace with it and `depTrace`, as a restore from the cache by input hash does
(`writeFetchTrace`), and returns the outputs, which are in the cache; the caller records them under the module's
input hash with that log.
-/
def Module.restoreFromUsageIndex? (mod : Module) (presetup : ModulePreSetup) (depTrace : BuildTrace)
    (importArts : NameMap ImportArtifacts) (hashes : ContentHashes) : JobM (Option ModuleOutputArtifacts) := do
  let kept := !(← getBuildContext).keptExclude.contains mod.name
  mod.lookupUsageIndex presetup importArts hashes kept fun name cached log => do
    mod.withOutputStaging mod.stagedBuildFiles fun stage => do
    let restored? : Option ModuleOutputArtifacts ← id do
      try
        some <$> mod.mapOutputArtifacts cached (fun file => stageRestoreArtifact (stage file))
      catch e =>
        let log ← takeLogFrom e
        logVerbose <| log.entries.foldl (s!"{·}\n- {·.message}") s!"usage index: could not restore {name}:"
        return none
    let some arts := restored? | return none
    let mismatches ← mod.outputMismatches presetup.isModule presetup.postponeCompile arts.descrs
      (sidecars := true) (stage := stage)
    unless mismatches.isEmpty do
      let cache ← getLakeCache
      for (_, descr?) in mismatches do
        if let some descr := descr? then
          discard <| checkUsageIndexEntry {descr, path := cache.artifactDir / descr.relPath, mtime := 0}
      return none
    mod.checkSourceUnchanged presetup
    some <$> mod.publishBuiltOutputs presetup stage arts true depTrace.hash fun arts =>
      writeFetchTrace mod.traceFile depTrace.hash
        (toJson {arts.descrs.withoutRecords with ltar? := none}) log
        (some presetup.localTrace.hash)

/--
Whether usage cutoff can apply to the module: cutoff is enabled, and the module is neither a module-system file nor
part of a `precompileModules` library. Such a module's compiles are recorded in the usage index
(`Module.indexUsage`), and a build that misses the cache by input hash looks them up.
-/
def Module.usageIndexApplies (mod : Module) (presetup : ModulePreSetup) : JobM Bool := do
  if presetup.isModule || mod.shouldPrecompile then return false
  usageCutoffEnabled

/--
Whether usage cutoff applies to the module: it can (`Module.usageIndexApplies`), and its artifacts exist.
-/
def Module.usageCutoffApplies (mod : Module) (presetup : ModulePreSetup) : JobM Bool := do
  unless (← mod.usageIndexApplies presetup) do return false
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
(`restore`), as a lookup requires, and usage
cutoff can apply to the module. The entry has no archive, and holds `log`, the log of the outputs' build, which a
lookup that restores them replays. With it goes the compact record of its `.usage` that the
pre-filter reads (`compactUsage?`), unless the index has a usable one already (`hasCompactUsage`: it has the current
format, decodes and was made from the `.usage` the key names). The entry is named by its dependency state
(`usageIndexName`); a record that is not usable is written again here.
-/
def Module.indexUsage (mod : Module) (presetup : ModulePreSetup) (arts : ModuleOutputArtifacts) (restore : Bool)
    (log : Log) : JobM Unit := do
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
  unless (← mod.usageIndexApplies presetup) do return
  let cache ← getLakeCache
  let name ← usageIndexName usekey keyHash
  let compact := Cache.usageIndexCompactFile <|
    cache.usageIndexFile mod.pkg.cacheScope presetup.localTrace.hash name
  let compact? ← id do
    let some usage := arts.usagePath? | return none
    let some usageArt := arts.usepack? <|> arts.usage? | return none
    -- the record of the `.usage` this process's compile parsed, if it did (`takeCompactUsage?`)
    let made? ← takeCompactUsage? usageArt.hash
    if (← hasCompactUsage compact usekey) then return none
    if let some made := made? then return made
    compactUsage? usage
  cache.writeUsageIndex mod.pkg.cacheScope presetup.localTrace.hash name
    (toJson {arts.descrs with ltar? := none}) log compact?

/-- `Module.skipOrBuild` before it gives back the decision's memory: when it returns, nothing holds the decision's
`ContentHashes`. -/
def Module.skipOrBuildCore (mod : Module) (presetup : ModulePreSetup) (savedTrace : SavedTrace)
    (depTrace : BuildTrace) (cacheWith? : Option Bool := none)
    (compile : Option (UsageVerdict × ModuleSetup) → ContentHashes → JobM (ModuleOutputArtifacts × Bool) :=
      fun d? hashes => return (← mod.buildLean presetup (d?.map (·.2)) hashes cacheWith?, cacheWith?.isSome)) :
    JobM ModuleOutputArtifacts := do
  let hashes ← ContentHashes.new
  let build (decided? : Option (UsageVerdict × ModuleSetup)) : JobM ModuleOutputArtifacts := do
    let (arts, cached) ← compile decided? hashes
    match cacheWith? with
    | some useLocalFile =>
      if cached then return arts
      let cached? ← mod.withPublicationLock do
        unless ((← readTraceFile mod.traceFile).forInput depTrace.hash) matches .ok _ do return none
        some <$> mod.cacheOutputArtifacts presetup.isModule useLocalFile presetup.postponeCompile
      if let some cached := cached? then return cached
      mod.checkImportSources
      error s!"{mod.name}: module outputs changed before they could be cached"
    | none => return arts
  let indexed := cacheWith? == some true && (← mod.usageIndexApplies presetup)
  let lookupOrBuild (decided : UsageVerdict × ModuleSetup) : JobM ModuleOutputArtifacts := do
    if indexed then
      if let some arts ← mod.restoreFromUsageIndex? presetup depTrace decided.2.importArts hashes then
        return arts
    build (some decided)
  -- Without a verdict of its own, the lookup's setup still goes to the compile
  let noVerdict (reason : String) : JobM ModuleOutputArtifacts := do
    if indexed then lookupOrBuild (.compile reason, ← mkModuleSetup mod presetup) else build none
  let .ok data := savedTrace | noVerdict "it has no trace"
  unless (← mod.usageCutoffApplies presetup) do return ← noVerdict "its outputs are missing"
  -- A trace usually names no sidecar, so a restore through it brought back none that the build directory lost: those
  -- come from the mapping of the input the trace records, before the decision reads them
  if cacheWith? == some true then
    if let some descrs := savedTrace.moduleOutputDescrs? then
      mod.withPublicationLock do
        if ((← readTraceFile mod.traceFile).forInput data.depHash) matches .ok _ then
          mod.restoreMissingSidecars data.depHash descrs.olean.hash
  let setup ← mkModuleSetup mod presetup
  let verdict ← mod.usageVerdict presetup setup.importArts hashes
  -- The decision, and the importees whose records it took
  if ← logsUsageCutoffRecords then
    let listed (ms : Array Name) :=
      String.intercalate "," (ms.map (·.toString) |>.qsort (fun a b => compare a b == .lt)).toList
    logVerbose s!"usage cutoff: decision {mod.name}"
    let imports := (← hashes.facts.get).toArray.map (·.1)
    unless imports.isEmpty do logVerbose s!"usage cutoff: decision {mod.name} fact imports {listed imports}"
    let arts := (← hashes.arts.get).toArray.map (·.1)
    unless arts.isEmpty do logVerbose s!"usage cutoff: decision {mod.name} fact arts {listed arts}"
  unless verdict matches .upToDate do return ← lookupOrBuild (verdict, setup)
  let keep := mod.keepOutputs? presetup.isModule presetup.postponeCompile savedTrace.moduleOutputDescrs? cacheWith?
  let kept? ← if (← getNoBuild) then do
      let arts? ← keep
      if arts?.isSome then mod.checkSourceUnchanged presetup
      pure arts?
    else do
      mod.checkSourceUnchanged presetup
      mod.withInputPublication depTrace.hash fun current => do
        let .ok current := current.forInput data.depHash | return none
        unless current.outputs? == data.outputs? do return none
        let some arts ← keep | return none
        mod.checkSourceUnchanged presetup
        writeBuildTrace mod.traceFile depTrace (data.outputs?.getD .null) data.log
          (some presetup.localTrace.hash)
        removeFileIfExists (mod.traceFile.addExtension "nobuild")
        return some arts
  let some arts := kept? | lookupOrBuild (.compile "its outputs are not what its trace describes", setup)
  updateAction .replay
  data.log.replay
  return arts

/--
Skips compiling a module whose trace is stale if usage cutoff applies to it
(`Module.usageCutoffApplies`), its verdict (`Module.usageVerdict`) is `upToDate`, and its outputs are still what
the saved trace describes (`Module.keepOutputs?`): replays its saved log and rewrites its trace with `depTrace`,
which vouches for those outputs under the new input hash. Otherwise, with a writable cache that restores artifacts
(`cacheWith? = some true`), restores a compile of the module the usage index offers that passes the same check
(`Module.restoreFromUsageIndex?`), if usage cutoff can apply to the module (`Module.usageIndexApplies`): its build
directory need not hold outputs. Otherwise, builds it with `compile`, passing the verdict
and the module setup the check computed, if the cutoff applies, and what the module's decision read
(`ContentHashes`). With `cacheWith? = some useLocalFile`, the outputs
it returns are in the cache: kept ones were checked while saving them (`recacheOutputArtifacts?`), as were outputs
`compile` reports it kept and cached (a kept-module check's accept), restored ones come from it, and built ones are
saved after the build.

Then, if usage cutoff can apply to the module, gives the thread's empty memory pages back
(`Lean.ModuleUsage.releaseThreadMemory`): a decision makes many short-lived maps and arrays, and the thread that made
them may wait long before it allocates again, while the build's task pool adds a thread for each blocking wait.
-/
def Module.skipOrBuild (mod : Module) (presetup : ModulePreSetup) (savedTrace : SavedTrace)
    (depTrace : BuildTrace) (cacheWith? : Option Bool := none)
    (compile : Option (UsageVerdict × ModuleSetup) → ContentHashes → JobM (ModuleOutputArtifacts × Bool) :=
      fun d? hashes => return (← mod.buildLean presetup (d?.map (·.2)) hashes, false)) :
    JobM ModuleOutputArtifacts := do
  let arts ← mod.skipOrBuildCore presetup savedTrace depTrace cacheWith? compile
  if ← mod.usageIndexApplies presetup then ModuleUsage.releaseThreadMemory
  return arts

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
build directory with the modification time that `mtime` gives for its position, and the
descriptions and files in that order.
-/
def Module.outputArtifacts (mod : Module) (descrs : ModuleOutputDescrs) (mtime : Nat → MTime) :
    ModuleOutputArtifacts × Array (ArtifactDescr × FilePath) := Id.run do
  let art (descr : ArtifactDescr) (path : FilePath) : StateM (Array (ArtifactDescr × FilePath)) Artifact :=
    modifyGet fun files =>
      ({descr, name := path.toString, path, mtime := mtime files.size}, files.push (descr, path))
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
  }

/--
The outputs stamp (`Module.outputsStampFile`) of the module's outputs that `descrs` describes, as
their files in the build directory are now (each file's device, inode, size and modification time),
and each file's description and metadata; or none if `ok` rejects a file or a file cannot be read.
-/
def Module.stampOutputFiles (mod : Module) (descrs : ModuleOutputDescrs)
    (ok : ArtifactDescr → IO.FS.Metadata → JobM Bool) :
    JobM (Option (String × Array (ArtifactDescr × IO.FS.Metadata))) := do
  let mut stamp := ""
  let mut files := #[]
  for (descr, path) in (mod.outputArtifacts descrs fun _ => default).2 do
    let .ok m ← path.metadata.toBaseIO | return none
    unless (← ok descr m) do return none
    stamp := stamp ++ s!"{descr.relPath} {m.device} {m.inode} {m.byteSize} {m.modified.sec} {m.modified.nsec}\n"
    files := files.push (descr, m)
  return some (stamp, files)

/-- Whether the file whose metadata is `m` is the artifact cache's entry of `descr` (the same device and inode). -/
def isCacheEntry (cache : Cache) (descr : ArtifactDescr) (m : IO.FS.Metadata) : BaseIO Bool := do
  let .ok e ← (cache.artifactDir / descr.relPath).metadata.toBaseIO | return false
  return m.device == e.device && m.inode == e.inode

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
-/
def Module.unchangedOutputs? (mod : Module) (savedTrace : SavedTrace) (inputHash : Hash) :
    JobM (Option ModuleOutputArtifacts) := do
  unless (← getTrustHash) do return none
  if (← Internal.getOutputsRef? mod.pkg).isSome then return none
  let .ok data := savedTrace | return none
  unless data.depHash == inputHash do return none
  let some descrs := savedTrace.moduleOutputDescrs? | return none
  -- Outputs that a kept-module check accepted take the full path, which applies the supersede rule to them
  if descrs.keptFrom?.isSome then return none
  let stamp? ← (← getStamps).find? mod.outputsStampFile mod.name.toString
  let some (now, files) ← mod.stampOutputFiles descrs (fun _ m => pure (m.numLinks ≥ 2)) | return none
  let cache ← getLakeCache
  unless (← (cache.outputsFile mod.pkg.cacheScope inputHash).pathExists) do return none
  if stamp? != some now then
    -- Without a matching stamp, a file is reused only if it is the cache entry its trace names itself
    -- (the same device and inode), which is what a stamp records; any other file takes the full path
    unless (← files.allM fun (descr, m) => isCacheEntry cache descr m) do return none
    unless (← getNoBuild) do
      setStamp mod.outputsStampFile mod.name.toString now
  -- The trace is current (checked above), so this replays its log
  discard <| savedTrace.replayCachedIfUpToDate inputHash
  let arts := (mod.outputArtifacts descrs fun i => files[i]?.map (·.2.modified) |>.getD default).1
  if arts.ltar?.isNone then
    if let some ltar ← mod.verifiedLocalLtar? then
      return some {arts with ltar? := some ltar}
  return some arts

/--
Records the module's outputs that its trace describes (those that `unchangedOutputs?` compares) in
its outputs stamp (in `Module.outputsStampFile`, set for a later write of the stamp queue:
`setStamp`) when each build-directory file is the artifact cache's entry (the same device and
inode). Otherwise, and under `--no-build`, it records no stamp for the module.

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
  if descrs.keptFrom?.isSome then return
  let cache ← getLakeCache
  let some (stamp, _) ← mod.stampOutputFiles descrs (fun descr m => isCacheEntry cache descr m) | return
  setStamp mod.outputsStampFile mod.name.toString stamp

/--
A kept-module check that runs without its compile's input lock (`withLock` in `fetchLocal`).
-/
structure KeptCheckRelock where
  /-- Runs the checker with the input lock released, and takes the lock again after it. -/
  unlocked : JobM KeptVerdict → JobM KeptVerdict
  /-- Under the lock, the outputs of the input that another Lake process cached, if any. -/
  reread : JobM (Option ModuleOutputArtifacts)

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
          -- Only a compile (a `.build` action) records its time: a skip, a cache restore and a kept-module
          -- check's accept (a `.check` action, which `buildAction` times too) record nothing.
          let ms := (← getThe JobState).buildTime - before
          if (← compiled) && ms > 0 then
            let imports := presetup.directImports.filterMap (·.module?.map (·.name))
            mt.record {name := mod.name, ms, imports}
        return .done (← adjustMTime arts mod.traceFile)
      | .wait wait => return .wait wait
  if let some line := line?.filter (·.log?.isSome) then mod.writeUnwrittenLine line job else return job
where
  /- Restores the module's outputs from the Lake cache, unless `needRecord` (`Module.fetchRemote`'s rule) answers
  `true` for the hit's service record and whether it is an archive or has the mark (`CacheHit.fromArchive`; an archive
  hit has no record): then it restores nothing, so that the caller builds the module. The trace of a restored entry,
  and the entry of an unpacked archive, keep the mark of the entry or of the unpacked trace (`Module.unpackLtar`). -/
  fetchFromCache? presetup savedTrace restoreAll (line? : Option ModuleLine) (inputHash? : Option Hash := none)
      (remoteRead := true) (needRecord : Option RemoteExec.Record → Bool → JobM Bool := fun _ _ => pure false) :
      JobM ModuleFetchState := do
    let buildInput := (← getTrace).hash
    let inputHash := inputHash?.getD buildInput
    -- An archive of this input that this process could not unpack is not tried again.
    if (← rejectedArchives.atomically (return (← get).contains (mod.archiveKey inputHash)) : Bool) then
      return .incomplete savedTrace none
    -- A module excluded from kept checks takes no kept outputs from the cache, and under `--no-build` it unpacks no
    -- archive to find out what it holds: it just needs a build, and no output changes.
    if (← isKeptExcluded) then
      if let some out ← cachedOutputs? inputHash then
        if (out.getObjVal? "kf").isOk || ((← getNoBuild) && !(out.getObjVal? "o").isOk) then
          return .incomplete savedTrace none
    let some (hit : CacheHit ModuleOutputs) ←
      getArtifacts? inputHash savedTrace mod.pkg mod.name.toString (some presetup.srcHash) remoteRead
      | return .incomplete savedTrace none
    let archive := hit.arts matches .ltar ..
    if (← needRecord (if archive then none else hit.remote?) (archive || hit.fromArchive)) then
      return .incomplete savedTrace none
    match hit.arts with
    | .ltar ltar records =>
      updateAction .unpack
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
      let recover (unpack : JobM Bool) : JobM Bool := do
        try unpack catch e =>
          mod.rejectArchive inputHash ltar.path witness? (← takeLogFrom e)
          return false
      let restored? ← try
        mod.unpackLtar (witness?.getD ltar.path) inputHash (excludeKept := ← isKeptExcluded)
            (recover := recover) fun stage =>
          restoreArchive presetup restoreAll line? inputHash buildInput hit.fromRemoteCache ltar records stage
      finally
        if let some witness := witness? then discard <| (removeFileIfExists witness).toBaseIO
      return restored?.getD (.incomplete .missing none)
    | .arts arts => mod.withInputPublication inputHash fun current => do
      -- An alias is only a candidate previous build. Leave an already current build in place.
      if inputHash != buildInput && ((current.forInput buildInput) matches .ok _) then
        return .incomplete current none
      mod.checkSourceUnchanged presetup (mtimeOnly := true)
      let trace := current.forInput inputHash
      let sameOutputs := trace.moduleOutputDescrs?.any fun descrs =>
        toJson {descrs.withoutRecords with ltar? := none} ==
          toJson {arts.descrs.withoutRecords with ltar? := none}
      let replayed ← if sameOutputs then trace.replayCachedIfUpToDate inputHash else pure false
      let arts ← mod.restoreAllArtifacts arts restoreAll (replacePresent := !replayed)
        (beforePublish := do
          mod.checkSourceUnchanged presetup
          unless replayed do removeFileIfExists mod.traceFile)
      unless replayed do
        mod.removeObsoleteArtifacts arts
        writeFetchTrace mod.traceFile inputHash
          (toJson arts.descrs.withoutRecords) hit.log
          (if inputHash?.isNone then some presetup.localTrace.hash else none) (remote? := hit.remote?)
          (fromArchive := hit.fromArchive)
      ModuleLine.noteFound line? hit.remote? hit.fromRemoteCache
      if arts.ltar?.isNone then
        if let some ltar ← mod.verifiedLocalLtar? then
          return .complete {arts with ltar? := some ltar}
      return .complete arts
  restoreArchive (presetup : ModulePreSetup) (restoreAll : Bool) (line? : Option ModuleLine)
      (inputHash buildInput : Hash) (fromRemoteCache : Bool) (ltar : Artifact) (records : UsageRecords)
      (stage : FilePath → FilePath) : JobM ModuleFetchState := do
    let unpackedTrace ← readTraceFile (stage mod.traceFile)
    let arts? : Option ModuleOutputArtifacts ← getArtifactsUsingTrace? inputHash unpackedTrace mod.pkg
    let archive? := if restoreAll || arts?.isSome then some ltar else none
    if let some arts := arts? then
      discard <| mod.mapOutputArtifacts {arts with ltar? := none} fun file art =>
        stageRestoreArtifact (stage file) art
    if let some archive := archive? then discard <| stageRestoreArtifact (stage mod.ltarFile) archive
    let sidecars := #[(mod.usepackFile, records.usepack?), (mod.usageFile, records.usage?),
      (mod.resolvedFile, records.resolved?), (mod.usekeyFile, records.usekey?)]
    for (file, art?) in sidecars do
      if let some art := art? then discard <| stageRestoreArtifact (stage file) art
    if (← usageCutoffEnabled) && sidecars.all (·.2.isNone) then
      if let some recorded ← usekeyInputHash? (stage mod.usekeyFile) then
        if recorded != inputHash then
          for (file, _) in sidecars do removeFileIfExists (stage file)
    mod.withInputPublication inputHash fun current => do
      if inputHash != buildInput && ((current.forInput buildInput) matches .ok _) then
        return .incomplete current none
      mod.checkSourceUnchanged presetup
      let current := current.forInput inputHash
      let normalized (descr : ModuleOutputDescrs) :=
        toJson {descr.withoutRecords with ltar? := none}
      let keepTrace := match current.moduleOutputDescrs?, unpackedTrace.moduleOutputDescrs? with
        | some a, some b => normalized a == normalized b
        | _, _ => false
      mod.publishUnpackedLtar stage (clearMissingRecords := true) (archive? := archive?)
        (keepTrace := keepTrace)
      let savedTrace := if keepTrace then current else unpackedTrace
      ModuleLine.noteFound line? savedTrace.remote? fromRemoteCache
      if let some arts := arts? then
        savedTrace.log.replay
        let arts ← mod.mapOutputArtifacts {arts with ltar? := some ltar} fun file art =>
          pure (art.useLocalFile file)
        if (← mod.pkg.isArtifactCacheWritable) then
          let keptFrom? := arts.keptFrom?
          let arts ← mod.cacheOutputArtifacts presetup.isModule restoreAll presetup.postponeCompile
          let arts := {arts with keptFrom?}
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
        let ltar := if restoreAll then ltar.useLocalFile mod.ltarFile else ltar
        return .incomplete savedTrace (some ltar)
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
    unless (← mod.usageIndexApplies presetup) do return ← skip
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
    return (.missing, none, none)
  /-
  Queues the alias of the module's outputs `arts`, which this build kept for the input `inputHash`
  without compiling them (a usage skip or a restore from the usage index): the input hash of the
  compile that made them, which their `.usekey` records (`usekeyInputHash?`). Outputs that a
  kept-module check accepted get none: they are not the compile of any input.
  -/
  queueKeptAlias (presetup : ModulePreSetup) (arts : ModuleOutputArtifacts) (inputHash : Hash) : JobM Unit := do
    unless (← getLakeEnv).remoteCacheAliases do return
    if arts.keptFrom?.isSome then return
    unless (← mod.usageIndexApplies presetup) do return
    let some usekey := arts.usekeyPath? | return
    let some compiledFor ← usekeyInputHash? usekey | return
    if compiledFor == inputHash then return
    queueRemoteAlias mod.pkg inputHash mod.name.toString presetup.srcHash compiledFor
  fromLocalCache (presetup : ModulePreSetup) (line : ModuleLine) (savedTrace : SavedTrace)
      (needRecord : Option RemoteExec.Record → Bool → JobM Bool) : JobM (Option ModuleOutputArtifacts) := do
    let restore? : Option Bool ←
      if (← mod.pkg.isArtifactCacheWritable) then some <$> mod.pkg.restoreAllArtifacts
      else if (← mod.pkg.isArtifactCacheReadable) then pure (some true)
      else pure none
    let some restore := restore? | return none
    match ← fetchFromCache? presetup savedTrace restore (some line) (remoteRead := false)
        (needRecord := needRecord) with
    | .complete arts => return some arts
    | .incomplete savedTrace (some ltar) =>
      -- An archive can contain every output without separate cache entries. Its trace and bytes
      -- must still verify before those unpacked outputs can be reused.
      let .ok data := savedTrace | return none
      let inputHash := (← getTrace).hash
      unless data.depHash == inputHash do return none
      let writable ← mod.pkg.isArtifactCacheWritable
      let cacheWith? := if writable then some restore else none
      let some arts ← mod.withPublicationLock do
          unless ((← readTraceFile mod.traceFile).forInput inputHash) matches .ok _ do return none
          mod.keepOutputs? presetup.isModule presetup.postponeCompile savedTrace.moduleOutputDescrs? cacheWith?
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
    let (savedTrace, setAside) ← reviewKept (← readTraceFile mod.traceFile)
    if setAside && (← getNoBuild) then
      line.outcome.set (.error "no-build")
      return .done (← mod.buildLean presetup)
    if let some arts ← mod.fetchRemote presetup s line savedTrace (fromLocalCache presetup line) then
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
        line.outcome.set ((← line.found.get).getD (.ofRecord "local-cache" none))
    return r
  fetchLocal (presetup : ModulePreSetup) (sawDone : Bool) (line? : Option ModuleLine) :
      JobM (ClaimLoop ModuleOutputArtifacts) := do
    -- Whether this call compiles the module (not an earlier action of the job it continues)
    let compiledHere ← trackBuilds
    let depTrace ← getTrace
    have : GetMTime Module := ⟨(·.getMTime presetup.isModule presetup.postponeCompile)⟩
    have : CheckExists Module := ⟨(·.checkExists presetup.isModule presetup.postponeCompile)⟩
    let (savedTrace, setAside) ← reviewKept (← readTraceFile mod.traceFile)
    -- Under `--no-build` (and `lake shake`), a set-aside module keeps its files and only reports
    -- that it needs a build: neither `--old`'s modification-time check nor the cache restores it.
    if setAside && (← getNoBuild) then
      return .done (← mod.buildLean presetup)
    if (← mod.pkg.isArtifactCacheWritable) then
      let restore ← mod.pkg.restoreAllArtifacts
      if restore && !setAside then
        let replayed? ← mod.withReplayLock fun current => do
          let (current, _) ← reviewKept current
          let arts? ← mod.unchangedOutputs? current depTrace.hash
          return arts?.map (·, current.remote?)
        if let some (arts, record?) := replayed? then
          ModuleLine.noteReplay line? record?
          return .done arts
      match (← fetchFromCache? presetup savedTrace restore line?) with
      | .complete arts =>
        if restore then mod.stampOutputs savedTrace depTrace.hash
        return .done arts
      | .incomplete savedTrace ltar? =>
        let (savedTrace, ltar?, alias?) ← aliasedPrevious? presetup savedTrace ltar? restore depTrace
        let logPos ← getLogPos
        let status ← if setAside then pure OutputStatus.outOfDate else
          savedTrace.replayIfUpToDate' (oldTrace := presetup.srcMTime) mod depTrace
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
            let (savedTrace, setAside) ← reviewKept (← readTraceFile mod.traceFile)
            let savedTrace := if setAside then .missing else savedTrace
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
          let current := (← readTraceFile mod.traceFile).forInput depTrace.hash
          let arts := {arts with keptFrom? := arts.keptFrom? <|> current.keptFrom?}
          -- An archive from the cache describes the mapping's outputs, which accepted ones are not.
          let arts := if arts.keptFrom?.isSome then arts else {arts with ltar? := arts.ltar? <|> ltar?}
          -- The trace holds the log of the action that produced the outputs (their replay, restore
          -- by input hash or from the usage index, unpack, kept-module check's accept or build), and
          -- their archive mark
          let log := current.log
          -- Queued before the local mapping is written: a build that finds the mapping never
          -- compiles (or queues) this input. After a crash between the two, the next build
          -- restores the outputs through the trace without queueing them, so they stay queued once.
          -- A queue line or a mapping would name artifacts that the cache does not hold. The supersede
          -- rule (`Cache.writeOutputsCore`) keeps accepted outputs until a source compile replaces them.
          unless arts.cacheSkipped do
            if (← compiledHere) then
              -- `lake cache push` packs the per-file outputs into the archive it uploads
              queueCompiledOutputs claim? mod.pkg depTrace.hash mod.name.toString
                (some presetup.srcHash) (toJson {arts.descrs with ltar? := none}) log
            else if skippedOrBuilt && alias?.isNone then
              queueKeptAlias presetup arts depTrace.hash
            (← getLakeCache).writeOutputs mod.pkg.cacheScope depTrace.hash arts.descrs (log := log)
              (fromArchive := current.fromArchive)
          mod.indexUsage presetup arts restore log
          return .done arts
        let uncacheable (ltar? : Option Artifact) : JobM (Option (ClaimLoop ModuleOutputArtifacts)) := do
          let replayed? ← mod.captureReplayedArtifacts? presetup fun current => do
            let sameInput := match savedTrace, current with
              | .ok a, .ok b => a.depHash == b.depHash
              | .ok _, _ | _, .ok _ => false
              | _, _ => true
            if sameInput then presetup.srcMTime.checkUpToDate mod else pure false
          return replayed?.map fun (arts, _) =>
            .done {arts with ltar? := arts.ltar? <|> ltar?}
        if !status.isUpToDate then
          -- Before it compiles, a build that writes the shared remote cache claims the input.
          -- While another build holds the claim, the job waits, then fetches again. `withLock`
          -- releases the input lock before the wait: the run after it takes the lock again.
          withLock fun savedTrace ltar? => do
            match ← claimInput mod.pkg depTrace.hash sawDone with
            | .wait wait => return .wait wait
            | .compile claim? =>
              withClaim claim? do
                -- Whether `reread` gave the outputs, in place of a compile
                let restored ← IO.mkRef false
                -- The checker's wait does not hold up another process's compile of the input; a
                -- compile after the check first reads the local cache again
                let relock : KeptCheckRelock := {
                  unlocked := fun check => do
                    let some lock ← held.swap none | check
                    lock.release
                    let verdict ← check
                    held.set (← acquireInputLock? mod.pkg.cacheScope depTrace.hash)
                    return verdict
                  reread := do
                    unless (← held.get).isSome do return none
                    match (← fetchFromCache? presetup savedTrace restore line? (remoteRead := false)) with
                    | .complete arts =>
                      restored.set true
                      return some arts
                    | .incomplete .. => return none
                }
                -- The outputs of a usage skip or build, already in the cache.
                let arts ← mod.skipOrBuild presetup savedTrace depTrace (cacheWith? := some restore)
                  (compile := checkOrBuild presetup savedTrace (some restore) (relock? := some relock))
                if (← restored.get) then
                  if restore then mod.stampOutputs savedTrace depTrace.hash
                  return .done arts
                if let some compiledFor := alias? then
                  -- The outputs are the alias's compile only if no other decision gave them: not a compile,
                  -- not the kept-module checker's accept, and not another compile from the usage index (each
                  -- compile's `.usekey` records its own input hash)
                  let usekeyInput? ← match arts.usekeyPath? with
                    | some usekey => usekeyInputHash? usekey
                    | none => pure none
                  if !(← compiledHere) && arts.keptFrom?.isNone && usekeyInput? == some compiledFor then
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
            let kept? ← withClaim none do
              unless status.isCacheable do return ← uncacheable ltar?
              let some arts ← mod.withReplayLock fun current => do
                  let (current, _) ← reviewKept (current.forInput depTrace.hash)
                  mod.keepOutputs? presetup.isModule presetup.postponeCompile
                    current.moduleOutputDescrs? (cacheWith? := some restore)
                | return none
              some <$> cacheOutputs arts ltar? none false
            if let some r := kept? then return r
          -- The unpack or rebuild and the caching count as a running compile (`withClaim`); the
          -- wait for the input lock does not
          withLock fun _ ltar? => withClaim none do
            -- Restoring from the archive stamps the trace with the current input hash, so only
            -- missing outputs after a verified hash match are restored
            let arts? ← if !exist && status == .hashUpToDate then
                unpackLocalLtar presetup depTrace.hash fun trace => do
                  let arts ← mod.cacheOutputArtifacts presetup.isModule restore presetup.postponeCompile
                  return {arts with keptFrom? := trace.keptFrom?}
              else pure none
            let arts ← arts?.getDM do
              mod.buildLean presetup (cacheWith? := if status.isCacheable then some restore else none)
            if status.isCacheable then
              cacheOutputs arts ltar? none false
            else
              return .done {arts with ltar? := arts.ltar? <|> ltar?}
    else .done <$> do
      let (status, replayed?, current) ← mod.withReplayLock fun current => do
        let (current, nowSetAside) ← reviewKept current
        if setAside || nowSetAside then return (OutputStatus.outOfDate, none, current)
        let status ← current.replayIfUpToDate' (oldTrace := presetup.srcMTime) mod depTrace
        let replayed? ← if status.isUpToDate then do
            if ← mod.checkArtifactsExist presetup.isModule presetup.postponeCompile then
              some <$> mod.computeArtifacts presetup.isModule presetup.postponeCompile
                (descrs? := current.moduleOutputDescrs?)
            else pure none
          else pure none
        return (status, replayed?, current)
      if let some arts := replayed? then
        ModuleLine.noteReplay line? current.remote?
        return arts
      if status.isUpToDate then
        -- As above: restore on a hash match and rebuild on a mtime match.
        if status == .hashUpToDate then
          let arts? ← unpackLocalLtar presetup depTrace.hash fun trace => do
            mod.computeArtifacts presetup.isModule presetup.postponeCompile
              (descrs? := trace.moduleOutputDescrs?)
          if let some arts := arts? then return arts
        mod.buildLean presetup
      else
        if (← mod.pkg.isArtifactCacheReadable) then
          match (← fetchFromCache? presetup current true line?) with
          | .complete arts =>
              return arts
          | .incomplete savedTrace ltar? =>
            unless setAside do
              let replayed? ← mod.captureReplayedArtifacts? presetup fun current => do
                let (current, excluded) ← reviewKept current
                if excluded then pure false else
                  current.replayIfUpToDate (oldTrace := presetup.srcMTime) mod depTrace
              if let some (arts, trace) := replayed? then
                ModuleLine.noteReplay line? trace.remote?
                return {arts with ltar? := arts.ltar? <|> ltar?}
            mod.skipOrBuild presetup savedTrace depTrace (compile := checkOrBuild presetup savedTrace none)
        else
          mod.skipOrBuild presetup current depTrace (compile := checkOrBuild presetup current none)
  isKeptExcluded : JobM Bool :=
    return (← getBuildContext).keptExclude.contains mod.name
  /-
  A saved trace of outputs that a kept-module check accepted is set aside so that neither hash nor
  modification-time checks replay it. The module is decided again when it is excluded from kept
  checks, or when the cache maps the same input to
  anything but accepted outputs, in any of the forms Lake writes or installs: outputs compiled from
  source, which replace the kept ones, or an archive (the `-o` and `lake cache add`/`get` form),
  whose own trace then decides the module's lineage when it is unpacked. Returns whether it set the
  trace aside; a `--no-build` build changes no output, and the module just needs a build.
  -/
  reviewKept (savedTrace : SavedTrace) : JobM (SavedTrace × Bool) := do
    unless savedTrace.keptFrom?.isSome do return (savedTrace, false)
    if (← isKeptExcluded) then return ← setAside
    let .ok data := savedTrace | return (savedTrace, false)
    unless data.depHash == (← getTrace).hash && (← mod.pkg.isArtifactCacheReadable) do
      return (savedTrace, false)
    let some out ← cachedOutputs? data.depHash | return (savedTrace, false)
    if (out.getObjVal? "kf").isOk then return (savedTrace, false)
    setAside
  setAside : JobM (SavedTrace × Bool) := pure (.missing, true)
  cachedOutputs? (inputHash : Hash) : JobM (Option Json) := do
    try
      return (← (← getLakeCache).readOutputs? mod.pkg.cacheScope inputHash).map (·.data)
    catch e =>
      dropLogFrom e
      return none
  /-
  Compiles the module (with its `ModuleSetup`, if the caller computed it), unless its existing
  outputs are a kept candidate (`keptCandidate?`) and the kept-module checker accepts them for the
  module's current imports. `Module.skipOrBuild` calls it for a module the usage cutoff does not skip,
  with the module's verdict when the cutoff applies, and what the module's decision read (`hashes`), which the
  compile takes its `modsysHash` from. With `cacheWith?`, accepted outputs are saved to
  the cache as a skip saves its outputs (`Module.keepOutputs?`). Returns the outputs and whether
  they were kept and cached. With `relock?`, the checker runs without the input lock, and a compile
  after the check is replaced by the outputs its `reread` gives, if any (which are in the cache).
  -/
  checkOrBuild (presetup : ModulePreSetup) (savedTrace : SavedTrace) (cacheWith? : Option Bool)
    (relock? : Option KeptCheckRelock := none)
    (decided? : Option (UsageVerdict × ModuleSetup)) (hashes : ContentHashes)
  : JobM (ModuleOutputArtifacts × Bool) := do
    if let some checker := (← getBuildContext).keptChecker? then
      if let some (data, descrs, setup) ← keptCandidate? presetup savedTrace decided? then
        let cwd ← IO.currentDir
        let abs (f : FilePath) := if f.isAbsolute then f else cwd / f
        let check : JobM KeptVerdict :=
          checker.check mod.name (abs mod.oleanFile) (abs presetup.srcFile) (toJson setup)
        let verdict ← match relock? with
          | some relock => relock.unlocked check
          | none => check
        let mut why := ""
        match verdict with
        | .accepted hash =>
          if hash != descrs.olean.hash then
            why := s!"the checker read an .olean with hash {hash}, \
              not {descrs.olean.hash} as recorded in the module's trace"
          else if let some arts ← acceptKept presetup setup data descrs cacheWith? then
            return (arts, cacheWith?.isSome)
          else
            why := "the module's outputs changed while the checker checked them"
        | .rejected reason =>
          why := reason
        if let some relock := relock? then
          if let some arts ← relock.reread then
            return (arts, true)
        logInfo s!"kept-module check: {why}; compiling"
    return (← mod.buildLean presetup (decided?.map (·.2)) hashes cacheWith?, cacheWith?.isSome)
  /-
  The saved trace, its output descriptions and the module's setup if the module's existing outputs
  may be kept for its current input: they were produced from the same local inputs
  (`ModulePreSetup.localTrace`), so only the module's imports differ, the files are the ones the
  trace describes (`Module.outputMismatches`, as for a skip), and the usage cutoff's verdict is
  `recheck`. That verdict is the rule for kept modules: when the machinery the module used while
  elaborating is unchanged, re-checking its proofs is enough; when it changed, or the records cannot
  tell, the module compiles. Without the cutoff's verdict there is no candidate, nor are outputs whose
  local inputs differ only in the cutoff's setting (a build without the cutoff wrote them): the build
  says so. A `module` file, a module linked into a shared library (`precompileModules`), and a module
  excluded from kept checks are never candidates, nor is any module of a `--no-build` build.
  -/
  keptCandidate? (presetup : ModulePreSetup) (savedTrace : SavedTrace)
    (decided? : Option (UsageVerdict × ModuleSetup))
  : JobM (Option (BuildMetadata × ModuleOutputDescrs × ModuleSetup)) := do
    if (← getNoBuild) || presetup.isModule || mod.shouldPrecompile || (← isKeptExcluded) then
      return none
    let .ok data := savedTrace | return none
    let some descrs := savedTrace.moduleOutputDescrs? | return none
    unless data.localHash? == some presetup.localTrace.hash do
      -- an edited module's own change says why it compiles; a change of the setting alone does not
      if data.localHash? == some (presetup.localHashWithCutoff false) then
        logInfo "kept-module check: not asked: its outputs were built without the usage cutoff; \
          compiling"
      return none
    unless (← mod.outputMismatches presetup.isModule presetup.postponeCompile descrs).isEmpty do return none
    match decided? with
    | some (.recheck, setup) => return some (data, descrs, setup)
    | some (.compile reason, _) =>
      logInfo s!"kept-module check: not asked: {reason}; compiling"
      return none
    | _ => return none
  /-
  Records the module's existing outputs, which the kept-module checker accepted, as the outputs of
  its current input, if they still are what the trace describes: they go through the skip path's
  check (`Module.keepOutputs?`, which with `cacheWith?` also saves them to the cache), as the
  checker may have taken minutes. Returns `none` if they are not (the caller compiles). Their
  `.hash` files are rewritten from the trace's descriptions. The module's `.ltar` was packed with
  the previous trace, so it is removed. Its usage key is marked kept (`UsekeySidecar.kept`) before
  the outputs are saved: the `.usage` describes its constants as Lean compiled them, and a constant
  they mention may mean something new now, so its importers, here or after a restore from the cache,
  must not trust its digests (`importUsage?`). A key that cannot be read is removed instead. The key is
  rewritten where it is: in the module's pack (`Lake.UsagePack`), which is written again with its other parts, or,
  in a tree built before packs, in its own `.usekey` file.
  -/
  acceptKept (presetup : ModulePreSetup) (setup : ModuleSetup) (data : BuildMetadata)
    (descrs : ModuleOutputDescrs) (cacheWith? : Option Bool)
  : JobM (Option ModuleOutputArtifacts) := do
    let depTrace ← getTrace
    mod.withInputPublication depTrace.hash fun current => do
    let .ok current := current.forInput data.depHash | return none
    unless current.outputs? == data.outputs? do return none
    mod.checkSourceUnchanged presetup
    writeFileHash mod.oleanFile descrs.olean.hash
    writeFileHash mod.ileanFile descrs.ilean.hash
    if let some c := descrs.c? then writeFileHash mod.cFile c.hash
    if let some bc := descrs.bc? then writeFileHash mod.bcFile bc.hash
    removeFileIfExists mod.ltarFile
    clearFileHash mod.ltarFile
    if (← mod.usepackFile.pathExists) then
      let read (file : FilePath) : BaseIO (Option ByteArray) := do
        return (← (UsagePack.readSidecarBytes? file).toBaseIO).toOption.join
      let key? ← read mod.usekeyFile
      let usage? ← read mod.usageFile
      let resolved? ← read mod.resolvedFile
      let kept? : Option ByteArray := do
        let contents ← String.fromUTF8? (← key?)
        match Json.parse contents with
        | .ok key@(.obj _) => some (key.setObjVal! "kept" true).compress.toUTF8
        | _ => none
      -- under an artifact cache the pack is a read-only link: it is replaced, never written through
      if kept?.isSome || usage?.isSome || resolved?.isSome then
        UsagePack.write mod.usepackFile kept? usage? resolved?
      else
        removeFileIfExists mod.usepackFile
    else
      clearFileHash mod.usekeyFile
      let key? := (← (IO.FS.readFile mod.usekeyFile).toBaseIO).toOption
        |>.bind (fun text => (Json.parse text).toOption)
      if let some key@(.obj _) := key? then
        withStagedFile mod.usekeyFile fun tmp => do
          IO.FS.writeFile tmp (key.setObjVal! "kept" true).compress
          publishStagedFile tmp mod.usekeyFile
      else
        removeFileIfExists mod.usekeyFile
    match (← mod.keepOutputs? presetup.isModule presetup.postponeCompile (some descrs) cacheWith?) with
    | none =>
      mod.clearOutputHashes
      return none
    | some arts =>
      mod.checkSourceUnchanged presetup
      some <$> buildAction depTrace mod.traceFile (action := .check)
          (localHash? := some presetup.localTrace.hash) do
        data.log.replay
        createParentDirs mod.setupFile
        writeBinFileReplacing mod.setupFile (toJson setup).pretty.toUTF8
        return {arts with keptFrom? := descrs.keptFrom? <|> some data.depHash}
  -- A local archive carries its own trace. Verify its hash before restoring missing outputs.
  unpackLocalLtar (presetup : ModulePreSetup) (inputHash : Hash)
      (finish : SavedTrace → JobM ModuleOutputArtifacts) : JobM (Option ModuleOutputArtifacts) := do
    unless ← mod.ltarFile.pathExists do return none
    withStagedFile mod.ltarFile fun archive => do
      let expected? ← mod.withPublicationLock do
        unless ((← readTraceFile mod.traceFile).forInput inputHash) matches .ok _ do return none
        let .ok metadata ← mod.ltarFile.metadata.toBaseIO | return none
        stagePublishedFile mod.ltarFile archive
        return some (publicationFileIdentity metadata, ← Hash.load? (mod.ltarFile.toString ++ ".hash"))
      let some (identity, expected) := expected? | return none
      unless expected == some (← computeFileHash archive) do
        mod.withPublicationLock do
          let now := (← mod.ltarFile.metadata.toBaseIO).toOption.map publicationFileIdentity
          if now == some identity then removeOutputFile mod.ltarFile
        logWarning s!"{mod.ltarFile}: does not match the hash recorded when it was packed; rebuilding"
        return none
      let arts? ← mod.unpackLtar archive inputHash fun stage =>
        mod.withPublicationLock do
          unless ((← readTraceFile mod.traceFile).forInput inputHash) matches .ok _ do return none
          let now := (← mod.ltarFile.metadata.toBaseIO).toOption.map publicationFileIdentity
          unless now == some identity do return none
          mod.checkSourceUnchanged presetup (mtimeOnly := true)
          mod.publishUnpackedLtar stage
          let trace ← readTraceFile mod.traceFile
          some <$> finish trace
      return arts?.join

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
    let readReplay : JobM (Option ModuleOutputArtifacts × Option Hash) := do
      let elabTrace ← readTraceFile mod.traceFile
      let saved ← readTraceFile mod.irTraceFile
      let compatible := elabMatches elabTrace elabArts
      let outputsHere := mod.irSigFile.pathExists <&&> mod.cFile.pathExists
      let replayed? ← if compatible && (← outputsHere) then do
        if ← saved.replayIfUpToDate mod.irFile depTrace presetup.srcMTime then
          some <$> mod.computeIRArtifacts elabArts true (descrs? := saved.moduleOutputDescrs?)
        else pure none
      else pure none
      return (replayed?, traceInput? elabTrace)
    let (replayed?, elabHash) ← if ← getNoBuild then readReplay else mod.withPublicationLock readReplay
    let arts ← if let some arts := replayed? then pure arts else
        buildActionWith depTrace mod.irTraceFile fun saveTrace => do
        mod.withPinnedOutputStaging #[mod.irSetupFile, mod.irSigFile, mod.irFile, mod.cFile] fun stage pins => do
          let setup ← mkModuleSetup mod presetup
          let some oleanServer := elabArts.oleanServer? | error noServerOLeanError
          let some oleanPrivate := elabArts.oleanPrivate? | error noPrivateOLeanError
          let selfArts := ImportArtifacts.ofArrays #[#[elabArts.olean.path, oleanServer.path, oleanPrivate.path]]
          let importArts := setup.importArts.insert mod.name selfArts
          let importsDir := (stage mod.irSetupFile).parent.getD "." / "imports"
          let pinned ← pinImportArtifacts importArts importsDir pins
            (({} : NameMap (Module × ModuleOutputArtifacts)).insert mod.name (mod, elabArts))
          IO.FS.writeFile (stage mod.irSetupFile) (toJson {setup with importArts := pinned}).pretty
          compileLeanIRTo (stage mod.irSetupFile) (stage mod.irFile) (stage mod.cFile)
            (← getLeanPath) (← getLeanir)
          IO.FS.writeFile (stage mod.irSetupFile) (toJson {setup with importArts}).pretty
          mod.checkSourceUnchanged presetup
          let sig ← prepareStagedArtifact (stage mod.irSigFile) "ir.sig" false
          let ir ← prepareStagedArtifact (stage mod.irFile) "ir" false
          let c ← prepareStagedArtifact (stage mod.cFile) "c" false
          let published? ← mod.withInputPublication depTrace.hash (traceFile := mod.irTraceFile) fun _ => do
            mod.checkSourceUnchanged presetup
            let current ← readTraceFile mod.traceFile
            unless traceInput? current == elabHash && elabMatches current elabArts do return none
            removeFileIfExists mod.irTraceFile
            removeOutputFile mod.ltarFile
            let arts := {elabArts with
              irSig? := some (← publishStagedArtifact mod.irSigFile (stage mod.irSigFile) sig true)
              c? := some (← publishStagedArtifact mod.cFile (stage mod.cFile) c true)
              ir? := some (← publishStagedArtifact mod.irFile (stage mod.irFile) ir true)
              ltar? := none}
            publishStagedFile (stage mod.irSetupFile) mod.irSetupFile
            saveTrace arts
            return some arts
          if let some arts := published? then return arts
          mod.checkImportSources
          error s!"{mod.name}: module outputs changed during IR compilation"
    let arts ← adjustMTime arts mod.irTraceFile
    let arts ← trackOutputsIfEnabled jobHash arts
    return arts
where
  traceInput? : SavedTrace → Option Hash
    | .ok data => some data.depHash
    | _ => none
  elabMatches (elabTrace : SavedTrace) (arts : ModuleOutputArtifacts) : Bool :=
    match elabTrace.moduleOutputDescrs? with
    | some descrs => descrs.oleanParts.map (·.hash) == arts.descrs.oleanParts.map (·.hash)
    | none => true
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
  The entry of a module whose outputs a kept-module check accepted also carries their lineage
  (`{"l": <archive>, "kf": <hash>}`), so that a cache installing the file applies the supersede
  rule to it (`Cache.writeOutputsCore`). A later promotion of the module replaces the entry
  (`Module.promote`).
  -/
  trackOutputsIfEnabled (jobHash : Hash) arts : JobM ModuleOutputArtifacts := do
    if let some ref ← Internal.getOutputsRef? mod.pkg then
      let inputHash := (← serviceInputHashes.atomically (m := BaseIO) (return (← get).find? mod.name)).getD
        jobHash
      let (arts, ltar) ← id do
        if let some ltar := arts.ltar? then pure (arts, ltar) else
        let ltar ← mod.packLtar arts
        pure ({arts with ltar? := some ltar}, ltar)
      let entry := match arts.keptFrom? with
        | some hash => Json.mkObj [("l", toJson ltar.descr), ("kf", toJson hash)]
        | none => toJson ltar.descr
      ref.insert inputHash entry (mod.platformIndependent.getD false)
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
  let fileName := mod.relLeanFile.toString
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
  impInfoJob.bindM (sync := true) fun info => do
  impLibsJob.bindM (sync := true) fun impLibs => do
  externLibsJob.bindM (sync := true) fun externLibs => do
  dynlibsJob.bindM (sync := true) fun dynlibs => do
  pluginsJob.mapM fun plugins => do
    let {dynlibs, plugins} ← computeModuleDeps impLibs externLibs dynlibs plugins
    let transImpArts ← fetchTransImportArts directImports info.directArts !header.isModule
    return {
      name := mod.name
      package? := mod.pkg.id?
      isModule := header.isModule
      imports? := none
      importArts := transImpArts
      dynlibs := dynlibs.map (·.path)
      plugins := plugins.map (·.path)
      options := mod.serverOptions
    }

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
  impInfoJob.bindM (sync := true) fun info =>
  impLibsJob.bindM (sync := true) fun impLibs =>
  dynlibsJob.bindM (sync := true) fun dynlibs =>
  pluginsJob.bindM (sync := true) fun plugins =>
  externLibsJob.mapM fun externLibs => do
    let {dynlibs, plugins} ← computeModuleDeps impLibs externLibs dynlibs plugins
    let transImpArts ← fetchTransImportArts imports info.directArts !header.isModule
    return {
      name := `_unknown
      isModule := header.isModule
      imports? := none
      importArts := transImpArts
      dynlibs := dynlibs.map (·.path)
      plugins := plugins.map (·.path)
      options := leanOpts
    }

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
    let setupJob ← mod.setup.fetch
    setupJob.mapM (sync := true) fun setup => do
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
