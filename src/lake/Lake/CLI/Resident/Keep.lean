/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lake.Build.Index
public import Lake.Build.Run
public import Lake.Config.Workspace
import Lake.CLI.Resident.Dir
import Lake.Build.Job.Register
import Lake.Build.RemoteExec
import Lake.Build.RemoteStats
import Lake.Build.Module
import Lake.Build.CcIdentity
import Lake.Build.LinkRecord
import Lake.Build.StampStore
import Lake.Build.UsageCutoff
import Lake.Build.ModuleTimes
import Lake.Build.Infos
import Lake.Build.Facets
import Lake.Config.ExternLib
import Lake.Config.LeanExe
import Lake.Config.LeanLib
import Lake.Config.Module
import Lean.Data.Json
import Lean.Data.PersistentHashSet
import Std.Data.HashMap
import Std.Data.HashSet
import Std.Sync.Mutex
import Init.Data.Array.QSort
import Init.Data.String.Legacy
import Init.While

/-! # keepreuse2856: the kept results from Lake's own data (probe arm, LINUX-2856)

The probe arm `keepreuse2856` of plan task `predict-watch` (plan v104, "The watch and the kept results", rules 5 and 6;
it never lands on the branch). It has no inotify code and records no fetch and no checked file while a build runs.

- **The controller**, read once at the process's start: `N2856_KEEP_PARTS=off|store|all` (unset `all`);
  `N2856_KEEPREUSE=check|bypass` for `all` (unset `check`); `N2856_KEEPREUSE_LOG=<file>`, one JSON line per build
  (`keepIdle2856`); `N2856_KEEPREUSE_DROP=<path>`, a drop of the kept results at the start of a build where the path
  exists; `N2856_KEEPREUSE_KEYS=<prefix>`, the (facet, target) pairs of the kept and the not-kept keys at the start of
  each `all` build that holds kept results; `N2856_KEEP_WALK=units|rows` (unset `units`), the keep's walk of the rows
  (plan v126, rule 5, "How the keep walks the reach") or its reference; `N2856_KEEP_CLASSES=<file>`, one line of each
  unit that is not clean at the start of each `check` build that holds kept results; `N2856_SERVICE_DECISION=on`, the
  arm's read of a build's decision on the service answers that it uses the service (`serviceUses2856`);
  `N2856_HOOK_TIMES=on`, the calls and times of each record hook in the build's line (`hookSpans`);
  `N2856_HOOKS_OFF=<hooks>|all`, record hooks left unset in every build (an incomplete keep, only for their measure).
- **During a build** (`all`), what Lake already holds is tied to the key on top of the fetch's call stack: each job that
  `withRegisterJob` registers (`registerHook2856`), each `LAKE_REMOTE_EXEC_LOG` line, `remoteStats` change and native
  artifact of a key's job (`remoteLineHook2856`, `remoteStatHook2856`, `nativeHook2856`), each module's source identity
  as Lake's stat of it gave it (`sourceHook2856`), whether Lake's stat of a module's outputs found more links than
  Lake makes (`outputStatHook2856`), and each key whose outputs it took with no service record only because it did not
  use the service (`serviceHook2856`).
- **The keep** (`keepEnd2856`, after the `exit` frame, on the freeing task): keeps of the build's store the keys that
  rule 5 keeps, and for each unit (a module, or one key of a library, a package or an executable) that the build ran
  fills in the rows of `keepRows` against the store as the build left it, and stores the units its rows fetch (packed as
  indices), its seed reasons, its source's identity, its `linked` mark (with one `lstat` of each checked file that
  Lake's own stat did not count) and its `serviceMark`, and the registered jobs and records of its keys.
- **The start of a build** (`keepBegin2856`): a fallback (`first`, `drop`, `reload`, `options`, `env`) drops the kept
  results; else, in `check`, the `lstat` of each kept module's source, the C compiler's identity where a native key is
  kept, this build's decision on the service where a unit has a `serviceMark`, the dirty units from the seeds and the
  named sources by the stored edges, and the store as the kept store less the keys of the dirty units; in `bypass` and
  `store`, the kept store whole.
- **At the first store hit of a clean key** (`check`, `keepHitHook2856`), the registration walk: from that key, through
  the filled-in rows, each key it reaches for the first time in the build gets its kept registered jobs put back into
  the build's `registeredJobs` and its records written again.
-/

open System Lean

namespace Lake.Resident

/-! ## The controller -/

/-- keepreuse2856: the parts of the kept form that the process keeps (`N2856_KEEP_PARTS`). -/
inductive KeepParts2856 where
  | off
  | store
  | all
  deriving BEq, Inhabited

def KeepParts2856.name : KeepParts2856 → String
  | .off => "off"
  | .store => "store"
  | .all => "all"

/-- keepreuse2856: the start of an `all` build with kept results (`N2856_KEEPREUSE`). -/
inductive KeepMode2856 where
  | check
  | bypass
  deriving BEq, Inhabited

def KeepMode2856.name : KeepMode2856 → String
  | .check => "check"
  | .bypass => "bypass"

builtin_initialize keepParts2856 : KeepParts2856 ← do
  return match ← IO.getEnv "N2856_KEEP_PARTS" with
    | some "off" => .off
    | some "store" => .store
    | _ => .all

builtin_initialize keepMode2856 : KeepMode2856 ← do
  return match ← IO.getEnv "N2856_KEEPREUSE" with
    | some "bypass" => .bypass
    | _ => .check

builtin_initialize keepLog2856 : Option FilePath ← do
  return (← IO.getEnv "N2856_KEEPREUSE_LOG").map FilePath.mk

builtin_initialize keepDrop2856 : Option FilePath ← do
  return (← IO.getEnv "N2856_KEEPREUSE_DROP").map FilePath.mk

builtin_initialize keepKeys2856 : Option String ← IO.getEnv "N2856_KEEPREUSE_KEYS"

/-- `N2856_KEEP_WALK=rows`, read at the process's start: the reference walk of plan v126 (rule 5, "How the keep walks
the reach"): every unit that the build started with in the store and did not run is filled again at each keep, and no
chain ends at a unit's fill. Unset or `units`: that walk. -/
builtin_initialize keepWalkRows2856 : Bool ← (· == some "rows") <$> IO.getEnv "N2856_KEEP_WALK"

/-- `N2856_SERVICE_DECISION=on`, read at the process's start: the arm's read of a `check` build's decision on the
service (`serviceUses2856`) answers that the build uses the service, for a proof of the `service` seed where no service
is in use; Lake's own decision is unchanged. -/
builtin_initialize keepServiceDecision2856 : Bool ← (· == some "on") <$> IO.getEnv "N2856_SERVICE_DECISION"

/-- `N2856_KEEP_CLASSES=<file>`, read at the process's start: at each build's start with kept results, one line of each
unit that is not clean, with its key and every class that holds for it. -/
builtin_initialize keepClasses2856 : Option FilePath ← do
  return (← IO.getEnv "N2856_KEEP_CLASSES").map FilePath.mk

/-- The record hooks of an `all` build (`setRecordHooks2856`), by the names of `N2856_HOOKS_OFF` and of the line's
`hookSpans`. -/
def hookNames2856 : Array String := #["jobs", "lines", "stats", "natives", "sources", "outputs", "service"]

/-- `N2856_HOOK_TIMES=on`, read at the process's start: each record hook counts its calls in the build and their times
(`timedAtomically2856`). -/
builtin_initialize hookTimes2856 : Bool ← (· == some "on") <$> IO.getEnv "N2856_HOOK_TIMES"

/-- `N2856_HOOKS_OFF=<comma list of hookNames2856>|all`, read at the process's start: the record hooks left unset in
every build of the process, sorted. A name of no hook writes one line to standard error and exits 2. -/
builtin_initialize hooksOff2856 : Array String ← do
  let v := (← IO.getEnv "N2856_HOOKS_OFF").getD ""
  if v.isEmpty then return #[]
  let names := (v.splitOn ",").map (·.trimAscii.toString)
  for name in names do
    unless name == "all" || hookNames2856.contains name do
      let hooks := ", ".intercalate hookNames2856.toList
      IO.eprintln s!"lake: N2856_HOOKS_OFF names no record hook: {name.quote} (the hooks: {hooks}, or all)"
      IO.Process.exit 2
  return (hookNames2856.filter fun h => names.contains h || names.contains "all").qsort (· < ·)

/-- The build-cache branch of each dependency's `extraDep` key: whether its run fetched `optBuildCache`
(`Build/Package.lean:87-97, 125-134`), read at the keep of the build that ran it (`Build2856.keep`), and the kept
state's for the keys that a later build did not run. -/
builtin_initialize cacheBranch2856 : IO.Ref (PersistentHashMap BuildKey Bool) ← IO.mkRef {}

/-! ## The table (`keepRows`)

One row for each built-in facet of a module, a library, a package, an executable, an extern library, an input file and
an input directory (`Module.initFacetConfigs`, `Build/Module.lean:4586-4625`, and the others at `6a751467`). A row says
whether Lake memoizes the facet, whether its function registers a job, the records its jobs write, whether rule 5 never
keeps its keys (with the reason) and whether it is a module's link key. The keys that its function fetches, in Lake's
order and with Lake's own branch conditions, are `fillRow`'s, which fills a row in from the configuration and the
results in a store.
-/

/-- keepreuse2856: one row of the table. -/
structure KeepRow where
  facet : Name
  memoize : Bool := true
  registers : Bool := false
  records : Array String := #[]
  /-- The reason rule 5 never keeps the facet's keys, if it never does. -/
  never? : Option String := none
  /-- A module's link key (`linkInfoExport`, `linkInfoNoExport`, `dynlib`): a unit of its own (plan v108, rule 5, "The
  units"), not one of its module's unit. -/
  link : Bool := false

/-- keepreuse2856: the table, one row for each built-in facet. -/
def keepRows : Array KeepRow := #[
  -- Module facets (`Build/Module.lean`, `Build/Infos.lean`, `Build/Facets.lean`)
  {facet := Module.inputFacet, records := #["sourceIdentity"]},
  {facet := Module.leanFacet},
  {facet := Module.headerFacet},
  {facet := Module.importsFacet},
  {facet := Module.transImportsFacet},
  {facet := Module.precompileImportsFacet},
  {facet := Module.importInfoFacet},
  {facet := Module.presetupFacet},
  {facet := Module.setupFacet, registers := true,
   never? := some "reads a snapshot of the build store and the usage facts (Build/Module.lean:1023-1048)"},
  {facet := Module.depTraceFacet},
  {facet := Module.depHashFacet},
  {facet := Module.depsFacet},
  {facet := Module.leanArtsFacet, memoize := false},
  {facet := Module.elabArtsFacet, registers := true, records := #["remoteLine", "remoteStats", "moduleTimes"]},
  {facet := Module.irArtsFacet, registers := true},
  {facet := Module.importArtsFacet},
  {facet := Module.importAllArtsFacet},
  {facet := Module.exportInfoFacet},
  {facet := Module.metaExportInfoFacet},
  {facet := Module.ltarFacet, registers := true,
   never? := some "reads the build's promoted modules (`ModuleBuildState.promoted`, Build/Module.lean)"},
  {facet := Module.oleanFacet},
  {facet := Module.oleanServerFacet},
  {facet := Module.oleanPrivateFacet},
  {facet := Module.ileanFacet},
  {facet := Module.irSigFacet},
  {facet := Module.irFacet},
  {facet := Module.cFacet},
  {facet := Module.bcFacet},
  {facet := Module.coFacet, memoize := false},
  {facet := Module.coExportFacet, registers := true, records := #["remoteLine", "remoteStats", "nativeArtifact"]},
  {facet := Module.coNoExportFacet, registers := true, records := #["remoteLine", "remoteStats", "nativeArtifact"]},
  {facet := Module.bcoFacet, registers := true},
  {facet := Module.oFacet, memoize := false},
  {facet := Module.oExportFacet, memoize := false},
  {facet := Module.oNoExportFacet, memoize := false},
  {facet := Module.linkInfoExportFacet, link := true},
  {facet := Module.linkInfoNoExportFacet, link := true},
  {facet := Module.dynlibFacet, registers := true, link := true,
   records := #["remoteLine", "remoteStats", "nativeArtifact"]},
  -- Library facets (`Build/Library.lean`)
  {facet := LeanLib.defaultFacet},
  {facet := LeanLib.modulesFacet},
  {facet := LeanLib.elabArtsFacet},
  {facet := LeanLib.irArtsFacet},
  {facet := LeanLib.leanArtsFacet, memoize := false},
  {facet := LeanLib.staticFacet, registers := true},
  {facet := LeanLib.staticExportFacet, registers := true},
  {facet := LeanLib.sharedFacet, registers := true, records := #["remoteLine", "remoteStats", "nativeArtifact"]},
  {facet := LeanLib.extraDepFacet},
  -- Package facets (`Build/Package.lean`)
  {facet := Package.depsFacet},
  {facet := Package.transDepsFacet},
  {facet := Package.defaultModulesFacet},
  {facet := Package.extraDepFacet, registers := true},
  {facet := Package.optBuildCacheFacet, never? := some "a package's build cache (Build/Package.lean:76-84)"},
  {facet := Package.buildCacheFacet, registers := true,
   never? := some "a package's build cache (Build/Package.lean:194-205)"},
  {facet := Package.optReservoirBarrelFacet, registers := true,
   never? := some "a package's build cache (Build/Package.lean:179-192)"},
  {facet := Package.reservoirBarrelFacet, registers := true,
   never? := some "a package's build cache (Build/Package.lean:194-205)"},
  {facet := Package.optGitHubReleaseFacet, registers := true,
   never? := some "a package's build cache (Build/Package.lean:179-192)"},
  {facet := Package.gitHubReleaseFacet, registers := true,
   never? := some "a package's build cache (Build/Package.lean:194-205)"},
  -- Executable facets (`Build/Executable.lean`)
  {facet := LeanExe.defaultFacet, memoize := false},
  {facet := LeanExe.exeFacet, registers := true},
  -- Extern library facets (`Build/ExternLib.lean`): functions of the lakefile
  {facet := ExternLib.defaultFacet, memoize := false, never? := some "an extern library (Build/ExternLib.lean:85-90)"},
  {facet := ExternLib.staticFacet, registers := true, never? := some "an extern library (Build/ExternLib.lean:23-28)"},
  {facet := ExternLib.sharedFacet, registers := true, never? := some "an extern library (Build/ExternLib.lean:56-61)"},
  {facet := ExternLib.dynlibFacet, registers := true, never? := some "an extern library (Build/ExternLib.lean:77-82)"},
  -- Input files and directories (`Build/InputFile.lean`): their files are inputs of the lakefile
  {facet := InputFile.defaultFacet, registers := true, never? := some "an input file (Build/InputFile.lean:24-29)"},
  {facet := InputDir.defaultFacet, registers := true, never? := some "an input directory (Build/InputFile.lean:42-48)"}
]

/-- The rows by facet. -/
def rowMap2856 : Std.HashMap Name KeepRow :=
  keepRows.foldl (fun m r => m.insert r.facet r) {}

/-- The first component of a name: a facet's kind (`module` of `module.olean.server`). -/
def nameRoot2856 : Name → Name
  | .str .anonymous s => .str .anonymous s
  | .num .anonymous n => .num .anonymous n
  | .str p _ => nameRoot2856 p
  | .num p _ => nameRoot2856 p
  | .anonymous => .anonymous

/-- The module facets of the table. -/
def moduleFacets2856 : Array KeepRow :=
  keepRows.filter (nameRoot2856 ·.facet == Module.facetKind)

/-- The row of a key's facet, if it is a facet of the table. -/
@[inline] def rowOf2856? : BuildKey → Option KeepRow
  | .facet _ f => rowMap2856[f]?
  | _ => none

/--
Why rule 5 never keeps `key`, if it never does: a key of a function of the lakefile (a custom target, or a facet with
no row, as a lakefile's own facet), or a row's `never?`.
-/
@[inline] def neverKeptRow2856? (row? : Option KeepRow) : Option String :=
  match row? with
  | some r => r.never?
  | none => some "a function of the lakefile (a custom target or facet, DSL/Targets.lean)"

def neverKept2856? (key : BuildKey) : Option String :=
  neverKeptRow2856? (rowOf2856? key)

/-- The unit of a key whose row is `row?` (`rowOf2856?`). -/
@[inline] def unitKeyRow2856 (key : BuildKey) (row? : Option KeepRow) : BuildKey :=
  match key with
  | .facet t@(.packageModule ..) _ => if row?.any (·.link) then key else t
  | k => k

/-- The unit of a key (plan v108, rule 5, "The units"): a module's key for each of its facets but its link keys, else
the key itself. -/
@[inline] def unitKey2856 (key : BuildKey) : BuildKey :=
  unitKeyRow2856 key (rowOf2856? key)

@[inline] def mkey (m : Module) (f : Name) : BuildKey := .facet m.key f
@[inline] def lkey (l : LeanLib) (f : Name) : BuildKey := .facet l.key f
@[inline] def pkey (p : Package) (f : Name) : BuildKey := .facet p.key f

/-- The result of `info`'s job in `snap`, where it finished `.ok`. -/
@[inline] def res2856? (snap : BuildStore) (info : BuildInfo) [FamilyOut BuildData info.key α] :
    BaseIO (Option α) := do
  let some job := snap.getInfo? info | return none
  unless ← IO.hasFinished job.task do return none
  match job.task.get with
  | .ok a _ => return some a
  | .error .. => return none

/-- Whether `snap` holds the key `key`. -/
@[inline] def held2856 (snap : BuildStore) (key : BuildKey) : Bool :=
  (snap.get? key).isSome

/-- The build-cache branch that the row of a dependency's `extraDep` reads in `snap` (plan v126, rule 5, "How each key
is classed"), with whether it is its key's own run's: where `snap` holds no result of that key, taken (not its run's);
else the branch that the key's own run took (`cacheBranch2856`). None for the root package, whose `extraDep` fetches
no build cache. -/
def cacheBranch2856? (snap : BuildStore) (pkg : Package) : BaseIO (Option (Bool × Bool)) := do
  if pkg.isRoot then return none
  let key := pkey pkg Package.extraDepFacet
  unless held2856 snap key do return some (true, false)
  return some (((← cacheBranch2856.get).find? key).getD (held2856 snap (pkey pkg Package.optBuildCacheFacet)), true)

/-- keepreuse2856: the keys that a row's function fetches, filled in, and whether it fetches a target of the lakefile
(`needs`, `extraDepTargets`, `dynlibs`, `plugins`, `moreLinkObjs`, `moreLinkLibs`), which rule 5 never keeps. -/
structure Fill2856 where
  keys : Array BuildKey := #[]
  lakefile : Bool := false
  deriving Inhabited

@[inline] def Fill2856.push (x : Fill2856) (k : BuildKey) : Fill2856 := {x with keys := x.keys.push k}
@[inline] def Fill2856.append (x : Fill2856) (ks : Array BuildKey) : Fill2856 := {x with keys := x.keys ++ ks}
@[inline] def Fill2856.lake (x : Fill2856) (b : Bool) : Fill2856 := {x with lakefile := x.lakefile || b}

/-- What a keep looks up in the workspace once for all its fills: the module of each module's unit (`resolve2856`),
and the modules of each name that a header imports (`Workspace.findModules`). A unit or a name that it does not hold
is looked up in the workspace, so a row filled with it is the row filled without it. -/
structure ModIndex2856 where
  units : Std.HashMap BuildKey Module := {}
  byName : Std.HashMap Name (Array Module) := {}

@[inline] def ModIndex2856.findModules (idx : ModIndex2856) (ws : Workspace) (n : Name) : Array Module :=
  match idx.byName[n]? with
  | some ms => ms
  | none => ws.findModules n

/-- `Module.fetchImportLibs` (`Build/Module.lean:305-327`): an import of the module's own library loads its `dynlib`
where its modules are precompiled, an import of another library its library's `shared` where imports are precompiled
or that library precompiles, each library once. -/
def importLibKeys2856 (mod : Module) (imps : Array Module) (precompileModules precompileImports : Bool) :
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
@[inline] def nativeKeys2856 (mod : Module) (shouldExport : Bool) : Array BuildKey :=
  (mod.nativeFacets shouldExport).map fun f => mkey mod f.name

/-! A module's own results, as its rows read them where the store does not hold them (plan v126, rule 5, "How each key
is classed": a module's unit's rows are "filled in from the configuration and the module's kept `imports`"): a row
reads the result of a key of its own module that a later build runs first, as that key's function would compute it from
the results that the store holds. -/

/-- A module's `imports` in `snap`: its result, else that of its kept `input` (`recParseImports`,
`Build/Module.lean:217-221`); none where `snap` holds neither. -/
def imports2856? (snap : BuildStore) (mod : Module) : BaseIO (Option (Array Module)) := do
  if let some imps ← res2856? snap mod.imports then return some imps
  let some input ← res2856? snap mod.input | return none
  return some (input.imports.foldl (init := OrdModuleSet.empty) fun s imp =>
    match imp.module? with | some m => s.insert m | none => s).toArray

/-- A module's `header` in `snap`: its result, else that of its kept `input` (`Build/Module.lean:213-215`). -/
def header2856? (snap : BuildStore) (mod : Module) : BaseIO (Option ModuleHeader) := do
  if let some h ← res2856? snap mod.header then return some h
  return (← res2856? snap mod.input).map (·.header)

/-- `transImports2856`'s walk, with the results found so far, the modules whose results it read, the modules whose
results it is deriving (`busy`), and whether a result it needed is not to be had (`gap`: a module with neither a result
nor kept `imports`, or one that imports itself through modules being derived, as an import cycle). -/
partial def transImportsGo2856 (snap : BuildStore) (pre : Bool) (memo : IO.Ref (Std.HashMap BuildKey (Array Module)))
    (read : IO.Ref (Array Module)) (busy : IO.Ref (Std.HashSet BuildKey)) (gap : IO.Ref Bool) (m : Module) :
    BaseIO (Array Module) := do
  if let some r := (← memo.get)[m.key]? then return r
  let held ← if pre then res2856? snap m.precompileImports else res2856? snap m.transImports
  let r ← match held with
    | some r => pure r
    | none => do
      if (← busy.get).contains m.key then
        gap.set true
        return #[]
      let some imps ← imports2856? snap m | do gap.set true; return #[]
      busy.modify (·.insert m.key)
      let mut set := OrdModuleSet.empty
      for imp in imps do
        unless (← memo.get).contains imp.key do read.modify (·.push imp)
        set := set.appendArray (← transImportsGo2856 snap pre memo read busy gap imp)
        if !pre || imp.lib.shouldPrecompile then set := set.insert imp
      busy.modify (·.erase m.key)
      pure set.toArray
  memo.modify (·.insert m.key r)
  return r

/-- A module's `transImports` in `snap` (`recComputeTransImports`, `Build/Module.lean:271-279`), or with `pre` its
`precompileImports` (`recComputePrecompileImports`, `:285-294`, where an import counts itself only where its library
precompiles): the result, else the union, over its `imports` (`imports2856?`), of each import's own and the import;
with the modules whose results that read, which the row fetches through the key it computes, and whether a result it
needed is not to be had (`transImportsGo2856`'s `gap`), where the row counts as reaching a key of a kind that is never
kept, so that an incomplete result never leaves its unit clean. -/
def transImports2856 (snap : BuildStore) (pre : Bool) (mod : Module) :
    BaseIO (Array Module × Array Module × Bool) := do
  let memo ← IO.mkRef ({} : Std.HashMap BuildKey (Array Module))
  let read ← IO.mkRef (#[] : Array Module)
  let busy ← IO.mkRef ({} : Std.HashSet BuildKey)
  let gap ← IO.mkRef false
  let r ← transImportsGo2856 snap pre memo read busy gap mod
  return (r, ← read.get, ← gap.get)

/-- The keys of `transImports2856`'s read modules, which a row fetches through the key that it computes. -/
@[inline] def readKeys2856 (pre : Bool) (read : Array Module) : Array BuildKey :=
  read.map (mkey · (if pre then Module.precompileImportsFacet else Module.transImportsFacet))

/-- A package's `transDeps` in `snap`: its result, else its dependencies' closure from the configuration. -/
partial def transDeps2856 (snap : BuildStore) (pkg : Package) : BaseIO (Array Package) := do
  if let some r ← res2856? snap pkg.transDeps then return r
  let mut seen : NameSet := {}
  let mut out : Array Package := #[]
  for dep in pkg.depPkgs do
    for p in (← transDeps2856 snap dep).push dep do
      unless seen.contains p.keyName do
        seen := seen.insert p.keyName
        out := out.push p
  return out

/-- `recComputeModuleLinkInfo` (`Build/Module.lean:4502-4541`). -/
def fillLinkInfo2856 (snap : BuildStore) (root : Module) (shouldExport : Bool) : BaseIO Fill2856 := do
  let mut x : Fill2856 := {keys := nativeKeys2856 root shouldExport}
  x := x.push (mkey root Module.transImportsFacet)
  let (imports, read, gap) ← transImports2856 snap false root
  x := (x.append (readKeys2856 false read)).lake gap
  for m in imports do
    x := x.append (nativeKeys2856 m shouldExport)
  x := x.lake (!root.lib.moreLinkObjs.isEmpty || !root.lib.moreLinkLibs.isEmpty)
  for m in imports do
    x := x.lake (!m.lib.moreLinkObjs.isEmpty || !m.lib.moreLinkLibs.isEmpty)
  x := x.push (pkey root.pkg Package.transDepsFacet)
  let deps := (← transDeps2856 snap root.pkg).push root.pkg
  for dep in deps do
    x := x.append (dep.externLibs.map (·.staticBuildKey))
  return x

/-- The row of the module facet `f` of `mod`, filled in from the configuration and the results in `snap`; `idx` holds
what the keep looked up in the workspace for its fills. -/
def fillModule2856 (ws : Workspace) (snap : BuildStore) (mod : Module) (f : Name) (idx : ModIndex2856 := {}) :
    BaseIO Fill2856 := do
  let mk := mod.key
  let k := BuildKey.facet mk
  if f == Module.inputFacet then
    -- `recFetchInput` (`:186-202`) fetches nothing
    return {}
  if f == Module.leanFacet || f == Module.headerFacet || f == Module.importsFacet then
    -- `:209-227`: the module's `input`
    return {keys := #[k Module.inputFacet]}
  if f == Module.transImportsFacet then
    -- `recComputeTransImports` (`:271-279`): `imports`, then each import's `transImports`
    let imps := (← imports2856? snap mod).getD #[]
    return {keys := #[k Module.importsFacet] ++ imps.map (mkey · Module.transImportsFacet)}
  if f == Module.precompileImportsFacet then
    -- `recComputePrecompileImports` (`:285-294`): `imports`, then each import's `precompileImports`
    let imps := (← imports2856? snap mod).getD #[]
    return {keys := #[k Module.importsFacet] ++ imps.map (mkey · Module.precompileImportsFacet)}
  if f == Module.importInfoFacet then
    -- `fetchImportInfo` (`:662-753`): `header`; the `extraDep` of the library of each module of each import's name in
    -- each package (`findModules`), each library once; the `header` of each such module whose library's `extraDep`
    -- ended `.ok` (`job.wait?`, `:681-684`), as taken where the store holds no result of that `extraDep`; then the
    -- `metaExportInfo` of each module of each import's name
    let some header ← header2856? snap mod | return {keys := #[k Module.headerFacet]}
    let mut keys : Array BuildKey := #[k Module.headerFacet]
    -- Each library, with whether its `extraDep` ended `.ok`; each module, with that of its library
    let mut libs : Array (Name × Name × Bool) := #[]
    let mut mods : Array (Module × Bool) := #[]
    for imp in header.imports do
      unless mod.name == imp.module do
        for m in idx.findModules ws imp.module do
          let mut ok := false
          match libs.find? (fun (p, l, _) => p == m.pkg.keyName && l == m.lib.name) with
          | some (_, _, o) => ok := o
          | none =>
            ok := !held2856 snap (lkey m.lib LeanLib.extraDepFacet) || (← res2856? snap m.lib.extraDep).isSome
            libs := libs.push (m.pkg.keyName, m.lib.name, ok)
            keys := keys.push (lkey m.lib LeanLib.extraDepFacet)
          mods := mods.push (m, ok)
    for (m, ok) in mods do
      if ok then keys := keys.push (mkey m Module.headerFacet)
    for (m, _) in mods do
      keys := keys.push (mkey m Module.metaExportInfoFacet)
    return {keys}
  if f == Module.presetupFacet then
    -- `recFetchPreSetup` (`:916-1003`): the library's `extraDep`, `input`, `importInfo`, then `transImports` where the
    -- module precompiles its imports (`shouldPrecompileImports`, `:884-887`), else `precompileImports`; the import
    -- libraries of that result (`fetchImportLibs`, `:305-327`); the package's extern libraries' `dynlib` where imports
    -- are precompiled (`:905`); the module's `dynlibs` and `plugins` (targets of the lakefile, `:906-907`)
    let mut x : Fill2856 := {keys := #[lkey mod.lib LeanLib.extraDepFacet, k Module.inputFacet,
      k Module.importInfoFacet]}
    x := x.push (k (if mod.shouldPrecompileImports then Module.transImportsFacet else Module.precompileImportsFacet))
    let pre := !mod.shouldPrecompileImports
    let (imps, read, gap) ← transImports2856 snap pre mod
    x := (x.append (readKeys2856 pre read)).lake gap
    x := x.append (importLibKeys2856 mod imps mod.shouldPrecompile mod.shouldPrecompileImports)
    if mod.shouldPrecompileImports then
      x := x.append (mod.pkg.externLibs.map (·.dynlibBuildKey))
    return x.lake (!mod.dynlibs.isEmpty || !mod.plugins.isEmpty)
  if f == Module.setupFacet || f == Module.depTraceFacet || f == Module.depHashFacet || f == Module.depsFacet ||
      f == Module.elabArtsFacet then
    -- `:1010-1048` and `recBuildElabArts` (`:3530-3537`): `presetup`
    return {keys := #[k Module.presetupFacet]}
  if f == Module.irArtsFacet then
    -- `recBuildIRArts` (`:4299-4304`): `elabArts`, then `presetup`
    return {keys := #[k Module.elabArtsFacet, k Module.presetupFacet]}
  if f == Module.importArtsFacet || f == Module.ltarFacet then
    -- `:856-859`: `exportInfo`; `recBuildLtar` (`:2325-2327`): `irArts`
    return {keys := #[k (if f == Module.importArtsFacet then Module.exportInfoFacet else Module.irArtsFacet)]}
  if f == Module.importAllArtsFacet then
    return {keys := #[k Module.metaExportInfoFacet]}
  if f == Module.exportInfoFacet then
    -- `computeExportInfo` (`:785-789`): `elabArts`, `input`, `importInfo`
    return {keys := #[k Module.elabArtsFacet, k Module.inputFacet, k Module.importInfoFacet]}
  if f == Module.metaExportInfoFacet then
    -- `computeMetaExportInfo` (`:841-849`): `irArts`, `exportInfo`, `importInfo`
    return {keys := #[k Module.irArtsFacet, k Module.exportInfoFacet, k Module.importInfoFacet]}
  if f == Module.oleanFacet || f == Module.oleanServerFacet || f == Module.oleanPrivateFacet ||
      f == Module.ileanFacet then
    -- `fetchOLeanCore` and `ileanFacetConfig` (`:4250-4293`): `elabArts`
    return {keys := #[k Module.elabArtsFacet]}
  if f == Module.leanArtsFacet || f == Module.irSigFacet || f == Module.irFacet || f == Module.cFacet ||
      f == Module.bcFacet then
    -- `:4366-4420`: `irArts`
    return {keys := #[k Module.irArtsFacet]}
  if f == Module.coExportFacet || f == Module.coNoExportFacet then
    -- `recBuildLeanCToOExport`, `recBuildLeanCToONoExport` (`:4436-4464`): `c`
    return {keys := #[k Module.cFacet]}
  if f == Module.bcoFacet then
    return {keys := #[k Module.bcFacet]}
  if f == Module.coFacet then
    -- `:4467-4469`: `isWindows`
    return {keys := #[k (if System.Platform.isWindows then Module.coNoExportFacet else Module.coExportFacet)]}
  if f == Module.oExportFacet || f == Module.oFacet then
    -- `:4482-4500`: the module's `backend`
    match mod.backend with
    | .llvm => return {keys := #[k Module.bcoFacet]}
    | _ => return {keys := #[k (if f == Module.oFacet then Module.coFacet else Module.coExportFacet)]}
  if f == Module.oNoExportFacet then
    match mod.backend with
    | .llvm => return {}
    | _ => return {keys := #[k Module.coNoExportFacet]}
  if f == Module.linkInfoExportFacet || f == Module.linkInfoNoExportFacet then
    fillLinkInfo2856 snap mod (f == Module.linkInfoExportFacet)
  else if f == Module.dynlibFacet then
    -- `recBuildDynlib` (`:4555-4577`): its native facets, `imports`, their import libraries, the library's
    -- `moreLinkLibs` (targets of the lakefile), the package's extern libraries' `dynlib`
    let mut x : Fill2856 := {keys := nativeKeys2856 mod true}
    x := x.push (k Module.importsFacet)
    let imps := (← imports2856? snap mod).getD #[]
    x := x.append (importLibKeys2856 mod imps true true)
    x := x.lake (!mod.lib.moreLinkLibs.isEmpty)
    return x.append (mod.pkg.externLibs.map (·.dynlibBuildKey))
  else
    return {lakefile := true}

/-- The row of the library facet `f` of `lib` (`Build/Library.lean`), filled in. -/
def fillLib2856 (snap : BuildStore) (lib : LeanLib) (f : Name) : BaseIO Fill2856 := do
  let k := lkey lib
  let mods := (← res2856? snap lib.modules).getD #[]
  if f == LeanLib.modulesFacet then
    -- `recCollectLocalModules` (`:45-80`): `extraDep` where the library has globs (`:48-49`), then the `imports` of
    -- each module it collects
    let x : Fill2856 := if lib.config.globs.isEmpty then {} else {keys := #[k LeanLib.extraDepFacet]}
    return x.append (mods.map (mkey · Module.importsFacet))
  if f == LeanLib.elabArtsFacet then
    return {keys := #[k LeanLib.modulesFacet] ++ mods.map (mkey · Module.elabArtsFacet)}
  if f == LeanLib.irArtsFacet then
    return {keys := #[k LeanLib.modulesFacet] ++ mods.map (mkey · Module.irArtsFacet)}
  if f == LeanLib.leanArtsFacet then
    return {keys := #[k LeanLib.irArtsFacet]}
  if f == LeanLib.staticFacet || f == LeanLib.staticExportFacet then
    -- `recBuildStatic` (`:105-144`): `modules`, each module's native facets, `moreLinkObjs`
    let ex := f == LeanLib.staticExportFacet
    let x : Fill2856 := {keys := #[k LeanLib.modulesFacet]}
    return (mods.foldl (fun x m => x.append (nativeKeys2856 m ex)) x).lake (!lib.moreLinkObjs.isEmpty)
  if f == LeanLib.sharedFacet then
    -- `recBuildShared` (`:159-185`): `modules`, their native facets, `moreLinkObjs`, each module's `transImports`,
    -- the `shared` of each other library that they import, `moreLinkLibs`, the package's extern libraries' `dynlib`
    let mut x : Fill2856 := {keys := #[k LeanLib.modulesFacet]}
    for m in mods do x := x.append (nativeKeys2856 m true)
    x := x.lake (!lib.moreLinkObjs.isEmpty || !lib.moreLinkLibs.isEmpty)
    let mut libs : NameSet := NameSet.empty.insert lib.name
    for m in mods do
      x := x.push (mkey m Module.transImportsFacet)
    for m in mods do
      let (imps, read, gap) ← transImports2856 snap false m
      x := (x.append (readKeys2856 false read)).lake gap
      for imp in imps do
        unless libs.contains imp.lib.name do
          libs := libs.insert imp.lib.name
          x := x.push (lkey imp.lib LeanLib.sharedFacet)
    return x.append (lib.pkg.externLibs.map (·.dynlibBuildKey))
  if f == LeanLib.extraDepFacet then
    -- `recBuildExtraDepTargets` (`:195-202`): the package's `extraDep`, `extraDepTargets` and `needs`
    return ({keys := #[pkey lib.pkg Package.extraDepFacet]} : Fill2856).lake
      (!lib.extraDepTargets.isEmpty || !lib.config.needs.isEmpty)
  if f == LeanLib.defaultFacet then
    return {keys := lib.defaultFacets.map k}
  return {lakefile := true}

/-- The row of the package facet `f` of `pkg` (`Build/Package.lean`), filled in. -/
def fillPkg2856 (ws : Workspace) (snap : BuildStore) (pkg : Package) (f : Name) : BaseIO Fill2856 := do
  if f == Package.depsFacet || f == Package.optReservoirBarrelFacet || f == Package.optGitHubReleaseFacet then
    return {}
  if f == Package.transDepsFacet then
    return {keys := pkg.depPkgs.map (pkey · Package.transDepsFacet)}
  if f == Package.defaultModulesFacet then
    -- `recCollectDefaultModules` (`:46-61`)
    let mut x : Fill2856 := {}
    for t in pkg.defaultTargets do
      if let some lib := pkg.findLeanLib? t then x := x.push (lkey lib LeanLib.modulesFacet)
      else if let some exe := pkg.findLeanExe? t then x := x.push (mkey exe.root Module.transImportsFacet)
    return x
  if f == Package.extraDepFacet then
    -- `recBuildExtraDepTargets` (`:125-134`): a dependency's build cache, where `maybeFetchBuildCache` (`:87-97`)
    -- fetched it, a condition of the run (`getTryCache`, the build directory's existence) (`cacheBranch2856?`); the
    -- package's `extraDepTargets`
    let mut x : Fill2856 := {}
    if let some (taken, _) ← cacheBranch2856? snap pkg then
      if taken then x := x.push (pkey pkg Package.optBuildCacheFacet)
    return x.lake (!pkg.extraDepTargets.isEmpty)
  if f == Package.optBuildCacheFacet then
    return {keys := #[pkey pkg (if pkg.preferReleaseBuild then Package.optGitHubReleaseFacet
      else Package.optReservoirBarrelFacet)]}
  if f == Package.buildCacheFacet then
    return {keys := #[pkey pkg Package.optBuildCacheFacet]}
  if f == Package.reservoirBarrelFacet then
    return {keys := #[pkey pkg Package.optReservoirBarrelFacet]}
  if f == Package.gitHubReleaseFacet then
    return {keys := #[pkey pkg Package.optGitHubReleaseFacet]}
  let _ := ws
  return {lakefile := true}

/-- The targets that a key names. -/
inductive Tgt2856 where
  | mod (m : Module)
  | lib (l : LeanLib)
  | pkg (p : Package)
  | exe (e : LeanExe)
  | other

/-- The target of `key`'s facet in `ws`, and the facet. -/
def resolve2856 (ws : Workspace) : BuildKey → Tgt2856 × Name
  | .facet (.packageModule p m) f =>
    match (ws.findPackageByKey? p).bind fun pkg => pkg.toPackage.findTargetModule? m with
    | some mod => (.mod mod, f)
    | none => (.other, f)
  | .facet (.package p) f =>
    match ws.findPackageByKey? p with
    | some pkg => (.pkg pkg.toPackage, f)
    | none => (.other, f)
  | .facet (.packageTarget p t) f =>
    match ws.findPackageByKey? p with
    | some pkg =>
      let kind := nameRoot2856 f
      if kind == LeanLib.facetKind then
        match pkg.toPackage.findLeanLib? t with
        | some lib => (.lib lib, f)
        | none => (.other, f)
      else if kind == LeanExe.facetKind then
        match pkg.toPackage.findLeanExe? t with
        | some exe => (.exe exe, f)
        | none => (.other, f)
      else (.other, f)
    | none => (.other, f)
  | _ => (.other, .anonymous)

/-- The row of `key`, filled in from the configuration of `ws` and the results in `snap`: the keys of its function's
fetches, each fetch of a facet that Lake does not memoize followed through to the keys of that facet's own row
(`Build/Index.lean:42-50`). `mod?` is the module of a unit whose facets' rows are filled, with its key, and `idx` what
the keep looked up in the workspace for its fills, so that a module's facets are not looked up again in the workspace
(`resolve2856`) for each row. -/
partial def fillRow2856 (ws : Workspace) (snap : BuildStore) (key : BuildKey)
    (mod? : Option (BuildKey × Module) := none) (idx : ModIndex2856 := {}) : BaseIO Fill2856 := do
  let x ← fillOne key
  if x.keys.all (fun k => (rowOf2856? k).all (·.memoize)) then return x
  let mut out : Fill2856 := {lakefile := x.lakefile}
  for k in x.keys do
    if (rowOf2856? k).all (·.memoize) then out := out.push k
    else
      let y ← fillRow2856 ws snap k mod? idx
      out := {keys := out.keys ++ y.keys, lakefile := out.lakefile || y.lakefile}
  return out
where
  fillOne (key : BuildKey) : BaseIO Fill2856 := do
    if let .facet t f := key then
      if let some (uk, mod) := mod? then
        if t == uk then return ← fillModule2856 ws snap mod f idx
      if let some mod := idx.units[t]? then return ← fillModule2856 ws snap mod f idx
    match resolve2856 ws key with
    | (.mod mod, f) => fillModule2856 ws snap mod f idx
    | (.lib lib, f) => fillLib2856 snap lib f
    | (.pkg pkg, f) => fillPkg2856 ws snap pkg f
    | (.exe exe, f) =>
      if f == LeanExe.exeFacet then
        -- `recBuildExe` (`Build/Executable.lean:22-31`): `supportInterpreter` (`Config/LeanExe.lean:76`)
        return {keys := #[mkey exe.root (if exe.supportInterpreter then Module.linkInfoExportFacet
          else Module.linkInfoNoExportFacet)]}
      else if f == LeanExe.defaultFacet then
        return {keys := #[.facet exe.key LeanExe.exeFacet]}
      else return {lakefile := true}
    | (.other, _) => return {lakefile := true}

/--
The facets by whose rows a module's own unit is classed (plan v108, rule 5, "How each key is classed"): every facet of
the module but its link keys, whether or not a build fetched it. A link key is a unit of its own, classed by its row
where the kept store holds it. This is the one place where the class chooses the rows of a module.
-/
def classFacets2856 : Array Name :=
  moduleFacets2856.filterMap fun r => if r.link then none else some r.facet

/-! ## What the process keeps -/

/-- A file's identity: device, inode, size, modification and status-change times, link count, and whether it is a
regular file. -/
structure SrcId2856 where
  dev : UInt64 := 0
  ino : UInt64 := 0
  size : UInt64 := 0
  mtime : IO.FS.SystemTime := ⟨0, 0⟩
  ctime : IO.FS.SystemTime := ⟨0, 0⟩
  links : UInt64 := 0
  file : Bool := false

def SrcId2856.ofMetadata (m : IO.FS.Metadata) : SrcId2856 :=
  {dev := m.device, ino := m.inode, size := m.byteSize, mtime := m.modified, ctime := m.statusChanged,
   links := m.numLinks, file := m.type == .file}

/-- The same identity (`sourceStampIdentity`'s fields). -/
def SrcId2856.same (a b : SrcId2856) : Bool :=
  a.dev == b.dev && a.ino == b.ino && a.size == b.size && a.mtime == b.mtime && a.ctime == b.ctime

/-- The records of a key: its registered jobs as the monitor held them, and what its jobs wrote for the build's end. -/
structure KeyRecs2856 where
  jobs : List OpaqueJob := []
  lines : List (String × String × RemoteOutcome) := []
  stats : List (RemoteStats → RemoteStats) := []
  natives : List NativeArtifact := []

/-- Seed reasons (rule 5, "Each build's seeds"), as bits. -/
def bitTarget : UInt8 := 1
def bitLinked : UInt8 := 2
def bitService : UInt8 := 4
/-- A key of the unit that the keep dropped (it failed, was canceled or made output): the unit is checked at the
next build, as the watch would name it for the files that the build wrote (rule 6). -/
def bitDropped : UInt8 := 8
/-- A kept key's row fetches a key of another unit that the kept store does not hold (plan v108, reason `above`). -/
def bitAbove : UInt8 := 16

private unsafe def sameTaskImpl (a b : OpaqueJob) : Bool :=
  ptrAddrUnsafe a.task == ptrAddrUnsafe b.task

/-- Whether two jobs have one task (the same object). -/
@[implemented_by sameTaskImpl] opaque sameTask2856 (a b : OpaqueJob) : Bool

/-- A unit: a module's keys but its link keys, a module's link key, or one key of a library, a package, an executable
or an extern library. -/
structure KUnit2856 where
  key : BuildKey
  isModule : Bool
  /-- The range of the unit's fetched units in the packed edges, in entries of 4 bytes. -/
  lo : Nat := 0
  hi : Nat := 0
  seeds : UInt8 := 0
  src? : Option (FilePath × SrcId2856) := none
  linked : Bool := false
  /-- One of its kept keys has outputs with no service record because the build that ran that key did not use the
  service (`Kept2856.serviceKeys`): where a build uses the service, Lake's own check sends them to it (rule 5, "Each
  build's seeds", `service`). -/
  serviceMark : Bool := false
  /-- Its keys in the kept store. -/
  keys : Nat := 0
  deriving Inhabited

/-- What the process keeps between builds. -/
structure Kept2856 where
  ws : Workspace
  store : BuildStore
  unitIdx : Std.HashMap BuildKey Nat := {}
  units : Array KUnit2856 := #[]
  edges : ByteArray := .empty
  recs : Std.HashMap BuildKey KeyRecs2856 := {}
  cfg : String
  includes : UInt64
  native : Bool := false
  cc? : Option Hash := none
  excluded : Std.HashMap String Nat := {}
  /-- The build-cache branch of each dependency's `extraDep` key (`cacheBranch2856`). -/
  cacheBranch : PersistentHashMap BuildKey Bool := {}
  /-- The values at the keeping build's start of the variables of `LAKE_RESIDENT_ENV_IGNORE` that a build can read
  (`ignoredValues2856`). -/
  ignored : Array (String × Option String) := #[]
  /-- Each kept key whose outputs its run took with no service record only because that build did not use the service
  (`serviceHook2856`); a key's requirement stands until it runs again or the keep drops it. -/
  serviceKeys : Std.HashSet BuildKey := {}

@[inline] def pushU32 (bs : ByteArray) (v : UInt32) : ByteArray :=
  bs.push v.toUInt8 |>.push (v >>> 8).toUInt8 |>.push (v >>> 16).toUInt8 |>.push (v >>> 24).toUInt8

@[inline] def getU32 (bs : ByteArray) (i : Nat) : UInt32 :=
  (bs.get! i).toUInt32 ||| (bs.get! (i + 1)).toUInt32 <<< 8 ||| (bs.get! (i + 2)).toUInt32 <<< 16 |||
    (bs.get! (i + 3)).toUInt32 <<< 24

/-- The units that unit `u` fetches. -/
def Kept2856.down (k : Kept2856) (u : KUnit2856) : Array Nat := Id.run do
  let mut out : Array Nat := #[]
  for i in [u.lo:u.hi] do
    out := out.push (getU32 k.edges (4 * i)).toNat
  return out

/-- One record hook's calls in a build with `N2856_HOOK_TIMES=on` (`timedAtomically2856`), times in ns. -/
structure HookSpan2856 where
  calls : Nat := 0
  /-- The whole calls', the mutex's wait included. -/
  ns : Nat := 0
  /-- Inside their `atomically`. -/
  insideNs : Nat := 0

/-- Each record hook's span in a build, by the names of `hookNames2856`; each is updated inside its hook's mutex. -/
structure HookSpans2856 where
  jobs : IO.Ref HookSpan2856
  lines : IO.Ref HookSpan2856
  stats : IO.Ref HookSpan2856
  natives : IO.Ref HookSpan2856
  sources : IO.Ref HookSpan2856
  outputs : IO.Ref HookSpan2856
  service : IO.Ref HookSpan2856

def HookSpans2856.new : BaseIO HookSpans2856 := do
  let span : BaseIO (IO.Ref HookSpan2856) := IO.mkRef {}
  return {jobs := ← span, lines := ← span, stats := ← span, natives := ← span, sources := ← span,
          outputs := ← span, service := ← span}

/-- The line's `hookSpans`: each record hook's span, by its name. -/
def HookSpans2856.json (s : HookSpans2856) : BaseIO Json := do
  let mut out : Array (String × Json) := #[]
  for (name, span) in [("jobs", s.jobs), ("lines", s.lines), ("stats", s.stats), ("natives", s.natives),
      ("sources", s.sources), ("outputs", s.outputs), ("service", s.service)] do
    let x ← span.get
    out := out.push (name,
      Json.mkObj [("calls", toJson x.calls), ("ns", toJson x.ns), ("insideNs", toJson x.insideNs)])
  return Json.mkObj out.toList

/-- The records of a build, newest first in each hook's mutex. Consing copies no previous records, even after the
mutex's reference has become multi-threaded. The keep groups them only after the hooks are unset. -/
structure BuildRecs2856 where
  jobs : Std.Mutex (List (BuildKey × OpaqueJob))
  lines : Std.Mutex (List (BuildKey × String × String × RemoteOutcome))
  stats : Std.Mutex (List (BuildKey × (RemoteStats → RemoteStats)))
  natives : Std.Mutex (List (BuildKey × NativeArtifact))
  sources : Std.Mutex (List (BuildKey × SrcId2856))
  outputs : Std.Mutex (List (BuildKey × Bool × Array (FilePath × IO.FS.Metadata × UInt64)))
  service : Std.Mutex (List BuildKey)
  spans : HookSpans2856

def BuildRecs2856.new : BaseIO BuildRecs2856 := return {
  jobs := ← Std.Mutex.new [], lines := ← Std.Mutex.new [], stats := ← Std.Mutex.new [],
  natives := ← Std.Mutex.new [], sources := ← Std.Mutex.new [], outputs := ← Std.Mutex.new [],
  service := ← Std.Mutex.new [], spans := ← HookSpans2856.new
}

@[inline] def addTo {α : Type} (key : BuildKey) (a : α) : Std.AtomicT (List (BuildKey × α)) BaseIO Unit :=
  modify ((key, a) :: ·)

/-- `mutex.atomically k` for a record hook with `N2856_HOOK_TIMES=on`: counts the call in `span`, with its time from
before the mutex's wait to the end of `k` (`ns`) and the time of `k` (`insideNs`), added inside the same `atomically`;
the mutex's release is in neither. -/
@[inline] def timedAtomically2856 {σ : Type} (span : IO.Ref HookSpan2856) (mutex : Std.Mutex σ)
    (k : Std.AtomicT σ BaseIO Unit) : BaseIO Unit := do
  let t0 ← IO.monoNanosNow
  let timed : Std.AtomicT σ BaseIO Unit := do
    let t1 ← IO.monoNanosNow
    k
    let t2 ← IO.monoNanosNow
    span.modify fun s => {calls := s.calls + 1, ns := s.ns + (t2 - t0), insideNs := s.insideNs + (t2 - t1)}
  mutex.atomically timed

/-- The start's figures, for the build's line. -/
structure StartStats2856 where
  keptKeys : Nat := 0
  keptUnits : Nat := 0
  dirtyUnits : Nat := 0
  seedTarget : Nat := 0
  seedLink : Nat := 0
  seedLinked : Nat := 0
  seedService : Nat := 0
  targetModuleNames : Array String := #[]
  linkedKeys : Nat := 0
  /-- The units with the `linked` mark at the build's start (a keep's `linkedMarks`). -/
  linkedUnits : Nat := 0
  linkedModulesChecked : Nat := 0
  sourceStats : Nat := 0
  ccIdentityRead : Bool := false
  /-- The kept units with a `serviceMark`, and this build's decision on the service as the arm read it where one has
  (`serviceUses2856`: `on`, `uses`, `not` or `none`). -/
  serviceMarks : Nat := 0
  serviceDecision : Option String := none
  startNs : Nat := 0

/-- A build of the process. -/
structure Build2856 where
  index : Nat
  parts : KeepParts2856
  mode : KeepMode2856
  fallback : Option String
  ws : Workspace
  storeRef : IO.Ref BuildStore
  /-- The build's module state cell, which the keep reads after the build (`serviceModules2856`). -/
  moduleBuildState? : Option (Std.Mutex (Option Dynamic))
  outputsEnabled : Bool := false
  /-- The store at the build's start: the clean kept keys (`check`), or the kept store (`bypass`, `store`). -/
  start : BuildStore
  /-- The kept state this build started from, less its store. -/
  prev? : Option Kept2856
  /-- The dirty units of `prev?`, by index. -/
  dirty : Array Bool := #[]
  recs : BuildRecs2856
  /-- The keys that a walk reached, with the count of hits of kept keys, by shard. -/
  reached : Shards 64 (PersistentHashSet BuildKey × Nat)
  registeredReplayed : IO.Ref Nat
  recordsWritten : IO.Ref Nat
  walkNs : IO.Ref Nat
  stats : StartStats2856
  cfg : String
  includes : UInt64
  cc? : Option Hash
  keysTask? : Option (Task Unit) := none
  /-- The values at its start of the variables of `LAKE_RESIDENT_ENV_IGNORE` that a build can read. -/
  ignored : Array (String × Option String) := #[]

/-- The kit's variables of `LAKE_RESIDENT_ENV_IGNORE` (`resident-kit/predict.py:169`) that only report or that no Lake
code reads (plan v126, rule 6), which a build may change without a fallback: `MEASURE_VARIANT`, `MEASURE_ROUND` and
`N2856_SPANS`, which no code of `src/lake` reads, at `6a751467` or with this patch; `LAKE_REMOTE_EXEC_LOG`, which a
build only appends to, and whose lines the replay writes again; `N2856_KEEPREUSE` and `N2856_KEEPREUSE_LOG`, which this
patch reads once, at the process's start (`keepMode2856`; `keepLog2856`, `linkLog2856`, which only write logs). -/
def reportOnlyVars2856 : Array String :=
  #["MEASURE_VARIANT", "MEASURE_ROUND", "N2856_SPANS", "LAKE_REMOTE_EXEC_LOG", "N2856_KEEPREUSE", "N2856_KEEPREUSE_LOG"]

/-- The variables of `LAKE_RESIDENT_ENV_IGNORE` but `reportOnlyVars2856`, with their values in the build's
environment (the client's, `applyRequest`): a build in which one differs from the last build's falls back (`env`). -/
def ignoredValues2856 : BaseIO (Array (String × Option String)) := do
  let mut out : Array (String × Option String) := #[]
  for name in ((← IO.getEnv "LAKE_RESIDENT_ENV_IGNORE").getD "").splitOn "," do
    let name := name.trimAscii.toString
    if name.isEmpty || reportOnlyVars2856.contains name || out.any (·.1 == name) then continue
    out := out.push (name, ← IO.getEnv name)
  return out.qsort (·.1 < ·.1)

/-- Whether this `check` build uses the service, as the arm reads it at its start for the `service` seed (plan v126,
rule 5, "Each build's seeds": "where Lake's own check would send it to the service"), and how it read it: Lake's own
per-build decision (`remoteDecisionState`; `startRemoteSession` makes it before the build starts, and the build's jobs
then read it, `buildUsesService`), `uses` where it is active and the build is no `--no-build`, else `not`; `none`
where the process holds none, counted as `uses`; with `N2856_SERVICE_DECISION=on`, `on`, counted as `uses`. -/
def serviceUses2856 (ws : Workspace) (noBuild : Bool) : BaseIO (Bool × String) := do
  if keepServiceDecision2856 then return (true, "on")
  if ws.lakeEnv.remoteExec?.isNone then return (false, "not")
  match ← remoteDecisionState with
  | .ok => return if noBuild then (false, "not") else (true, "uses")
  | .idle => return (true, "none")
  | _ => return (false, "not")

/-! ## The process's state -/

builtin_initialize kept2856 : IO.Ref (Option Kept2856) ← IO.mkRef none
builtin_initialize build2856 : IO.Ref (Option Build2856) ← IO.mkRef none
builtin_initialize builds2856 : IO.Ref Nat ← IO.mkRef 0
/-- The reason of a drop of the kept results between builds (`reload`), for the next build's `fallback`. -/
builtin_initialize pending2856 : IO.Ref (Option String) ← IO.mkRef none
builtin_initialize exitAt2856 : IO.Ref (Option Nat) ← IO.mkRef none
builtin_initialize line2856 : IO.Ref (Option (List (String × Json))) ← IO.mkRef none

/-- The fields of the build's configuration that change a result (`Build/Context.lean:24-75`), as text. -/
def cfgView2856 (cfg : BuildConfig) : String :=
  let v := match cfg.verbosity with
    | .quiet => "q"
    | .normal => "n"
    | .verbose => "v"
  s!"{cfg.oldMode} {cfg.trustHash} {cfg.noBuild} {v} {cfg.outputsFile?.isSome}"

/-- A hash of each bootstrap package's include trace (`mkBuildContext`, `Build/Run.lean:524-541`). -/
def includeHash2856 (ctx : BuildContext) : UInt64 :=
  ctx.leanIncludeDirs.foldl (init := 7) fun h o =>
    match o with
    | some (_, t) => mixHash h t.hash.val
    | none => mixHash h 0

/-- The (facet label, target) pair of a key, as the probe's spans name it (`probeModuleOf`,
`kit/patch-probe2856-2-spans.patch`): the facet, and a module facet's module, else `[anonymous]`. -/
def pair2856 : BuildKey → Option String
  | .facet (.packageModule _ m) f => some s!"{f}\t{m}"
  | .facet (.module m) f => some s!"{f}\t{m}"
  | .facet _ f => some s!"{f}\t{Name.anonymous}"
  | _ => none

def countPairs2856 (keys : Array BuildKey) : Std.HashMap String Nat :=
  keys.foldl (init := {}) fun m k =>
    match pair2856 k with
    | some p => m.insert p (m.getD p 0 + 1)
    | none => m

def pairsJson2856 (m : Std.HashMap String Nat) : Json :=
  Json.mkObj ((m.toArray.qsort (·.1 < ·.1)).toList.map fun (k, n) => (k, toJson n))

/-- The keys of a store. -/
def storeKeys2856 (store : BuildStore) : Array BuildKey :=
  DPHashMap.foldl (fun ks k _ => ks.push k) #[] store

/-- The hooks of a build's records (`all`), or none; a hook of `hooksOff2856` stays unset. With `hookTimes2856` each
hook's `atomically` is timed into its span (`timedAtomically2856`), else the hooks are untimed. -/
def setRecordHooks2856 (r? : Option BuildRecs2856) : BaseIO Unit := do
  let hook (name : String) : Option BuildRecs2856 := if hooksOff2856.contains name then none else r?
  if hookTimes2856 then
    registerHook2856.set <| (hook "jobs").map fun r key job =>
      timedAtomically2856 r.spans.jobs r.jobs (addTo key job)
    remoteLineHook2856.set <| (hook "lines").map fun r key kind target o =>
      timedAtomically2856 r.spans.lines r.lines (addTo key (kind, target, o))
    remoteStatHook2856.set <| (hook "stats").map fun r key f =>
      timedAtomically2856 r.spans.stats r.stats (addTo key f)
    nativeHook2856.set <| (hook "natives").map fun r key a =>
      timedAtomically2856 r.spans.natives r.natives (addTo key a)
    sourceHook2856.set <| (hook "sources").map fun r key md =>
      timedAtomically2856 r.spans.sources r.sources (addTo key (SrcId2856.ofMetadata md))
    outputStatHook2856.set <| (hook "outputs").map fun r key hashes linked =>
      timedAtomically2856 r.spans.outputs r.outputs (addTo key (hashes, linked))
    serviceHook2856.set <| (hook "service").map fun r key =>
      timedAtomically2856 r.spans.service r.service (modify (key :: ·))
  else
    registerHook2856.set <| (hook "jobs").map fun r key job => r.jobs.atomically (addTo key job)
    remoteLineHook2856.set <| (hook "lines").map fun r key kind target o =>
      r.lines.atomically (addTo key (kind, target, o))
    remoteStatHook2856.set <| (hook "stats").map fun r key f => r.stats.atomically (addTo key f)
    nativeHook2856.set <| (hook "natives").map fun r key a => r.natives.atomically (addTo key a)
    sourceHook2856.set <| (hook "sources").map fun r key md =>
      r.sources.atomically (addTo key (SrcId2856.ofMetadata md))
    outputStatHook2856.set <| (hook "outputs").map fun r key hashes linked =>
      r.outputs.atomically (addTo key (hashes, linked))
    serviceHook2856.set <| (hook "service").map fun r key =>
      r.service.atomically (modify (key :: ·))

/-- The units reached from the `seeds` by the units above them (`up`), to a fixed point. -/
def closure2856 (up : Array (Array Nat)) (seeds : Array Bool) : Array Bool := Id.run do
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
def chunks2856 (xs : Array α) (n : Nat) : Array (Array α) := Id.run do
  let mut out : Array (Array α) := #[]
  let mut i := 0
  while i < xs.size do
    out := out.push (xs.extract i (i + n))
    i := i + n
  return out

/-- Runs `f` on each chunk of `xs` on Lake's thread pool and gives the results in order. -/
def parallel2856 (xs : Array α) (f : Array α → BaseIO β) (n := 256) : BaseIO (Array β) := do
  let tasks ← (chunks2856 xs n).mapM fun c => BaseIO.asTask (f c)
  tasks.mapM IO.wait

/-- The processors that the process may use, read at its start: the cgroup's CPU quota (`/sys/fs/cgroup/cpu.max`,
rounded up) where it sets one below the machine's processors, else the machine's. -/
builtin_initialize cpus2856 : Nat ← do
  let hw := max 1 (System.Platform.Internal.getHardwareConcurrency ()).toNat
  let .ok text ← (IO.FS.readFile "/sys/fs/cgroup/cpu.max").toBaseIO | return hw
  match (text.replace "\n" "").splitOn " " with
  | [q, p] =>
    match q.toNat?, p.toNat? with
    | some q, some p => return if p > 0 then max 1 (min hw ((q + p - 1) / p)) else hw
    | _, _ => return hw
  | _ => return hw

/-- Runs `f` on `xs` in one chunk for each processor that the process may use (`cpus2856`), on Lake's thread pool,
and gives the results in order: no more threads than processors read the objects that all chunks share. -/
def parallelCpus2856 (xs : Array α) (f : Array α → BaseIO β) : BaseIO (Array β) :=
  parallel2856 xs f (n := max 1 ((xs.size + cpus2856 - 1) / cpus2856))

/-- The ranges `[lo, hi)` that split `[0, size)` into one chunk for each processor that the process may use. -/
def ranges2856 (size : Nat) : Array (Nat × Nat) := Id.run do
  let n := max 1 ((size + cpus2856 - 1) / cpus2856)
  let mut out : Array (Nat × Nat) := #[]
  let mut lo := 0
  while lo < size do
    out := out.push (lo, min size (lo + n))
    lo := lo + n
  return out

/-! ## The registration walk (rule 6) -/

/-- Whether `key` is reached for the first time in the build (and counts a hit of a kept key). -/
def Build2856.reach (b : Build2856) (key : BuildKey) (hit : Bool) : BaseIO Bool :=
  (b.reached.get (hash key)).atomically <| modifyGet fun (s, n) =>
    let n := if hit then n + 1 else n
    if s.contains key then (false, (s, n)) else (true, (s.insert key, n))

/-- Writes the kept records of `key` again in the build's context `ctx`, and puts its kept registered jobs into
`registeredJobs`. -/
def Build2856.replay (b : Build2856) (key : BuildKey) (ctx : BuildContext) : BaseIO Unit := do
  let some k := b.prev? | return
  if let some r := k.recs[key]? then
    for job in r.jobs do
      ctx.registeredJobs.modify (job :: ·)
    unless r.jobs.isEmpty do b.registeredReplayed.modify (· + r.jobs.length)
    let log? := ctx.workspace.lakeEnv.remoteExec?.bind (·.log?)
    for (kind, target, o) in r.lines do
      if let some log := log? then
        discard <| (appendRemoteLog log kind target (← RemoteLogStart.now) o).toBaseIO
    for f in r.stats do
      ctx.remoteStats.modify f
    for a in r.natives do
      registerNativeArtifactIn ctx a
    b.recordsWritten.modify (· + r.lines.length + r.stats.length + r.natives.length)
  -- `recBuildElabArts`'s mark of the module in `moduleTimes?` (`Build/Module.lean:3547`)
  if let .facet (.packageModule _ m) f := key then
    if f == Module.elabArtsFacet then
      if let some mt := ctx.moduleTimes? then
        mt.markSeen m
        b.recordsWritten.modify (· + 1)

/-- The walk from `root`, a clean key that the build hit for the first time: each key that it reaches through the
filled-in rows, through clean keys only, for the first time in the build, gets its records written again. -/
def Build2856.walk (b : Build2856) (root : BuildKey) (ctx : BuildContext) : BaseIO Unit := do
  let t0 ← IO.monoNanosNow
  let mut stack := #[root]
  while !stack.isEmpty do
    let key := stack.back!
    stack := stack.pop
    b.replay key ctx
    let x ← fillRow2856 b.ws b.start key
    for f in x.keys.reverse do
      if held2856 b.start f then
        if ← b.reach f false then stack := stack.push f
  b.walkNs.modify (· + ((← IO.monoNanosNow) - t0))

/-- The hook at a store hit (`keepHitHook2856`): a hit of a clean kept key that no walk reached yet starts a walk. -/
def Build2856.hit (b : Build2856) (key : BuildKey) (ctx : BuildContext) : BaseIO Unit := do
  unless held2856 b.start key do return
  if ← b.reach key true then b.walk key ctx

/-- The hook at a store hit in `bypass` and `store` (`keepHitHook2856`): counts a hit of a kept key, with no walk. -/
def Build2856.count (b : Build2856) (key : BuildKey) (_ : BuildContext) : BaseIO Unit := do
  unless held2856 b.start key do return
  (b.reached.get (hash key)).atomically (modify fun (s, n) => (s, n + 1))

/-! ## The start of a build (rule 6) -/

/-- The kept results of `k`'s sources that differ from their `lstat` now (`readSourceStamp?`'s identity, a link count
above 1, or no regular file): the named units, and those that are no regular file. -/
def namedSources2856 (k : Kept2856) : BaseIO (Array Bool × Array Bool × Nat) := do
  let mut srcs : Array (Nat × FilePath × SrcId2856) := #[]
  for i in [0:k.units.size] do
    let u := k.units[i]!
    if u.keys > 0 then
      if let some (p, id) := u.src? then srcs := srcs.push (i, p, id)
  let found ← parallel2856 srcs fun c => c.filterMapM fun (i, p, id) => do
    match ← p.symlinkMetadata.toBaseIO with
    | .ok md =>
      let now := SrcId2856.ofMetadata md
      if !now.file then return some (i, true)
      if !now.same id || now.links > 1 then return some (i, false) else return none
    | .error _ => return some (i, false)
  let mut named := Array.replicate k.units.size false
  let mut links := Array.replicate k.units.size false
  for c in found do
    for (i, link) in c do
      named := named.set! i true
      if link then links := links.set! i true
  return (named, links, srcs.size)

/-- The units above each unit, from the stored edges. -/
def upEdges2856 (k : Kept2856) : Array (Array Nat) := Id.run do
  let mut up : Array (Array Nat) := Array.replicate k.units.size #[]
  for i in [0:k.units.size] do
    for v in k.down k.units[i]! do
      if v < up.size then up := up.modify v (·.push i)
  return up

/-- The pairs file of a build's start (`N2856_KEEPREUSE_KEYS`): the pairs of the kept keys and of those the keep did
not keep. -/
def writeKeys2856 (file : String) (store : BuildStore) (excluded : Std.HashMap String Nat) : BaseIO Unit := do
  let j := Json.mkObj [("kept", pairsJson2856 (countPairs2856 (storeKeys2856 store))),
    ("excluded", pairsJson2856 excluded)]
  discard <| (IO.FS.writeFile file j.compress).toBaseIO

/--
keepreuse2856: the start of a build (`keepStartHook2856`, before the build's job starts): its fallback, or the store
that it starts with, and its hooks.
-/
public def keepBegin2856 (storeRef : IO.Ref BuildStore) (ctx : BuildContext) : BaseIO Unit := do
  keepStartHook2856.set none
  contentHashCreates2856.set 0
  usageParallelTasks2856.set 0
  let index ← builds2856.modifyGet fun n => (n + 1, n + 1)
  let t0 ← IO.monoNanosNow
  let ws := ctx.workspace
  let cfg := cfgView2856 ctx.toBuildConfig
  let includes := includeHash2856 ctx
  let mut prev? ← kept2856.modifyGet fun k => (k, none)
  let pending ← pending2856.modifyGet fun p => (p, none)
  let ignored ← ignoredValues2856
  let new (fallback : Option String) (start : BuildStore) (prev? : Option Kept2856) (dirty : Array Bool)
      (stats : StartStats2856) (cc? : Option Hash) : BaseIO Build2856 := do
    return {
      index, parts := keepParts2856, mode := if keepParts2856 == .all then keepMode2856 else .check, fallback, ws,
      storeRef, outputsEnabled := ctx.outputsFile?.isSome, start, prev?, dirty,
      recs := ← BuildRecs2856.new, reached := ← Shards.new 64 ({}, 0), registeredReplayed := ← IO.mkRef 0,
      recordsWritten := ← IO.mkRef 0, walkNs := ← IO.mkRef 0, stats, cfg, includes, cc?, ignored,
      moduleBuildState? := ctx.moduleBuildState?
    }
  if keepParts2856 == .off then
    build2856.set (some (← new none {} none #[] {} none))
    return
  let mut fallback : Option String := none
  if let some f := keepDrop2856 then
    if ← f.pathExists then
      discard <| (IO.FS.removeFile f).toBaseIO
      prev? := none
      fallback := some "drop"
  if fallback.isNone then
    match prev? with
    | none => fallback := some (pending.getD (if index == 1 then "first" else "empty"))
    | some k =>
      if ctx.outputsFile?.isSome || k.cfg != cfg || k.includes != includes then
        prev? := none
        fallback := some "options"
      else if k.ignored != ignored then
        prev? := none
        fallback := some "env"
  -- The C compiler's identity (`CcIdentity.lean:18-59`), read at each `check` start with kept results: where the kept
  -- results hold a native key, a difference from the keeping build's is a fallback (`options`)
  let mut stats : StartStats2856 := {}
  let mut cc? : Option Hash := none
  if let some k := prev? then
    if keepParts2856 == .all && keepMode2856 == .check then
      stats := {stats with ccIdentityRead := true}
      cc? ← ccIdentity2856 ws.lakeEnv.lean.cc
      if k.native && (cc?.isNone || cc? != k.cc?) then
        prev? := none
        fallback := some "options"
  let some k := prev? | do
    let b ← new fallback {} none #[] {stats with startNs := (← IO.monoNanosNow) - t0} cc?
    build2856.set (some b)
    if keepParts2856 == .all then setRecordHooks2856 (some b.recs)
    return
  let store := k.store
  let k := {k with store := {}}
  let keptKeys := DPHashMap.foldl (fun n _ _ => n + 1) 0 store
  -- The marks of the keep that this build starts with, in `bypass` too (contract Amendment 6)
  let marked := k.units.filter fun u => u.keys > 0 && u.linked
  let serviceMarks := (k.units.filter fun u => u.keys > 0 && u.serviceMark).size
  stats := {stats with keptKeys, keptUnits := (k.units.filter (·.keys > 0)).size, linkedUnits := marked.size,
                       linkedKeys := marked.foldl (fun (n : Nat) u => n + u.keys) 0, serviceMarks}
  let pid ← selfPid
  let keysTask? ← if keepParts2856 == .all then
      match keepKeys2856 with
      | some p =>
        some <$> BaseIO.asTask (prio := .dedicated) (writeKeys2856 s!"{p}-{pid}-{index}.json" store k.excluded)
      | none => pure none
    else pure none
  if keepParts2856 == .store || keepMode2856 == .bypass then
    storeRef.set store
    let b ← new none store (some k) #[] {stats with startNs := (← IO.monoNanosNow) - t0} cc?
    let b := {b with keysTask?}
    build2856.set (some b)
    if keepParts2856 == .all then setRecordHooks2856 (some b.recs)
    keepHitHook2856.set (some b.count)
    return
  -- `check`: the sources' `lstat`, the seeds, the dirty units by the edges, the store less their keys
  let (named, links, sourceStats) ← namedSources2856 k
  let up := upEdges2856 k
  let n := k.units.size
  -- `service`: a unit's own seed (the usage cutoff's), or its mark where this build uses the service
  let (uses, decision) ← if serviceMarks > 0 then serviceUses2856 ws ctx.toBuildConfig.noBuild else pure (false, "")
  if serviceMarks > 0 then stats := {stats with serviceDecision := some decision}
  let bit (i : Nat) (s : UInt8) := k.units[i]!.seeds &&& s != 0
  let service (i : Nat) := bit i bitService || (uses && k.units[i]!.serviceMark)
  let seeds := Array.ofFn (n := n) fun i => named[i.val]! || k.units[i.val]!.seeds != 0 || service i.val
  let dirty := closure2856 up seeds
  let target := closure2856 up (Array.ofFn (n := n) fun i => bit i.val bitTarget)
  let linked := closure2856 up (Array.ofFn (n := n) fun i => bit i.val bitLinked)
  let mut storeNow := store
  let mut dirtyUnits := 0
  let mut targetNames : Array String := #[]
  let mut linkedModules := 0
  let mut linkedKeys := 0
  let mut linkedUnits := 0
  let mut nTarget := 0
  let mut nLink := 0
  let mut nLinked := 0
  let mut nService := 0
  for i in [0:n] do
    let u := k.units[i]!
    if u.keys == 0 then continue
    if u.linked then
      linkedKeys := linkedKeys + u.keys
      linkedUnits := linkedUnits + 1
    if bit i bitTarget then nTarget := nTarget + 1
    if links[i]! then nLink := nLink + 1
    if bit i bitLinked then nLinked := nLinked + 1
    if service i then nService := nService + 1
    if u.isModule && target[i]! then
      if let .packageModule _ m := u.key then targetNames := targetNames.push m.toString
    if u.isModule && linked[i]! then linkedModules := linkedModules + 1
    if dirty[i]! then
      dirtyUnits := dirtyUnits + 1
      if u.isModule then
        for f in classFacets2856 do
          storeNow := storeNow.erase (.facet u.key f)
      else
        storeNow := storeNow.erase u.key
  storeRef.set storeNow
  -- `N2856_KEEP_CLASSES`: each unit that is not clean, with every class that holds for it; a unit that holds no kept
  -- key is dirty only by its `dropped` seed
  if let some file := keepClasses2856 then
    let mut text := ""
    for i in [0:n] do
      let u := k.units[i]!
      unless dirty[i]! do continue
      let cls : Array String := (if named[i]! then #["named"] else #[]) ++ (if target[i]! then #["target"] else #[]) ++
        (if bit i bitLinked then #["linked"] else #[]) ++ (if service i then #["service"] else #[]) ++
        (if bit i bitAbove || (k.down u).any (fun j => dirty[j]!) then #["above"] else #[]) ++
        (if bit i bitDropped then #["dropped"] else #[])
      text := text ++ (Json.mkObj [("pid", toJson pid), ("build", toJson index), ("key", toJson u.key.toString),
        ("classes", toJson cls)]).compress ++ "\n"
    discard <| (show IO Unit from do
      let h ← IO.FS.Handle.mk file .append
      h.putStr text
      h.flush).toBaseIO
  stats := {stats with
    dirtyUnits, seedTarget := nTarget, seedLink := nLink, seedLinked := nLinked, seedService := nService,
    targetModuleNames := targetNames.qsort (· < ·), linkedKeys, linkedUnits, linkedModulesChecked := linkedModules,
    sourceStats}
  let b ← new none storeNow (some k) dirty {stats with startNs := (← IO.monoNanosNow) - t0} cc?
  let b := {b with keysTask?}
  build2856.set (some b)
  setRecordHooks2856 (some b.recs)
  keepHitHook2856.set (some b.hit)

/-- keepreuse2856: has the next build's start come through `keepBegin2856` (`Server.handling`). -/
public def keepHandling2856 : BaseIO Unit :=
  keepStartHook2856.set (some keepBegin2856)

/-- keepreuse2856: whether the process keeps results between builds. -/
public def keeping2856 : BaseIO Bool :=
  return (← kept2856.get).isSome

/-- keepreuse2856: a new load of the workspace drops the kept results, whose keys hold the old workspace's objects;
the next build's line says `reload`. -/
public def keepReload2856 : BaseIO Unit := do
  if (← kept2856.modifyGet fun k => (k, none)).isSome then pending2856.set (some "reload")

/-- keepreuse2856: the build's `exit` frame is sent, or its client is gone: the start of the line's `afterExitNs`. -/
public def keepExitFrame2856 : BaseIO Unit := do
  exitAt2856.set (some (← IO.monoNanosNow))

/-! ## The keep (rule 5) -/

/-- The action, result and cancellation of a job, where it finished. -/
def jobState2856? (job : OpaqueJob) : BaseIO (Option (Bool × JobState)) := do
  unless ← IO.hasFinished job.task do return none
  match job.task.get with
  | .ok _ s => return some (true, s)
  | .error _ s => return some (false, s)

/-- Whether a job ended `.ok`, not canceled, with an action of a replay or lower (`Build/Job/Basic.lean:29-50`). -/
def quiet2856 (job : OpaqueJob) : BaseIO Bool := do
  match ← jobState2856? job with
  | some (true, s) => return !s.canceled && s.action ≤ .replay
  | _ => return false

/-- One `lstat`: the file's link count and identity, or none where it does not exist or cannot be read. -/
def lstat2856 (p : FilePath) : BaseIO (Option IO.FS.Metadata) := do
  match ← p.symlinkMetadata.toBaseIO with
  | .ok md => return some md
  | .error _ => return none

/-- The checked files of a unit whose link count is above Lake's own of rule 5 without the records (the candidates of
rule 9's read, `readLinkRecords`), with the count of the `lstat` calls that found them. -/
structure Links2856 where
  cands : Array LinkCandidate := #[]
  lstats : Nat := 0
  deriving Inhabited

def Links2856.add (a b : Links2856) : Links2856 :=
  {cands := a.cands ++ b.cands, lstats := a.lstats + b.lstats}

/-- The checked file at `p`, whose `lstat` (or Lake's own stat) is `md`, as a candidate where it has more links than
Lake's own, `lake`: 2 for an output that is its cache entry, 1 for any other file (plan v113, rule 9). -/
def candidate2856 (p : FilePath) (md : IO.FS.Metadata) (lake : UInt64) : Links2856 :=
  if md.numLinks ≤ lake then {} else
    {cands := #[{path := p, dev := md.device, ino := md.inode, links := md.numLinks, lake,
                 ctime := timeNs2856 md.statusChanged}]}

/-- The candidates (`candidate2856`) among an output at `file` and its cache entry `entry?`: Lake's own count of the
output is 2 where it is its cache entry (the same device and inode, `isCacheEntry`, `Build/Module.lean:3394-3396`),
else 1 (the artifact cache is off, or holds a copy, `Build/Common.lean:1120-1126`); a cache entry that is another file
is a checked file of its own, of count 1 (plan v126, rule 5, `linked`). -/
def outputLinked2856 (file : FilePath) (entry? : Option FilePath) : BaseIO Links2856 := do
  let md? ← lstat2856 file
  let one : Links2856 := {lstats := 1}
  let entry := entry?.getD file
  if entry == file then
    return match md? with
      | some md => one.add (candidate2856 file md 1)
      | none => one
  let out : Links2856 := {lstats := 2}
  let e? ← lstat2856 entry
  match md?, e? with
  | some md, some e =>
    if e.device == md.device && e.inode == md.inode then return out.add (candidate2856 file md 2)
    return (out.add (candidate2856 file md 1)).add (candidate2856 entry e 1)
  | some md, none => return out.add (candidate2856 file md 1)
  | none, some e => return out.add (candidate2856 entry e 1)
  | none, none => return out

/-- The candidates (`candidate2856`) among the checked files of a module's kept `elabArts`: its outputs and their cache
entries (`outputLinked2856`), their `.hash` files, its trace and its cache mapping. The outputs and their `.hash` files
are left out where Lake's own stat counted them in this build (`outputStatHook2856`), which takes an output only where
it is its cache entry (`Module.unchangedOutputs?`, `Build/Module.lean:3451-3458`). -/
def moduleLinked2856 (ws : Workspace) (store : BuildStore) (mod : Module)
    (lakeStat? : Option (Bool × Array (FilePath × IO.FS.Metadata × UInt64))) : BaseIO Links2856 := do
  let cache := ws.lakeCache
  let mut out : Links2856 := {}
  if let some (_, fs) := lakeStat? then
    for (p, md, lake) in fs do
      out := out.add (candidate2856 p md lake)
  let some job := store.getInfo? mod.elabArts | return out
  let some arts ← res2856? store mod.elabArts | return out
  let outs := #[some arts.olean, arts.oleanServer?, arts.oleanPrivate?, some arts.ilean, arts.irSig?, arts.ir?,
    arts.c?, arts.bc?].filterMap id
  unless lakeStat?.isSome do
    for a in outs do
      out := out.add (← outputLinked2856 a.path (some (cache.artifactDir / a.descr.relPath)))
  unless lakeStat?.any (·.1) do
    for a in outs do
      let entry := cache.artifactDir / a.descr.relPath
      if a.path == entry then continue
      out := {out with lstats := out.lstats + 1}
      let hashFile := FilePath.mk (a.path.toString ++ ".hash")
      if let some h ← lstat2856 hashFile then
        out := out.add (candidate2856 hashFile h 1)
  let inputHash ← match ← jobState2856? job.toOpaque with
    | some (_, s) => pure (some s.trace.hash)
    | none => pure none
  let mut files := #[mod.traceFile]
  if let some h := inputHash then files := files.push (cache.outputsFile mod.pkg.cacheScope h)
  for p in files do
    out := {out with lstats := out.lstats + 1}
    if let some md ← lstat2856 p then
      out := out.add (candidate2856 p md 1)
  return out

/-- The file of a native key (a module's object or `dynlib`, a library's `.a` or `.so`, an executable), from its kept
result. -/
def nativeFile2856 (ws : Workspace) (store : BuildStore) (key : BuildKey) : BaseIO (Option FilePath) := do
  match resolve2856 ws key with
  | (.mod mod, f) =>
    if f == Module.coExportFacet then res2856? store mod.coExport
    else if f == Module.coNoExportFacet then res2856? store mod.coNoExport
    else if f == Module.bcoFacet then res2856? store mod.bco
    else if f == Module.dynlibFacet then return (← res2856? store mod.dynlib).map (·.path)
    else return none
  | (.lib lib, f) =>
    if f == LeanLib.staticFacet then res2856? store lib.static
    else if f == LeanLib.staticExportFacet then res2856? store lib.staticExport
    else if f == LeanLib.sharedFacet then return (← res2856? store lib.shared).map (·.path)
    else return none
  | (.exe exe, f) => if f == LeanExe.exeFacet then res2856? store exe.exe else return none
  | _ => return none

/-- The metadata of the trace file at `p`, where it reads and parses (`readTraceFile`, `Build/Common.lean:220-232`). -/
def traceData2856 (p : FilePath) : BaseIO (Option BuildMetadata) := do
  let .ok text ← (IO.FS.readFile p).toBaseIO | return none
  return (Json.parse text >>= BuildMetadata.fromJson?).toOption

/-- The candidates (`candidate2856`) among a native key's checked files: its file and its cache entry, which its trace
names (`outputLinked2856`; without a trace that names one, the file alone, of count 1), its trace, its `.hash` and its
cache mapping, of the trace's input hash (1 each). -/
def nativeLinked2856 (ws : Workspace) (store : BuildStore) (key : BuildKey) : BaseIO Links2856 := do
  let some file ← nativeFile2856 ws store key | return {}
  let pkg? : Option Package := match resolve2856 ws key with
    | (.mod mod, _) => some mod.pkg
    | (.lib lib, _) => some lib.pkg
    | (.exe exe, _) => some exe.pkg
    | _ => none
  let cache := ws.lakeCache
  let traceFile := FilePath.mk (file.toString ++ ".trace")
  let data? ← traceData2856 traceFile
  let entry? := data?.bind fun d => (SavedTrace.ok d).artifactDescr?.map (cache.artifactDir / ·.relPath)
  let mut out ← outputLinked2856 file entry?
  let mut files := #[traceFile, FilePath.mk (file.toString ++ ".hash")]
  if let some d := data? then
    if let some pkg := pkg? then files := files.push (cache.outputsFile pkg.cacheScope d.depHash)
  for p in files do
    out := {out with lstats := out.lstats + 1}
    if let some md ← lstat2856 p then
      out := out.add (candidate2856 p md 1)
  return out

/-- Whether a key is native (rule 6's C compiler fallback). -/
def isNative2856 : BuildKey → Bool
  | .facet _ f => f == Module.coExportFacet || f == Module.coNoExportFacet || f == Module.bcoFacet ||
    f == Module.dynlibFacet || f == LeanLib.staticFacet || f == LeanLib.staticExportFacet ||
    f == LeanLib.sharedFacet || f == LeanExe.exeFacet
  | _ => false

/-- What the keep computes of one unit that the build ran. -/
structure UnitFill2856 where
  key : BuildKey
  /-- The other units that its rows fetch, directly or through keys that the store does not hold. -/
  down : Array BuildKey := #[]
  seeds : UInt8 := 0
  /-- Its kept keys whose filled-in row fetches a memoized key that the store does not hold. -/
  mismatch : Array BuildKey := #[]
  /-- The keys of other units that its kept keys' rows fetch, which the kept store must hold (rule 5's seed `above`). -/
  fetched : Array BuildKey := #[]
  /-- Whether the build's store does not hold one of `fetched`. -/
  above : Bool := false
  links : Links2856 := {}
  src? : Option (FilePath × SrcId2856) := none
  /-- The dependencies' `extraDep` keys whose rows the fill filled (the line's `buildCache`). -/
  caches : Array BuildKey := #[]

/-- Where the fill's time goes (the line's `keepDetail.fill`), in nanoseconds: the workspace lookups made once for the
fills (`indexNs`, wall time); and, summed over the units on whichever thread filled them, the unit's own keys
(`resolveNs`), its rows (`rowsNs`; by facet of a module's own unit, the last slot any other unit's key), each fetched
key's reason, edge and chain start (`scanNs`), the chains (`chainsNs`), the checked files' `lstat` (`linksNs`), and
the source identity and service marks (`marksNs`); with the units, rows and fetched keys counted. -/
structure FillTimes2856 where
  units : Nat := 0
  rows : Nat := 0
  keys : Nat := 0
  indexNs : Nat := 0
  resolveNs : Nat := 0
  rowsNs : Nat := 0
  scanNs : Nat := 0
  chainsNs : Nat := 0
  linksNs : Nat := 0
  marksNs : Nat := 0
  byFacet : Array Nat := #[]

/-- The sums of two arrays' entries, by index. -/
def addNats2856 (a b : Array Nat) : Array Nat := Id.run do
  let mut out := if a.size ≥ b.size then a else b
  let other := if a.size ≥ b.size then b else a
  for i in [0:other.size] do
    out := out.modify i (· + other[i]!)
  return out

def FillTimes2856.add (a b : FillTimes2856) : FillTimes2856 :=
  {units := a.units + b.units, rows := a.rows + b.rows, keys := a.keys + b.keys, indexNs := a.indexNs + b.indexNs,
   resolveNs := a.resolveNs + b.resolveNs, rowsNs := a.rowsNs + b.rowsNs, scanNs := a.scanNs + b.scanNs,
   chainsNs := a.chainsNs + b.chainsNs, linksNs := a.linksNs + b.linksNs, marksNs := a.marksNs + b.marksNs,
   byFacet := addNats2856 a.byFacet b.byFacet}

def FillTimes2856.json (t : FillTimes2856) : Json :=
  let facets := (classFacets2856.push `other).toList.zip ((List.range (classFacets2856.size + 1)).map
    (t.byFacet.getD · 0))
  Json.mkObj [("units", toJson t.units), ("rows", toJson t.rows), ("keys", toJson t.keys),
    ("indexNs", toJson t.indexNs), ("resolveNs", toJson t.resolveNs), ("rowsNs", toJson t.rowsNs),
    ("scanNs", toJson t.scanNs), ("chainsNs", toJson t.chainsNs), ("linksNs", toJson t.linksNs),
    ("marksNs", toJson t.marksNs),
    ("rowsByFacetNs", Json.mkObj (facets.map fun (f, n) => (f.toString, toJson n)))]

/-- The index of a keep's fills (`ModIndex2856`): the module of each of `units` that is a module's unit, and the
modules of each name that the header of one of them imports, each found once, on Lake's thread pool. -/
def moduleIndex2856 (ws : Workspace) (store : BuildStore) (us : Array BuildKey) : BaseIO ModIndex2856 := do
  let found ← parallelCpus2856 us fun c => do
    let mut mods : Array (BuildKey × Module) := #[]
    let mut names : Std.HashSet Name := {}
    for u in c do
      let (.mod mod, _) := resolve2856 ws (.facet u .anonymous) | continue
      mods := mods.push (u, mod)
      if let some header ← header2856? store mod then
        for imp in header.imports do names := names.insert imp.module
    return (mods, names.toArray)
  let mut units : Std.HashMap BuildKey Module := {}
  let mut names : Std.HashSet Name := {}
  for (mods, ns) in found do
    for (u, mod) in mods do units := units.insert u mod
    for n in ns do names := names.insert n
  let lists ← parallelCpus2856 names.toArray fun c => do
    let mut out : Array (Name × Array Module) := #[]
    for n in c do out := out.push (n, ws.findModules n)
    return out
  let mut byName : Std.HashMap Name (Array Module) := {}
  for c in lists do
    for (n, ms) in c do byName := byName.insert n ms
  return {units, byName}

/-- The grouped hook records. Lists preserve each key's hook order without a reversal or a second pass over its
records: the input is newest first, and each entry is consed onto its key's list. Sources and outputs keep the newest
entry, as the hooks' last-write-wins maps did. These maps are built on the keep's own thread before any fill task
reads them. -/
structure RecsSnap2856 where
  jobs : Std.HashMap BuildKey (List OpaqueJob) := {}
  lines : Std.HashMap BuildKey (List (String × String × RemoteOutcome)) := {}
  stats : Std.HashMap BuildKey (List (RemoteStats → RemoteStats)) := {}
  natives : Std.HashMap BuildKey (List NativeArtifact) := {}
  sources : Std.HashMap BuildKey SrcId2856 := {}
  outputs : Std.HashMap BuildKey (Bool × Array (FilePath × IO.FS.Metadata × UInt64)) := {}
  service : Std.HashSet BuildKey := {}
  counts : List (String × Json) := []

def groupRecords2856 (xs : List (BuildKey × α)) : Std.HashMap BuildKey (List α) × Nat := Id.run do
  let mut out : Std.HashMap BuildKey (List α) := {}
  let mut n := 0
  for (key, a) in xs do
    out := out.insert key (a :: out.getD key [])
    n := n + 1
  return (out, n)

def groupLatest2856 (xs : List (BuildKey × α)) : Std.HashMap BuildKey α × Nat := Id.run do
  let mut out : Std.HashMap BuildKey α := {}
  let mut n := 0
  for (key, a) in xs do
    unless out.contains key do out := out.insert key a
    n := n + 1
  return (out, n)

def BuildRecs2856.snap (r : BuildRecs2856) : BaseIO RecsSnap2856 := do
  let (jobs, nj) := groupRecords2856 (← r.jobs.atomically (modifyGet fun xs => (xs, [])))
  let (lines, nl) := groupRecords2856 (← r.lines.atomically (modifyGet fun xs => (xs, [])))
  let (stats, nt) := groupRecords2856 (← r.stats.atomically (modifyGet fun xs => (xs, [])))
  let (natives, nn) := groupRecords2856 (← r.natives.atomically (modifyGet fun xs => (xs, [])))
  let (sources, ns) := groupLatest2856 (← r.sources.atomically (modifyGet fun xs => (xs, [])))
  let (outputs, no) := groupLatest2856 (← r.outputs.atomically (modifyGet fun xs => (xs, [])))
  let mut service : Std.HashSet BuildKey := {}
  let mut nv := 0
  for key in ← r.service.atomically (modifyGet fun xs => (xs, [])) do
    service := service.insert key
    nv := nv + 1
  return {jobs, lines, stats, natives, sources, outputs, service, counts := [
    ("records", toJson (nj + nl + nt + nn + ns + no + nv)),
    ("jobs", toJson nj), ("lines", toJson nl), ("stats", toJson nt), ("natives", toJson nn),
    ("sources", toJson ns), ("outputs", toJson no), ("service", toJson nv)]}

/-- Whether `key` is a package's `extraDep`, whose row reads the build-cache branch (`cacheBranch2856?`). -/
@[inline] def isPkgExtraDep2856 : BuildKey → Bool
  | .facet (.package _) f => f == Package.extraDepFacet
  | _ => false

/-- The chain from `f`, a key that the store does not hold: the units of the keys that the rows on it fetch, whether
one of those rows fetches a key of a kind that is never kept (`target`), and the packages' `extraDep` keys whose rows
it filled. It goes on through each key that the store does not hold unless that key's unit has a fill of its own
(`filled`). A unit's own keys end the chain (a module's unit that is filled, or a held key), so the result is the same
for every unit that reaches `f`, less that unit itself. -/
def chainFrom2856 (ws : Workspace) (store : BuildStore) (idx : ModIndex2856) (filled : BuildKey → Bool)
    (f : BuildKey) : BaseIO (Array BuildKey × Bool × Array BuildKey) := do
  let mut units : Std.HashSet BuildKey := {}
  let mut target := false
  let mut caches : Array BuildKey := #[]
  let mut seen : Std.HashSet BuildKey := ({} : Std.HashSet BuildKey).insert f
  let mut chain := #[f]
  while !chain.isEmpty do
    let key := chain.back!
    chain := chain.pop
    if isPkgExtraDep2856 key then caches := caches.push key
    let x ← fillRow2856 ws store key none idx
    if x.lakefile then target := true
    for g in x.keys do
      if (neverKept2856? g).isSome then
        target := true
        continue
      let v := unitKey2856 g
      units := units.insert v
      if !held2856 store g && !seen.contains g && !filled v then
        seen := seen.insert g
        chain := chain.push g
  return (units.toArray, target, caches)

/--
The rows of unit `u` (plan v126, rule 5, "How the keep walks the reach"), filled in against `store` as the build left
it: the row of each of its keys (a module's own unit: every facet but its link keys, held or not; any other unit: its
key); for each key that a row fetches, a key of a kind that is never kept gives `target`, any other key an edge to its
unit, and where the store does not hold the key, the chain goes on through its row unless the key's unit has a fill of
its own (`filled`). With `chain?`, each chain is walked once per keep and shared between the units that reach it
(`chainFrom2856` behind a memo); without it (`N2856_KEEP_WALK=rows`), the unit walks its own chains. The rows of a
module's facets are filled with the module that the unit names (`fillRow2856`'s `mod?`). With `again` (*fill again*),
only the rows: the unit's `linked` mark and source identity stand. Its stages' times go to `acc`.
-/
def fillUnit2856 (ws : Workspace) (store : BuildStore) (r : RecsSnap2856) (idx : ModIndex2856)
    (filled : BuildKey → Bool) (chain? : Option (BuildKey → BaseIO (Array BuildKey × Bool × Array BuildKey)))
    (again : Bool) (acc : IO.Ref FillTimes2856) (u : BuildKey) : BaseIO UnitFill2856 := do
  let t0 ← IO.monoNanosNow
  let mod? : Option Module := match idx.units[u]? with
    | some mod => some mod
    | none => match resolve2856 ws (.facet u .anonymous) with
      | (.mod mod, _) => some mod
      | _ => none
  -- A module's unit key is its module's key (`resolve2856` found the module by the key's package and name)
  let keys : Array BuildKey := if mod?.isSome then classFacets2856.map (BuildKey.facet u ·) else #[u]
  let hint := mod?.map (u, ·)
  let mut seeds : UInt8 := 0
  let mut mismatch : Array BuildKey := #[]
  let mut fetched : Array BuildKey := #[]
  let mut above := false
  let mut down : Std.HashSet BuildKey := Std.HashSet.emptyWithCapacity 64
  -- The keys that the chains start from; a key of `u` is none (`v == u` below), so none is seen at first
  let mut seen : Std.HashSet BuildKey := {}
  let mut starts : Array BuildKey := #[]
  let mut caches : Array BuildKey := if isPkgExtraDep2856 u then #[u] else #[]
  let t1 ← IO.monoNanosNow
  let mut rowsNs := 0
  let mut scanNs := 0
  let mut nKeys := 0
  let mut byFacet : Array Nat := Array.replicate (classFacets2856.size + 1) 0
  for i in [0:keys.size] do
    let key := keys[i]!
    let a ← IO.monoNanosNow
    let x ← fillRow2856 ws store key hint idx
    let b ← IO.monoNanosNow
    if x.lakefile then seeds := seeds ||| bitTarget
    let heldKey := held2856 store key
    nKeys := nKeys + x.keys.size
    for f in x.keys do
      let row? := rowOf2856? f
      if (neverKeptRow2856? row?).isSome then
        seeds := seeds ||| bitTarget
        continue
      let v := unitKeyRow2856 f row?
      if v == u then
        if heldKey && !held2856 store f then mismatch := mismatch.push key
        continue
      let heldF := held2856 store f
      if heldKey then
        fetched := fetched.push f
        if !heldF then
          mismatch := mismatch.push key
          above := true
      down := down.insert v
      if !heldF && !seen.contains f && !filled v then
        seen := seen.insert f
        starts := starts.push f
    let c ← IO.monoNanosNow
    rowsNs := rowsNs + (b - a)
    scanNs := scanNs + (c - b)
    let slot := if mod?.isSome then i else classFacets2856.size
    byFacet := byFacet.modify slot (· + (b - a))
  let t2 ← IO.monoNanosNow
  match chain? with
  | some chain =>
    -- The chains through keys that the store does not hold, each walked once per keep
    for f in starts do
      let (vs, target, cs) ← chain f
      caches := caches ++ cs
      if target then seeds := seeds ||| bitTarget
      for v in vs do
        if v != u then down := down.insert v
  | none =>
    -- The unit's own chains, with one set of keys seen
    let mut stack := starts
    while !stack.isEmpty do
      let key := stack.back!
      stack := stack.pop
      if isPkgExtraDep2856 key then caches := caches.push key
      let x ← fillRow2856 ws store key none idx
      if x.lakefile then seeds := seeds ||| bitTarget
      for f in x.keys do
        if (neverKept2856? f).isSome then
          seeds := seeds ||| bitTarget
          continue
        let v := unitKey2856 f
        if v == u then continue
        down := down.insert v
        if !held2856 store f && !seen.contains f && !filled v then
          seen := seen.insert f
          stack := stack.push f
  let mut out : UnitFill2856 := {key := u, down := down.toArray, seeds, mismatch, fetched, above, caches}
  let t3 ← IO.monoNanosNow
  let times : FillTimes2856 := {units := 1, rows := keys.size, keys := nKeys, resolveNs := t1 - t0, rowsNs, scanNs,
                                chainsNs := t3 - t2, byFacet}
  if again then
    acc.modify (·.add times)
    return out
  if let some mod := mod? then
    out := {out with links := (← moduleLinked2856 ws store mod r.outputs[u]?)}
    for key in keys do
      if isNative2856 key && held2856 store key then
        out := {out with links := out.links.add (← nativeLinked2856 ws store key)}
  else if isNative2856 u then
    out := {out with links := (← nativeLinked2856 ws store u)}
  let t4 ← IO.monoNanosNow
  if let some mod := mod? then
    if let some id := r.sources[u]? then
      out := {out with src? := some (mod.leanFile, id)}
      if id.links > 1 then
        let c : LinkCandidate :=
          {path := mod.leanFile, dev := id.dev, ino := id.ino, links := id.links, lake := 1, ctime := timeNs2856 id.ctime}
        out := {out with links := out.links.add {cands := #[c]}}
    -- Seed `service`: a module whose kept line has no service record with the usage cutoff on, which a build that uses
    -- the service would send to it (`needServiceRecord`, `Build/Module.lean:3196-3199`)
    if ws.lakeEnv.remoteExec?.isSome && ws.lakeEnv.usageCutoff then
      if let some ls := r.lines[mkey mod Module.elabArtsFacet]? then
        if ls.any (·.2.2.action?.isNone) then out := {out with seeds := out.seeds ||| bitService}
  let t5 ← IO.monoNanosNow
  acc.modify (·.add {times with linksNs := t4 - t3, marksNs := t5 - t4})
  return out

/-- The figures of the keep, for the line. -/
structure KeepStats2856 where
  createdKeys : Nat := 0
  refetchedKeys : Nat := 0
  tableMismatch : Nat := 0
  kept : List (String × Json) := []
  keepNs : Nat := 0
  /-- Where the keep's time goes, in nanoseconds by stage (the line's `keepSpans`). -/
  spans : List (String × Json) := []
  /-- The keep's `candidate` and `dir` lines (contract Amendment 6), without `pid` and `build`. -/
  logLines : Array (List (String × Json)) := #[]
  /-- The chains that the keep walked, each once (the line's `keepChains`). -/
  keepChains : Nat := 0
  /-- The units filled, filled again and dropped, the edges stored and the fill's time (the line's figures). -/
  unitsFilled : Nat := 0
  unitsFilledAgain : Nat := 0
  unitsDropped : Nat := 0
  edgesStored : Nat := 0
  fillNs : Nat := 0
  /-- The build-cache branch of each dependency's `extraDep` that the keep filled (the line's `buildCache`). -/
  buildCache : List (String × Json) := []
  /-- Where each stage's time goes within it, in nanoseconds (the line's `keepDetail`): for `class` and `units`, the
  time from the stage's start to the end of each of its steps; for `fill`, its stages summed over the units
  (`FillTimes2856`); for `linkRead`, the read's (`LinkReading`). -/
  detail : List (String × Json) := []

def keptZero2856 : List (String × Json) :=
  ["storeKeys", "registeredJobs", "lines", "lineBytes", "records", "edges", "edgeBytes", "units", "sourceIdentities",
    "linkedMarks", "serviceMarks", "keepLstats", "recordedTrees", "recordedLinks", "lakeOwnLinks", "foreignLinks",
    "staleStampNames"].map fun k =>
    (k, toJson (0 : Nat))

/-- One chunk of the keep's pass over the build's store: its entries, each with its unit and whether it is of a kind
that is never kept (`info`); the keys that ran (the build's store did not hold them at its start); the units of those
of a kind that is kept, with those that rule 5 keeps none of (a key that failed, was canceled or made output, a
promoted or untraced service result); and the refetched keys (plan v108, rule 7: held at the build's start, as clean
kept keys, whose function ran all the same, their job in the store another one). -/
structure ClassPass2856 where
  entries : Array (BuildKey × OpaqueJob)
  info : Array (BuildKey × Bool)
  ran : Array (BuildKey × OpaqueJob)
  units : Std.HashSet BuildKey
  bad : Array BuildKey
  refetched : Nat

/-- The keep of build `b` (rule 5): the kept state, and the keep's figures. -/
def Build2856.keep (b : Build2856) : BaseIO (Option Kept2856 × KeepStats2856) := do
  let t0 ← IO.monoNanosNow
  let mut spans : Array (String × Json) := #[]
  let mut t := t0
  let recsSnap ← b.recs.snap
  let now ← IO.monoNanosNow
  spans := spans.push ("groupNs", toJson (now - t))
  t := now
  let final ← b.storeRef.get
  -- The C compiler's identity of the keeping build, read beside the keep's other stages where the build's start did
  -- not read it; the keep takes it only where it keeps a native key
  let ccTask? ← if b.parts == .all && b.cc?.isNone then
      some <$> BaseIO.asTask (prio := .dedicated) (ccIdentity2856 b.ws.lakeEnv.lean.cc)
    else pure none
  let service := (← serviceModules2856 b.moduleBuildState?).foldl (fun (s : NameSet) n => s.insert n) {}
  -- One pass over the build's store, by chunk of its root's branches (the store's own order of entries), on Lake's
  -- thread pool (`ClassPass2856`)
  let roots := match final.root with
    | .branch cs => cs
    | n => #[n]
  let passes ← parallelCpus2856 roots fun ns => do
    let es := ns.foldl (fun es n => n.foldl (fun es k job => es.push (k, job.toOpaque)) es)
      (#[] : Array (BuildKey × OpaqueJob))
    let mut info : Array (BuildKey × Bool) := Array.emptyWithCapacity es.size
    let mut ran : Array (BuildKey × OpaqueJob) := #[]
    let mut units : Std.HashSet BuildKey := {}
    let mut bad : Array BuildKey := #[]
    let mut refetched := 0
    for (k, job) in es do
      let row? := rowOf2856? k
      let never := (neverKeptRow2856? row?).isSome
      let u := unitKeyRow2856 k row?
      info := info.push (u, never)
      match b.start.get? k with
      | some j =>
        unless sameTask2856 j.toOpaque job do refetched := refetched + 1
      | none =>
        ran := ran.push (k, job)
        if never then continue
        unless ← quiet2856 job do bad := bad.push u
        if let .packageModule _ m := u then
          if service.contains m then bad := bad.push u
        units := units.insert u
    return ({entries := es, info, ran, units, bad, refetched} : ClassPass2856)
  let entries := (passes.map (·.entries)).flatten
  let entryInfo := (passes.map (·.info)).flatten
  let ran := (passes.map (·.ran)).flatten
  let mut st : KeepStats2856 := {createdKeys := ran.size, refetchedKeys := passes.foldl (· + ·.refetched) 0}
  let mut bad : Std.HashSet BuildKey := {}
  let mut ranUnits : Std.HashSet BuildKey := {}
  for p in passes do
    for u in p.bad do bad := bad.insert u
    ranUnits := if ranUnits.isEmpty then p.units else p.units.fold (·.insert ·) ranUnits
  let mut classDetail : Array (String × Json) := #[("passNs", toJson ((← IO.monoNanosNow) - t))]
  -- A registered job that made output
  if b.parts == .all then
    for (k, jobs) in recsSnap.jobs do
      if (neverKept2856? k).isSome then continue
      for job in jobs do
        unless ← quiet2856 job do bad := bad.insert (unitKey2856 k)
  let now ← IO.monoNanosNow
  spans := spans.push ("classNs", toJson (now - t))
  st := {st with detail := [("group", Json.mkObj recsSnap.counts),
    ("class", Json.mkObj (classDetail.push ("jobsNs", toJson (now - t))).toList)]}
  t := now
  -- The rows (plan v126, rule 5, "How the keep walks the reach"). A module's unit has a fill of its own where this keep
  -- fills it, or where the build started with one of its keys in the store and did not run it: a chain ends there,
  -- and with `N2856_KEEP_WALK=rows` at no fill. A unit that ran and is not kept (`bad`) has no fill.
  let prev := b.prev?.getD {ws := b.ws, store := {}, cfg := b.cfg, includes := b.includes}
  let startHeld (i : Nat) : Bool := prev.units[i]!.keys > 0 && !(b.dirty[i]?.getD false)
  let ranUnitsNow := ranUnits
  let badNow := bad
  let filled (v : BuildKey) : Bool :=
    !keepWalkRows2856 && (v matches .packageModule ..) &&
      if ranUnitsNow.contains v then !badNow.contains v else (prev.unitIdx[v]?).any startHeld
  -- The build-cache branch of each dependency's `extraDep` that ran: whether its run fetched `optBuildCache`
  let mut branch := prev.cacheBranch
  for (k, _) in ran do
    if let .facet pk@(.package _) f := k then
      if f == Package.extraDepFacet then
        branch := branch.insert k (held2856 final (.facet pk Package.optBuildCacheFacet))
  cacheBranch2856.set branch
  -- Fill again: each unit that the build started with in the store and did not run, one of whose stored edges names a
  -- unit that the build ran (with `rows`, each such unit)
  let mut again : Array BuildKey := #[]
  if b.parts == .all then
    for i in [0:prev.units.size] do
      let u := prev.units[i]!
      unless startHeld i && !ranUnits.contains u.key do continue
      if keepWalkRows2856 || (prev.down u).any (fun j => ranUnits.contains prev.units[j]!.key) then
        again := again.push u.key
  let toFill := if b.parts == .all then ranUnits.toArray.filter (!bad.contains ·) else #[]
  -- What the fills look up in the workspace, once: each filled unit's module, and the modules of each import's name
  let modIdx ← moduleIndex2856 b.ws final (toFill ++ again)
  let indexNs := (← IO.monoNanosNow) - t
  let memo ← Std.Mutex.new ({} : PersistentHashMap BuildKey (Array BuildKey × Bool × Array BuildKey))
  let chain (f : BuildKey) : BaseIO (Array BuildKey × Bool × Array BuildKey) := do
    if let some c ← memo.atomically (return (← get).find? f) then return c
    let c ← chainFrom2856 b.ws final modIdx filled f
    memo.atomically (modify (·.insert f c))
    return c
  let chain? := if keepWalkRows2856 then none else some chain
  let fillChunk (refill : Bool) (c : Array BuildKey) : BaseIO (Array UnitFill2856 × FillTimes2856) := do
    let acc ← IO.mkRef ({} : FillTimes2856)
    let xs ← c.mapM (fillUnit2856 b.ws final recsSnap modIdx filled chain? refill acc ·)
    return (xs, ← acc.get)
  let fillsT ← parallelCpus2856 toFill (fillChunk false)
  let fills := (fillsT.map (·.1)).flatten
  let refillsT ← parallelCpus2856 again (fillChunk true)
  let refills := (refillsT.map (·.1)).flatten
  -- The build-cache branch that the keep read for each dependency's `extraDep` whose row it filled (rule 7,
  -- `buildCache`): its key's own run's (`run`), or taken where the store holds no result of it (`absent`)
  let mut cacheKeys : Std.HashSet BuildKey := {}
  for x in fills ++ refills do
    for k in x.caches do cacheKeys := cacheKeys.insert k
  let mut keepChains := 0
  for (_, (_, _, cs)) in ← memo.atomically get do
    keepChains := keepChains + 1
    for k in cs do cacheKeys := cacheKeys.insert k
  let mut buildCache : Array (String × Json) := #[]
  for k in cacheKeys.toArray do
    if let (.pkg pkg, _) := resolve2856 b.ws k then
      if let some (taken, run) ← cacheBranch2856? final pkg then
        buildCache := buildCache.push (s!"{pkg.keyName}", Json.mkObj [
          ("branch", Json.str (if taken then "taken" else "not taken")),
          ("from", Json.str (if run then "run" else "absent"))])
  st := {st with buildCache := (buildCache.qsort (·.1 < ·.1)).toList}
  let now ← IO.monoNanosNow
  spans := spans.push ("fillNs", toJson (now - t))
  let fillTimes := (fillsT ++ refillsT).foldl (fun (a : FillTimes2856) x => a.add x.2) ({indexNs} : FillTimes2856)
  st := {st with keepChains, fillNs := now - t, unitsFilled := fills.size, unitsFilledAgain := refills.size,
                 detail := st.detail ++ [("fill", fillTimes.json)]}
  t := now
  -- Rule 9's read of the records (`readLinkRecords`, the one place that reads them), once, for the candidates of
  -- every unit that ran; a unit with a candidate that the read marks is `linked`
  let mut cands : Array LinkCandidate := #[]
  let mut owners : Array Nat := #[]
  let mut fi := 0
  let showKeys ← candidateLinesOn2856
  for x in fills do
    unless x.links.cands.isEmpty do
      -- The candidate's key, for its candidate line: the pair of the unit that checked the file (a module's unit by
      -- its `elabArts`)
      let key := if showKeys then
          (pair2856 (match x.key with
            | .packageModule .. => .facet x.key Module.elabArtsFacet
            | k => k)).getD ""
        else ""
      for c in x.links.cands do
        cands := cands.push {c with key}
        owners := owners.push fi
    fi := fi + 1
  let reading ← readLinkRecords b.ws.lakeCache.dir b.ws.root.dir b.ws.lakeCache.artifactDir cands
    (workers := cpus2856)
  let mut linkedFill : Array Bool := fills.map fun _ => false
  for k in [0:cands.size] do
    if reading.linked[k]! then linkedFill := linkedFill.set! owners[k]! true
  let foreign := reading.linked.foldl (fun (n : Nat) l => if l then n + 1 else n) 0
  -- The keep's `candidate` and `dir` lines (contract Amendment 6)
  st := {st with logLines :=
    reading.candidateLines.map (("kind", toJson "candidate") :: ·) ++
      reading.dirLines.map (("kind", toJson "dir") :: ·)}
  let now ← IO.monoNanosNow
  spans := spans.push ("linkReadNs", toJson (now - t))
  st := {st with detail := st.detail ++ [("linkRead", Json.mkObj [("filesNs", toJson reading.filesNs),
    ("parseNs", toJson reading.parseNs), ("stampsNs", toJson reading.stampsNs), ("matchNs", toJson reading.matchNs),
    ("candidates", toJson cands.size)])]}
  t := now
  -- The table's faults, of units filled and filled again: each such key is kept out, and its unit is checked at the
  -- next build (`dropped`), so that no chain stops at a key that the kept store no longer holds
  let mut mismatch : Std.HashSet BuildKey := {}
  let mut mismatchUnits : Array BuildKey := #[]
  for x in fills ++ refills do
    unless x.mismatch.isEmpty do mismatchUnits := mismatchUnits.push x.key
    for key in x.mismatch do
      mismatch := mismatch.insert key
  st := {st with tableMismatch := mismatch.size}
  -- The kept store: the store less the keys rule 5 does not keep, found by chunk (each entry's unit and kind from the
  -- pass above)
  let excludedKeys := (← parallel2856 (ranges2856 entries.size) (n := 1) fun rs => do
    let mut out : Array BuildKey := #[]
    for (lo, hi) in rs do
      for j in [lo:hi] do
        let some (k, _) := entries[j]? | continue
        let some (u, never) := entryInfo[j]? | continue
        if never || bad.contains u || mismatch.contains k then out := out.push k
    return out).flatten
  let mut store := final
  for k in excludedKeys do
    store := store.erase k
  let now ← IO.monoNanosNow
  spans := spans.push ("storeNs", toJson (now - t))
  t := now
  if b.parts == .store then
    let storeKeys := entries.size - excludedKeys.size
    st := {st with kept := keptZero2856.map fun (k, v) => if k == "storeKeys" then (k, toJson storeKeys) else (k, v),
                   spans := spans.toList}
    return (some {ws := b.ws, store, cfg := b.cfg, includes := b.includes, ignored := b.ignored}, st)
  -- The units
  let mut unitIdx := prev.unitIdx
  let mut units := prev.units
  let mut downs : Std.HashMap Nat (Array Nat) := {}
  let mut lstats := reading.lstats
  fi := 0
  -- The kept store holds each key of a kind that is kept that the build's store holds, where the keep drops no unit
  -- and no key for a mismatch: then a fetched key that it does not hold is one that the build's store does not hold
  let keptAll := bad.isEmpty && mismatch.isEmpty
  for x in fills ++ refills do
    -- A kept key whose row fetches a key of another unit that the kept store does not hold (rule 5's seed `above`)
    let above := if keptAll then x.above else x.fetched.any (!held2856 store ·)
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
      lstats := lstats + x.links.lstats
      let lk := linkedFill[fi]!
      units := units.modify i fun u =>
        {u with seeds := x.seeds ||| (if lk then bitLinked else 0), linked := lk, src? := x.src?.orElse fun _ => u.src?}
    else
      -- Fill again: the unit's `linked` mark, its usage-cutoff `service` seed and its source's identity
      -- stand
      units := units.modify i fun u => {u with seeds := x.seeds ||| (u.seeds &&& (bitLinked ||| bitService))}
    fi := fi + 1
  for u in bad.toArray ++ mismatchUnits do
    let i := (unitIdx[u]?).getD units.size
    if i == units.size then
      unitIdx := unitIdx.insert u i
      units := units.push {key := u, isModule := (u matches .packageModule ..)}
    units := units.modify i fun u => {u with seeds := u.seeds ||| bitDropped}
  let unitsFillsNs := (← IO.monoNanosNow) - t
  -- The kept keys of each unit, and whether a native key is kept: by chunk, each entry that the kept store holds (the
  -- entries are the build's store's keys, less those excluded above)
  let excludedSet : Std.HashSet BuildKey := excludedKeys.foldl (·.insert ·) {}
  let unitIdxNow := unitIdx
  let nUnits := units.size
  let counted ← parallel2856 (ranges2856 entries.size) (n := 1) fun rs => do
    let mut native := false
    let mut idxs : Array Nat := #[]
    for (lo, hi) in rs do
      for j in [lo:hi] do
        let some (k, _) := entries[j]? | continue
        if excludedSet.contains k then continue
        if isNative2856 k then native := true
        let u := match entryInfo[j]? with
          | some (u, _) => u
          | none => unitKey2856 k
        idxs := idxs.push ((unitIdxNow[u]?).getD nUnits)
    return (native, idxs)
  let mut keysOf : Array Nat := Array.replicate units.size 0
  let mut native := false
  let mut storeKeys := 0
  for (n, idxs) in counted do
    native := native || n
    storeKeys := storeKeys + idxs.size
    for i in idxs do
      if i < keysOf.size then keysOf := keysOf.modify i (· + 1)
  let unitsKeysNs := (← IO.monoNanosNow) - t
  -- The packed edges: each unit filled its new ones, each other unit its old ones. Drop: a unit none of whose keys the
  -- kept store holds keeps no edge and no reason but `dropped`
  let mut edges := ByteArray.emptyWithCapacity (prev.edges.size + 1024)
  let mut dropped := 0
  for i in [0:units.size] do
    let lo := edges.size / 4
    let keys := keysOf[i]!
    if keys == 0 then
      if bad.contains units[i]!.key || (i < prev.units.size && prev.units[i]!.keys > 0) then dropped := dropped + 1
      units := units.modify i fun u =>
        {u with lo, hi := lo, keys, seeds := u.seeds &&& bitDropped, linked := false}
      continue
    match downs[i]? with
    | some d =>
      for j in d do edges := pushU32 edges j.toUInt32
    | none =>
      if i < prev.units.size then
        for j in prev.down prev.units[i]! do edges := pushU32 edges j.toUInt32
    units := units.modify i fun u => {u with lo, hi := edges.size / 4, keys}
  st := {st with unitsDropped := dropped, edgesStored := edges.size / 4}
  -- The service requirement of each kept key: a key kept from the build's start keeps its own, a key that this build
  -- ran has one where its job took outputs with no record only because the build did not use the service; a unit is
  -- marked where one of its kept keys has one
  let mut serviceKeys : Std.HashSet BuildKey := {}
  for k in prev.serviceKeys do
    if held2856 store k && held2856 b.start k then serviceKeys := serviceKeys.insert k
  for k in recsSnap.service do
    if held2856 store k then serviceKeys := serviceKeys.insert k
  let mut serviceUnits : Std.HashSet Nat := {}
  for k in serviceKeys do
    if let some i := unitIdx[unitKey2856 k]? then serviceUnits := serviceUnits.insert i
  for i in [0:units.size] do
    units := units.modify i fun u => {u with serviceMark := serviceUnits.contains i}
  let now ← IO.monoNanosNow
  spans := spans.push ("unitsNs", toJson (now - t))
  st := {st with detail := st.detail ++ [("units", Json.mkObj [("fillsNs", toJson unitsFillsNs),
    ("keysNs", toJson unitsKeysNs), ("edgesNs", toJson (now - t))])]}
  t := now
  -- The records: a key that ran its new ones, a key served from the store its old ones
  let mut recs : Std.HashMap BuildKey KeyRecs2856 := {}
  for (k, r) in prev.recs do
    if held2856 store k && held2856 b.start k then recs := recs.insert k r
  let jobs := recsSnap.jobs
  let lines := recsSnap.lines
  let stats := recsSnap.stats
  let natives := recsSnap.natives
  let mut keysWithRecs : Std.HashSet BuildKey := {}
  for (k, _) in jobs do keysWithRecs := keysWithRecs.insert k
  for (k, _) in lines do keysWithRecs := keysWithRecs.insert k
  for (k, _) in stats do keysWithRecs := keysWithRecs.insert k
  for (k, _) in natives do keysWithRecs := keysWithRecs.insert k
  for k in keysWithRecs.toArray do
    unless held2856 store k && !held2856 b.start k do continue
    recs := recs.insert k
      {jobs := jobs.getD k [], lines := lines.getD k [], stats := stats.getD k [], natives := natives.getD k []}
  let now ← IO.monoNanosNow
  spans := spans.push ("recsNs", toJson (now - t))
  t := now
  -- The C compiler's identity of the keeping build, where a native key is kept
  let ccRead? ← match ccTask? with
    | some task => some <$> IO.wait task
    | none => pure none
  let cc? ← if native then
      match b.cc?, ccRead? with
      | some h, _ => pure (some h)
      | none, some h? => pure h?
      | none, none => ccIdentity2856 b.ws.lakeEnv.lean.cc
    else pure none
  let now ← IO.monoNanosNow
  spans := spans.push ("ccNs", toJson (now - t))
  t := now
  -- The counts of what the keep keeps
  let mut nJobs := 0
  let mut nLines := 0
  let mut nLineBytes := 0
  let mut nRecords := 0
  for (_, r) in recs do
    nJobs := nJobs + r.jobs.length
    nRecords := nRecords + r.lines.length + r.stats.length + r.natives.length
    for job in r.jobs do
      if let some (_, s) ← jobState2856? job then
        nLines := nLines + s.log.entries.size
        nLineBytes := nLineBytes + s.log.entries.foldl (fun (n : Nat) (e : LogEntry) => n + e.message.utf8ByteSize) 0
  for (k, _) in entries do
    if let .facet (.packageModule ..) f := k then
      if f == Module.elabArtsFacet && !excludedSet.contains k then nRecords := nRecords + 1
  let keptUnits := units.filter (·.keys > 0)
  st := {st with kept := [
    ("storeKeys", toJson storeKeys), ("registeredJobs", toJson nJobs), ("lines", toJson nLines),
    ("lineBytes", toJson nLineBytes), ("records", toJson nRecords), ("edges", toJson (edges.size / 4)),
    ("edgeBytes", toJson edges.size), ("units", toJson keptUnits.size),
    ("sourceIdentities", toJson (keptUnits.filter (·.src?.isSome)).size),
    ("linkedMarks", toJson (keptUnits.filter (·.linked)).size),
    ("serviceMarks", toJson (keptUnits.filter (·.serviceMark)).size), ("keepLstats", toJson lstats),
    -- The shared layout's proof (contract-round10.md, Amendments 3 and 4): the other trees' records read and the name
    -- lines they hold; the candidates whose extra links the records vouch for, those that the read marks, and the
    -- names that a stale directory stamp left uncounted
    ("recordedTrees", toJson reading.trees), ("recordedLinks", toJson reading.lines),
    ("lakeOwnLinks", toJson (cands.size - foreign)), ("foreignLinks", toJson foreign),
    ("staleStampNames", toJson reading.stale)]}
  let excluded := countPairs2856 excludedKeys
  spans := spans.push ("countsNs", toJson ((← IO.monoNanosNow) - t))
  st := {st with spans := spans.toList}
  return (some {ws := b.ws, store, unitIdx, units, edges, recs, cfg := b.cfg, includes := b.includes, native, cc?,
                excluded, cacheBranch := branch, ignored := b.ignored, serviceKeys}, st)

/--
keepreuse2856: the keep, after the build's `exit` frame, on the freeing task (rule 6's last bullet): unsets the build's
hooks and keeps of its store what rule 5 keeps, with its units, edges and records; holds the build's line for
`keepIdle2856`. Gives the ref of the kept store, which the process counts as what it holds, or none where it keeps
nothing (`off`, or no build started), and the head then frees the build's stores.
-/
public def keepEnd2856 : BaseIO (Option (IO.Ref BuildStore)) := do
  keepStartHook2856.set none
  keepHitHook2856.set none
  setRecordHooks2856 none
  let some b ← build2856.modifyGet fun b => (b, none) | do
    match ← kept2856.get with
    | some k => return some (← IO.mkRef k.store)
    | none => return none
  let t0 ← IO.monoNanosNow
  if let some t := b.keysTask? then IO.wait t
  let keysWaitNs := (← IO.monoNanosNow) - t0
  let (kept?, st) ← if b.parts == .off then pure (none, ({kept := keptZero2856} : KeepStats2856)) else do
    IO.wait (← BaseIO.asTask (prio := .dedicated) b.keep)
  let keepNs := (← IO.monoNanosNow) - t0
  let s := b.stats
  let n (v : Nat) := toJson v
  let mut hits := 0
  for m in b.reached.shards.toArray do
    hits := hits + (← m.atomically get).2
  let pid ← selfPid
  -- The build's flush of rule 9's record (`finalizeBuild`), with its check's time
  let flushed ← takeLinkFlush
  let mut tableWrites : List (String × Json) := []
  for (name, ref) in [("modulePromotions", modulePromotionWrites2856), ("nativeArtifacts", nativeArtifactWrites2856),
      ("nativePromotions", nativePromotionWrites2856), ("lostBlobRuns", lostBlobWrites2856),
      ("rejectedArchives", rejectedArchiveWrites2856)] do
    let (inserts, erases) ← ref.get
    tableWrites := (name, Json.mkObj [("inserts", toJson inserts), ("unavailableErases", toJson erases)]) :: tableWrites
  for (name, ref) in [("compilerMemo", compilerIdentityWrites2856), ("macrosMemo", macrosIdentityWrites2856),
      ("noHardLinkDirs", noHardLinkWrites2856), ("stampFiles", stampFileWrites2856)] do
    tableWrites := (name, Json.mkObj [("inserts", toJson (← ref.get))]) :: tableWrites
  logLines2856 (st.logLines.map fun l =>
    Json.mkObj (l.take 1 ++ [("pid", n pid), ("build", n b.index)] ++ l.drop 1))
  let line : List (String × Json) := [
    ("kind", Json.str "build"), ("pid", n pid), ("build", n b.index), ("mode", Json.str b.mode.name),
    ("keepParts", Json.str b.parts.name), ("fallback", (b.fallback.map Json.str).getD Json.null),
    ("keptKeys", n s.keptKeys), ("keptUnits", n s.keptUnits), ("dirtyUnits", n s.dirtyUnits),
    ("seeds", Json.mkObj [("target", n s.seedTarget), ("link", n s.seedLink), ("linked", n s.seedLinked),
      ("service", n s.seedService)]),
    ("targetModules", n s.targetModuleNames.size), ("targetModuleNames", toJson s.targetModuleNames),
    ("linkedKeys", n s.linkedKeys), ("linkedUnits", n s.linkedUnits),
    ("linkedModulesChecked", n s.linkedModulesChecked),
    ("sourceStats", n s.sourceStats), ("ccIdentityRead", toJson s.ccIdentityRead),
    ("serviceMarks", n s.serviceMarks), ("serviceDecision", (s.serviceDecision.map Json.str).getD Json.null),
    ("createdKeys", n (if b.parts == .off then 0 else st.createdKeys)),
    ("hits", n hits),
    ("registeredReplayed", n (← b.registeredReplayed.get)), ("recordsWritten", n (← b.recordsWritten.get)),
    ("refetchedKeys", n st.refetchedKeys), ("tableMismatch", n st.tableMismatch), ("kept", Json.mkObj st.kept),
    ("startNs", n s.startNs), ("walkNs", n (← b.walkNs.get)), ("keepNs", n keepNs), ("carryNs", n flushed.carryNs),
    ("carry", Json.mkObj (("checkedDirs", n flushed.checked) ::
      flushed.outcomes.fold (init := []) fun (l : List (String × Json)) k v => (k, n v) :: l)),
    ("keepSpans", Json.mkObj (("keysWaitNs", n keysWaitNs) :: st.spans)), ("keepChains", n st.keepChains),
    ("keepWalk", Json.str (if keepWalkRows2856 then "rows" else "units")), ("unitsFilled", n st.unitsFilled),
    ("unitsFilledAgain", n st.unitsFilledAgain), ("unitsDropped", n st.unitsDropped),
    ("edgesStored", n st.edgesStored), ("fillNs", n st.fillNs), ("buildCache", Json.mkObj st.buildCache),
    ("keepDetail", Json.mkObj st.detail),
    ("tableWrites", Json.mkObj tableWrites.reverse),
    ("contentHashes", Json.mkObj [("created", n (← contentHashCreates2856.get)),
      ("parallelTasks", n (← usageParallelTasks2856.get))]),
    ("outputsEnabled", toJson b.outputsEnabled),
    -- From the build's `exit` frame to the keep's start
    ("preKeepNs", n (t0 - ((← exitAt2856.get).getD t0))),
    -- Each record hook's calls and times in the build: zeros where it did not run or the times are off
    ("hookTimes", toJson hookTimes2856), ("hooksOff", toJson hooksOff2856), ("hookSpans", (← b.recs.spans.json))]
  line2856.set (some line)
  kept2856.set kept?
  match kept? with
  | some k => return some (← IO.mkRef k.store)
  | none => return none

/-- keepreuse2856: appends the line of the build that ended to `N2856_KEEPREUSE_LOG`, with `afterExitNs`: the time from
the build's `exit` frame (`keepExitFrame2856`; for a build with no frame, `t0`) to this write, just before the process
moves to `idle`. -/
public def keepIdle2856 (t0 : Nat) (spans : List (String × Nat) := []) : BaseIO Unit := do
  let exitAt? ← exitAt2856.modifyGet fun a => (a, none)
  let some fields ← line2856.modifyGet fun l => (l, none) | return
  let some file := keepLog2856 | return
  let afterExitNs := (← IO.monoNanosNow) - exitAt?.getD t0
  -- `afterKeep`: the head's freeing after the keep, before `idle` (`Server.endBuild`)
  let text := (Json.mkObj (fields ++ [("afterKeep", Json.mkObj (spans.map fun (k, v) => (k, toJson v))),
    ("afterExitNs", toJson afterExitNs)])).compress
  discard <| (show IO Unit from do
    let h ← IO.FS.Handle.mk file .append
    h.putStrLn text).toBaseIO

end Lake.Resident
