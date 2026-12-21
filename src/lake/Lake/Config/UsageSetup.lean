/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lake.Config.UsageConfig
public import Lake.Config.UsageHeader
public import Std.Data.HashMap.Basic
public import Lake.Config.UsagePlan
import Lake.Util.Sha256
import Init.Data.Array.QSort
import Init.Data.String.Legacy
import Std.Data.HashSet.Basic
import Lean.Compiler.NameMangling
import Lean.Compiler.Options
import Lean.Data.Json.Parser
import Lean.Data.Json.Printer

/-! # Setup plans (`lake usage-setup`)

A module plan holds, for one module of a planning unit (the sources of one Buck target), what Lake's build would put
into its `setup.json` except the paths, computed from records with the functions the build itself calls
(`Lake.UsagePlan`):

- each import mention, resolved with Lake's resolver on the config record (`ConfigRecord.findModules`), with the
  libraries of the provider's package that it shadows; a module that two packages provide is refused, and an import
  that neither the workspace nor the toolchain inventory provides is an error;
- the import slots, by `walkSlots` from its mentions (`DirectImport.ofMention?`) over the module summaries of every module
  it reaches;
- the shared libraries and plugins it loads, by `importClosureStep`, `importLibs`, `loadOrder` and `moduleLoadLists`,
  with each library shared library's dependencies from a library record (`sharedLibDeps` over `localModules`);
- the static fields of its setup, its compile arguments, and whether the usage cutoff can apply to it.

It also writes the summary of each of its modules, which importers in other units read, and the record of each library
whose sources it holds. A summary depends only on its module's header record and its imports' summaries, so a deep edit
re-keys every importer. A library record depends on the summaries of all the library's modules, so a header edit in
any of them changes it, and replans the modules that load the library, as Lake's own shared library changes.
-/

open Lean

namespace Lake.UsagePlan

/-- The bytes of a record as the usage tools write it: its compact JSON and a newline. -/
public def recordBytes (j : Json) : ByteArray :=
  (j.compress.push '\n').toUTF8

/-- The SHA-256 digest of a record's bytes, in hexadecimal. -/
public def recordDigest (j : Json) : String :=
  (sha256Bytes (recordBytes j)).hex

/-- The refusal of a plan by the rule `rule`, about `module?`. -/
def planRefusal (rule reason : String) (module? : Option Name := none) (check? : Option String := none) : Refusal :=
  ({rule, check?, module?, artifact? := "ModulePlan"}, reason)

/-! ## The toolchain inventory -/

/-- The kind of a toolchain inventory. -/
public def toolchainInventoryKind : String := "ToolchainInventory"

/-- The modules of a toolchain: those an import may name outside the workspace. -/
public structure ToolchainInventory where
  /-- The Git hash of the toolchain (`Env.leanGithash`). -/
  toolchain : String
  modules : Array Name
  deriving Inhabited

public def ToolchainInventory.toJson (t : ToolchainInventory) : Json :=
  renderRecord toolchainInventoryKind [("toolchain", Lean.toJson t.toolchain),
    ("modules", .arr (t.modules.map nameToJson))]

public def ToolchainInventory.ofJson? (j : Json) : Except Refusal ToolchainInventory := do
  let j ← readRecord toolchainInventoryKind ["modules", "toolchain"] j
  return {
    toolchain := ← recordField toolchainInventoryKind "toolchain" j Json.getStr?
    modules := ← recordField toolchainInventoryKind "modules" j (arrayOf nameOfJson?)
  }

/-! ## The source manifest -/

/-- The kind of a source manifest. -/
public def sourceManifestKind : String := "SourceManifest"

/-- A source of the planning unit: its path, relative to the workspace directory, and its module, as the unit declares. -/
public structure SourceEntry where
  path : String
  module : Name
  deriving Inhabited, BEq, Repr

/-- The sources of a planning unit. -/
public structure SourceManifest where
  sources : Array SourceEntry
  deriving Inhabited

public def SourceManifest.toJson (m : SourceManifest) : Json :=
  renderRecord sourceManifestKind [("sources", .arr (m.sources.map fun s =>
    Json.mkObj [("path", Lean.toJson s.path), ("module", nameToJson s.module)]))]

public def SourceManifest.ofJson? (j : Json) : Except Refusal SourceManifest := do
  let j ← readRecord sourceManifestKind ["sources"] j
  let entry (j : Json) : Except String SourceEntry := do
    let j ← exactObject "a source" ["module", "path"] j
    return {path := ← (j.getObjValD "path").getStr?, module := ← nameOfJson? (j.getObjValD "module")}
  return {sources := ← recordField sourceManifestKind "sources" j (arrayOf entry)}

/-! ## Module summaries -/

/-- The kind of a module summary. -/
public def moduleSummaryKind : String := "ModuleSummary"

/-- An import mention of a module, resolved: whether a workspace module provides it (otherwise the toolchain does). -/
public structure SummaryEdge where
  module : Name
  importAll : Bool
  isExported : Bool
  isMeta : Bool
  workspace : Bool
  deriving Inhabited, BEq, Repr

/-- What importers in other planning units need of a module. -/
public structure ModuleSummary where
  module : Name
  package : Name
  library : Name
  isModule : Bool
  /-- Its import mentions in header order, resolved. -/
  edges : Array SummaryEdge
  /-- The digests of its workspace imports' summaries (`recordDigest`), in the order of `edges`, each once. -/
  imports : Array String
  deriving Inhabited, BEq, Repr

def SummaryEdge.toJson (e : SummaryEdge) : Json :=
  Json.mkObj [("module", nameToJson e.module), ("importAll", Lean.toJson e.importAll),
    ("isExported", Lean.toJson e.isExported), ("isMeta", Lean.toJson e.isMeta), ("workspace", Lean.toJson e.workspace)]

def SummaryEdge.ofJson? (j : Json) : Except String SummaryEdge := do
  let j ← exactObject "an edge" ["importAll", "isExported", "isMeta", "module", "workspace"] j
  return {
    module := ← nameOfJson? (j.getObjValD "module")
    importAll := ← (j.getObjValD "importAll").getBool?
    isExported := ← (j.getObjValD "isExported").getBool?
    isMeta := ← (j.getObjValD "isMeta").getBool?
    workspace := ← (j.getObjValD "workspace").getBool?
  }

public def ModuleSummary.toJson (s : ModuleSummary) : Json :=
  renderRecord moduleSummaryKind [("module", nameToJson s.module), ("package", nameToJson s.package),
    ("library", nameToJson s.library), ("isModule", Lean.toJson s.isModule),
    ("edges", .arr (s.edges.map (·.toJson))), ("imports", Lean.toJson s.imports)]

public def ModuleSummary.ofJson? (j : Json) : Except Refusal ModuleSummary := do
  let k := moduleSummaryKind
  let j ← readRecord k ["edges", "imports", "isModule", "library", "module", "package"] j
  return {
    module := ← recordField k "module" j nameOfJson?
    package := ← recordField k "package" j nameOfJson?
    library := ← recordField k "library" j nameOfJson?
    isModule := ← recordField k "isModule" j Json.getBool?
    edges := ← recordField k "edges" j (arrayOf SummaryEdge.ofJson?)
    imports := ← recordField k "imports" j (arrayOf Json.getStr?)
  }

/-- The workspace modules a summary imports, each once, in order (the build's `Module.imports`). -/
def ModuleSummary.workspaceImports (s : ModuleSummary) : Array Name :=
  (s.edges.foldl (init := (OrdHashSet.empty : OrdHashSet Name)) fun set e =>
    if e.workspace then set.insert e.module else set).toArray

/-! ## Library records -/

/-- The kind of a library record. -/
public def libraryRecordKind : String := "LibraryRecord"

/-- A library of the workspace: its package and its name. -/
public structure LibraryId where
  package : Name
  library : Name
  deriving Inhabited, BEq, Hashable, Repr

def LibraryId.toJson (l : LibraryId) : Json :=
  Json.mkObj [("package", nameToJson l.package), ("library", nameToJson l.library)]

def LibraryId.ofJson? (j : Json) : Except String LibraryId := do
  let j ← exactObject "a library" ["library", "package"] j
  return {package := ← nameOfJson? (j.getObjValD "package"), library := ← nameOfJson? (j.getObjValD "library")}

/-- What a library's shared library depends on (`LeanLib.recBuildShared`), and what it was computed from. -/
public structure LibraryRecord where
  library : LibraryId
  /-- The library's modules (`localModules`), each with the digest of its summary. -/
  modules : Array (Name × String)
  /-- The libraries whose shared libraries its shared library depends on, in order (`sharedLibDeps`). -/
  deps : Array LibraryId
  deriving Inhabited, BEq, Repr

public def LibraryRecord.toJson (r : LibraryRecord) : Json :=
  renderRecord libraryRecordKind [("library", r.library.toJson),
    ("modules", .arr (r.modules.map fun (m, d) => Json.mkObj [("module", nameToJson m), ("summary", Lean.toJson d)])),
    ("deps", .arr (r.deps.map (·.toJson)))]

public def LibraryRecord.ofJson? (j : Json) : Except Refusal LibraryRecord := do
  let k := libraryRecordKind
  let j ← readRecord k ["deps", "library", "modules"] j
  let modEntry (j : Json) : Except String (Name × String) := do
    let j ← exactObject "a library module" ["module", "summary"] j
    return (← nameOfJson? (j.getObjValD "module"), ← (j.getObjValD "summary").getStr?)
  return {
    library := ← recordField k "library" j LibraryId.ofJson?
    modules := ← recordField k "modules" j (arrayOf modEntry)
    deps := ← recordField k "deps" j (arrayOf LibraryId.ofJson?)
  }

/-! ## Setup plans -/

/-- The kind of a module plan. -/
public def modulePlanKind : String := "ModulePlan"

/--
The parts of an import that a plan's setup holds (`ImportArtifacts`): the slot the walk takes (`SlotKind`: the `.olean`
of a file outside the module system, `legacy`; a module-system file's public parts, `module`, or also its private one,
`all`), and of a module-system file's public slot, the parts that a build's setup hands (`HandedSlot`).
-/
public inductive PlanSlot where
  | legacy
  | module
  | all
  /-- `HandedSlot.olean` -/
  | olean
  /-- `HandedSlot.oleanIr` -/
  | oleanIr
  /-- `HandedSlot.oleanIrSig` -/
  | oleanIrSig
  /-- `HandedSlot.irOnly` -/
  | irOnly
  deriving Inhabited, BEq, Repr, DecidableEq

/-- The name of a slot in a plan record. -/
def PlanSlot.toString : PlanSlot → String
  | .legacy => "legacy"
  | .module => "module"
  | .all => "all"
  | .olean => "olean"
  | .oleanIr => "oleanIr"
  | .oleanIrSig => "oleanIrSig"
  | .irOnly => "irOnly"

def PlanSlot.ofString? : String → Except String PlanSlot
  | "legacy" => pure .legacy
  | "module" => pure .module
  | "all" => pure .all
  | "olean" => pure .olean
  | "oleanIr" => pure .oleanIr
  | "oleanIrSig" => pure .oleanIrSig
  | "irOnly" => pure .irOnly
  | s => throw s!"a slot of kind {s}"

/-- The slot that the walk takes of a module whose header makes it a module-system file (`isModule`), at the private
level (`all`) or not: the kind of the slot that the build makes from the module's files (`slotKind` of `SlotFiles.slot`). -/
public def PlanSlot.of (isModule all : Bool) : PlanSlot :=
  if !isModule then .legacy else if all then .all else .module

/-- The walk's kind of a slot (`SlotWalk.kind`): a handed slot is a module-system file's public one. -/
public def PlanSlot.kind : PlanSlot → SlotKind
  | .legacy => .legacy
  | .all => .all
  | _ => .module

/-- The slot as a setup hands it (`SlotWalk.hand`): only a module-system file's public slot changes. -/
public def PlanSlot.hand (h : HandedSlot) (p : PlanSlot) : PlanSlot :=
  if p != .module then p
  else match h with
    | .whole | .serverData => .module
    | .olean => .olean
    | .oleanIr => .oleanIr
    | .oleanIrSig => .oleanIrSig
    | .irOnly => .irOnly

/-- A shared library that a compile loads. -/
public inductive LibRef where
  /-- A library's shared library (`LeanLib.shared`). -/
  | shared (library : LibraryId)
  /-- A module's own shared library (`Module.dynlib`), and its name (`Module.dynlibName`). -/
  | module (module : Name) (name : String)
  /-- Lake's own shared library (`LakeInstall.sharedDynlib`). -/
  | lakeShared
  deriving Inhabited, BEq, Hashable, Repr

def LibRef.toJson : LibRef → Json
  | .shared l => Json.mkObj [("kind", Json.str "shared"), ("package", nameToJson l.package),
      ("library", nameToJson l.library)]
  | .module m n => Json.mkObj [("kind", Json.str "module"), ("module", nameToJson m), ("name", Json.str n)]
  | .lakeShared => Json.mkObj [("kind", Json.str "lakeShared")]

def LibRef.ofJson? (j : Json) : Except String LibRef := do
  match ← (j.getObjValD "kind").getStr? with
  | "shared" =>
    let j ← exactObject "a shared library" ["kind", "library", "package"] j
    return .shared {package := ← nameOfJson? (j.getObjValD "package"), library := ← nameOfJson? (j.getObjValD "library")}
  | "module" =>
    let j ← exactObject "a module's shared library" ["kind", "module", "name"] j
    return .module (← nameOfJson? (j.getObjValD "module")) (← (j.getObjValD "name").getStr?)
  | "lakeShared" =>
    discard <| exactObject "Lake's shared library" ["kind"] j
    return .lakeShared
  | k => throw s!"a shared library of kind {k}"

/-- An import mention of a planned module, resolved. -/
public structure PlanMention where
  module : Name
  importAll : Bool
  isExported : Bool
  isMeta : Bool
  /-- The library that provides it, or none for a toolchain module. -/
  provider? : Option LibraryId
  /-- The other libraries of the provider's package that make it buildable, and which it takes the module from. -/
  shadowed : Array Name
  deriving Inhabited, BEq, Repr

/-- The plan of one module (`lake usage-setup`), a record of its own: what its `setup.json` holds, except the paths. -/
public structure ModulePlan where
  /-- The Git hash of the toolchain it was planned for. -/
  toolchain : String
  platform : String
  module : Name
  source : String
  library : LibraryId
  isModule : Bool
  mentions : Array PlanMention
  /-- Its import slots, in module-name order. -/
  slots : Array (Name × PlanSlot)
  /-- `ModuleSetup.package?`. -/
  packageId? : Option PkgId
  /-- `ModuleSetup.options`. -/
  options : LeanOptions
  /-- The compile's arguments, `weakLeanArgs` then `leanArgs`. -/
  args : Array String
  /-- The shared libraries and the plugins it loads, in order, or why they cannot be planned. -/
  loads : Except Refusal (Array LibRef × Array LibRef)
  /-- None when the usage cutoff can apply to it, else why not. -/
  ineligible? : Option RefusalSite
  deriving Inhabited

def refusalToJson (r : Refusal) : Json :=
  Json.mkObj [("site", Lean.toJson r.1), ("reason", Lean.toJson r.2)]

def refusalOfJson? (j : Json) : Except String Refusal := do
  let j ← exactObject "a refusal" ["reason", "site"] j
  return (← RefusalSite.ofJson? (j.getObjValD "site"), ← (j.getObjValD "reason").getStr?)

def PlanMention.toJson (m : PlanMention) : Json :=
  Json.mkObj [("module", nameToJson m.module), ("importAll", Lean.toJson m.importAll),
    ("isExported", Lean.toJson m.isExported), ("isMeta", Lean.toJson m.isMeta),
    ("provider", match m.provider? with | some l => l.toJson | none => .null),
    ("shadowed", .arr (m.shadowed.map nameToJson))]

def PlanMention.ofJson? (j : Json) : Except String PlanMention := do
  let j ← exactObject "a mention" ["importAll", "isExported", "isMeta", "module", "provider", "shadowed"] j
  return {
    module := ← nameOfJson? (j.getObjValD "module")
    importAll := ← (j.getObjValD "importAll").getBool?
    isExported := ← (j.getObjValD "isExported").getBool?
    isMeta := ← (j.getObjValD "isMeta").getBool?
    provider? := ← match j.getObjValD "provider" with | .null => pure none | p => some <$> LibraryId.ofJson? p
    shadowed := ← arrayOf nameOfJson? (j.getObjValD "shadowed")
  }

def modulePlanKeys : List String :=
  ["module", "source", "library", "isModule", "mentions", "slots", "packageId", "options", "args", "loads", "eligible"]

public def ModulePlan.toJson (p : ModulePlan) : Json :=
  renderRecord modulePlanKind [("toolchain", Lean.toJson p.toolchain), ("platform", Lean.toJson p.platform),
    ("module", nameToJson p.module), ("source", Lean.toJson p.source), ("library", p.library.toJson),
    ("isModule", Lean.toJson p.isModule), ("mentions", .arr (p.mentions.map (·.toJson))),
    ("slots", .arr (p.slots.map fun (m, k) => Json.mkObj [("module", nameToJson m), ("kind", Json.str k.toString)])),
    ("packageId", Lean.toJson p.packageId?), ("options", Lean.toJson p.options), ("args", Lean.toJson p.args),
    ("loads", match p.loads with
      | .ok (d, pl) => Json.mkObj [("dynlibs", .arr (d.map (·.toJson))), ("plugins", .arr (pl.map (·.toJson)))]
      | .error r => Json.mkObj [("refusal", refusalToJson r)]),
    ("eligible", match p.ineligible? with | none => Json.bool true | some s => Lean.toJson s)]

def ModulePlan.decode (j : Json) : Except String ModulePlan := do
  let get (k : String) := j.getObjValD k
  let slot (j : Json) : Except String (Name × PlanSlot) := do
    let j ← exactObject "a slot" ["kind", "module"] j
    return (← nameOfJson? (j.getObjValD "module"), ← PlanSlot.ofString? (← (j.getObjValD "kind").getStr?))
  let loads ← match objectKeys? (get "loads") with
    | some ["refusal"] => Except.error <$> refusalOfJson? ((get "loads").getObjValD "refusal")
    | some ["dynlibs", "plugins"] => do
      let l := get "loads"
      pure (.ok (← arrayOf LibRef.ofJson? (l.getObjValD "dynlibs"), ← arrayOf LibRef.ofJson? (l.getObjValD "plugins")))
    | _ => throw "the loads of a module plan are its shared libraries and plugins, or a refusal"
  return {
    toolchain := ← (get "toolchain").getStr?
    platform := ← (get "platform").getStr?
    module := ← nameOfJson? (get "module")
    source := ← (get "source").getStr?
    library := ← LibraryId.ofJson? (get "library")
    isModule := ← (get "isModule").getBool?
    mentions := ← arrayOf PlanMention.ofJson? (get "mentions")
    slots := ← arrayOf slot (get "slots")
    packageId? := ← fromJson? (get "packageId")
    options := ← fromJson? (get "options")
    args := ← arrayOf Json.getStr? (get "args")
    loads
    ineligible? := ← match get "eligible" with | .bool true => pure none | s => some <$> RefusalSite.ofJson? s
  }

/-- Parses a module plan strictly (`readRecord`). -/
public def ModulePlan.ofJson? (j : Json) : Except Refusal ModulePlan := do
  let j ← readRecord modulePlanKind ("platform" :: "toolchain" :: modulePlanKeys) j
  match ModulePlan.decode j with
  | .ok p => pure p
  | .error e => throw <| planRefusal "record-fields" s!"a module plan: {e}"

/-! ## Planning -/

/-- The modules `roots` and everything they reach through `deps`, each after the modules it reaches (depth-first). A
cycle is an error: a module on it. -/
def postOrder (roots : Array Name) (deps : Name → Array Name) : Except Name (Array Name) := Id.run do
  let mut done : Std.HashSet Name := {}
  let mut onStack : Std.HashSet Name := {}
  let mut order := #[]
  for root in roots do
    if done.contains root then continue
    -- an explicit stack of (module, index of the next dependency to visit)
    let mut stack : Array (Name × Nat) := #[(root, 0)]
    onStack := onStack.insert root
    while true do
      let some (m, i) := stack.back? | break
      let ds := deps m
      if h : i < ds.size then
        stack := stack.set! (stack.size - 1) (m, i + 1)
        let d := ds[i]
        if done.contains d then continue
        if onStack.contains d then return .error d
        onStack := onStack.insert d
        stack := stack.push (d, 0)
      else
        stack := stack.pop
        onStack := onStack.erase m
        done := done.insert m
        order := order.push m
  return .ok order

/-- The path of `mod`'s source in a library whose source directory is `srcDir` (relative, `/`-separated). -/
def sourcePath (srcDir : String) (mod : Name) : String :=
  let file := "/".intercalate (mod.components.map (·.toString (escape := false))) ++ ".lean"
  if srcDir.isEmpty then file else srcDir ++ "/" ++ file

/-- The module whose source is at `path` under `srcDir`, if it is there. -/
def moduleOfPath? (srcDir path : String) : Option Name := do
  let rel ← if srcDir.isEmpty then some path else (path.dropPrefix? (srcDir ++ "/")).map (·.toString)
  let stem ← (rel.dropSuffix? ".lean").map (·.toString)
  let parts := stem.splitOn "/"
  if parts.any (·.isEmpty) then none
  return parts.foldl (init := .anonymous) Name.str

/--
The refusal of a plan that needs the summary of `i` (imported by `importer?`), which the unit neither holds nor is
given. The reason names the library of the config record that owns `i`, if one does, and the source the manifest lacks:
a module that its library's `needs` generate has a source only once they have run (as a build runs them before it reads
the library's sources), so a planner run before them refuses here. The refusal's check names `i`.
-/
def missingSummary (cfg : ConfigRecord) (i : Name) (importer? : Option Name) : Refusal :=
  let what := match importer? with
    | some m => s!"no summary of {i}, which {m} imports"
    | none => s!"no summary of {i}"
  let why := match cfg.findModule? i with
    | some (pkg, lib) =>
      s!": it is a module of the library {pkg.name}/{lib.name}, and its source {sourcePath lib.srcDir i} is not in this \
        unit's source manifest. Give its summary from the unit that holds it; or, if the library's needs generate it, \
        run them (`lake build @{pkg.name}/{lib.name}:extraDep`) before its header is recorded"
    | none => ": no library of the config record owns it"
  planRefusal "summary-missing" (what ++ why) (importer?.getD i) (check? := toString i)

/-- The inputs of a planning unit. -/
public structure PlanInputs where
  config : ConfigRecord
  inventory : ToolchainInventory
  manifest : SourceManifest
  headers : Array HeaderRecord
  summaries : Array ModuleSummary
  libraries : Array LibraryRecord
  /-- Whether compiles on this platform load Lake's own shared library first (Linux and macOS). -/
  loadsLakeShared : Bool
  /-- The modules to plan, when not all of the unit's; every module of the unit still gets its summary. A parity
  check plans a few modules of a large unit this way. -/
  planOnly? : Option (Std.HashSet Name) := none

/-- What a planning unit computes before it plans each module (`prepare`), with the summaries and the library records
it writes. -/
public structure PlanState where
  config : ConfigRecord
  loadsLakeShared : Bool
  locals : Std.HashMap Name (SourceEntry × LibraryId)
  mentions : Std.HashMap Name (Array PlanMention)
  summaryMap : Std.HashMap Name (ModuleSummary × String)
  pre : Std.HashMap Name (Array Name) := {}
  trans : Std.HashMap Name (Array Name) := {}
  libraryMap : Std.HashMap LibraryId LibraryRecord
  /-- The modules to plan, in the order of the source manifest. -/
  planned : Array Name
  /-- The summaries of the unit's modules, imports first. -/
  summaries : Array ModuleSummary
  /-- The library records made here. -/
  libraries : Array LibraryRecord := #[]

namespace PlanState

def libConfig (st : PlanState) (l : LibraryId) : Option (ConfigPackage × ConfigLibrary) := do
  let pkg ← st.config.packages.find? (·.name == l.package)
  let lib ← pkg.libraries.find? (·.name == l.library)
  return (pkg, lib)

def summaryOf (st : PlanState) (m : Name) : Except Refusal ModuleSummary :=
  match st.summaryMap[m]? with
  | some (s, _) => pure s
  | none => throw <| missingSummary st.config m none

def libOf (st : PlanState) (m : Name) : LibraryId :=
  (st.summaryMap[m]?.map fun (s, _) => {package := s.package, library := s.library}).getD default

def shouldPrecompileOf (st : PlanState) (m : Name) : Bool :=
  ((st.libConfig (st.libOf m)).map (·.2.shouldPrecompile)).getD false

def precompileImportsOf (st : PlanState) (m : Name) : Bool :=
  ((st.libConfig (st.libOf m)).map (·.2.precompileImports)).getD false

def wsImportsOf (st : PlanState) (m : Name) : Array Name :=
  (st.summaryMap[m]?.map (·.1.workspaceImports)).getD #[]

/-- The name of a module's own shared library (`Module.dynlibName`). -/
def dynlibNameOf (st : PlanState) (i : Name) : String :=
  mkModuleInitializationStem i ((st.libConfig (st.libOf i)).bind (·.1.id?))

def toRef (st : PlanState) : ImportLib Name → LibRef
  | .module i => .module i (st.dynlibNameOf i)
  | .library i => .shared (st.libOf i)

/-- The shared libraries through which a module's precompiled imports load (`Module.fetchImportLibs`). -/
def importLibsOf (st : PlanState) (m : Name) : Array LibRef :=
  match st.libConfig (st.libOf m) with
  | some (_, lib) =>
    let list := if lib.precompileImports then (st.trans[m]?).getD #[] else (st.pre[m]?).getD #[]
    (importLibs (some lib.name) list (fun i => (st.libOf i).library) st.shouldPrecompileOf
      lib.precompileModules lib.precompileImports).map st.toRef
  | none => #[]

/-- The shared libraries a module's own shared library links (`Module.recBuildDynlib`). -/
def moduleLibDeps (st : PlanState) (i : Name) : Array LibRef :=
  match st.libConfig (st.libOf i) with
  | some (_, ilib) =>
    (importLibs (some ilib.name) (st.wsImportsOf i) (fun j => (st.libOf j).library) st.shouldPrecompileOf true true).map
      st.toRef
  | none => #[]

/-- `st` with the transitive imports (`Module.transImports`) of `roots` and of every module they reach. A module's
closure can be most of the workspace, so they are made only where the build takes them. -/
def extendTrans (st : PlanState) (roots : Array Name) : Except Refusal PlanState := do
  let order ← match postOrder roots st.wsImportsOf with
    | .ok o => pure o
    | .error m => throw <| planRefusal "import-cycle" s!"the imports form a cycle through {m}" m
  let trans := order.foldl (init := st.trans) fun t m =>
    if t.contains m then t else
      t.insert m ((st.wsImportsOf m).foldl (init := (OrdHashSet.empty : OrdHashSet Name)) fun s i =>
        importClosureStep s i true ((t[i]?).getD #[])).toArray
  return {st with trans}

/-- The modules of the library `l` (`localModules`), when the unit's sources `manifest` hold it wholly. -/
def heldModules (st : PlanState) (manifest : SourceManifest) (l : LibraryId) : Option (Array Name) := do
  let (_, lib) ← st.libConfig l
  let files := manifest.sources.filterMap fun s => moduleOfPath? lib.srcDir s.path
  let roots := Id.run <| libraryModules lib.globs fun n => pure (files.filter fun f => n.isPrefixOf f && n != f)
  if roots.isEmpty || !roots.all (st.locals.contains ·) then none
  let (mods, hasErrors) := Id.run <| localModules roots (fun m => pure ((st.summaryMap[m]?).map (·.1.workspaceImports)))
    (fun _ => pure ()) (fun m => (st.libOf m).library == lib.name)
  if hasErrors || !mods.all (st.summaryMap.contains ·) then none
  return mods

end PlanState

/--
Prepares the planning of a unit's modules (`planModule`): checks the sources against the config record, resolves each
module's mentions as the build resolves them, makes the summaries of the unit's modules, the precompiled imports of
every module reached, the transitive imports where the build takes them, and the library records that the planned
modules' shared libraries reach or that the unit's precompiled libraries need. A refusal of the whole unit is an error.
-/
public def prepare (inp : PlanInputs) (platform : String) : Except Refusal PlanState := do
  let cfg := inp.config
  unless inp.inventory.toolchain == cfg.toolchain do
    throw <| planRefusal "toolchain-mismatch"
      s!"the toolchain inventory is of {inp.inventory.toolchain}, the config record of {cfg.toolchain}"
  unless cfg.platform == platform do
    throw <| planRefusal "platform-mismatch" s!"the config record is of {cfg.platform}, this planner of {platform}"
  let toolchainMods : Std.HashSet Name := inp.inventory.modules.foldl (·.insert ·) {}
  -- the sources: each owned by the library whose source directory holds it, one-to-one
  let headerBySource : Std.HashMap String HeaderRecord := inp.headers.foldl (fun m r => m.insert r.source r) {}
  let mut locals : Std.HashMap Name (SourceEntry × LibraryId) := {}
  let mut localOrder := #[]
  for src in inp.manifest.sources do
    let some (pkg, lib) := cfg.findModule? src.module
      | throw <| planRefusal "source-ownership" s!"no library of the config record owns {src.module}" src.module
    let want := sourcePath lib.srcDir src.module
    unless src.path == want do
      throw <| planRefusal "source-ownership"
        s!"the source of {src.module} is {src.path}, but its library {lib.name} has it at {want}" src.module
    if locals.contains src.module then
      throw <| planRefusal "source-ownership" s!"the module {src.module} has two sources" src.module
    unless headerBySource.contains src.path do
      throw <| planRefusal "record-missing" s!"the source {src.path} has no header record" src.module
    locals := locals.insert src.module (src, {package := pkg.name, library := lib.name})
    localOrder := localOrder.push src.module
  -- each of the unit's modules' mentions, resolved as the build resolves them
  let mut mentions : Std.HashMap Name (Array PlanMention) := {}
  for m in localOrder do
    let some (src, _) := locals[m]? | continue
    let some hdr := headerBySource[src.path]? | continue
    let ms ← hdr.imports.mapM fun imp => do
      let providers := cfg.findModules imp.module
      if h : providers.size = 1 then
        let (pkg, lib) := providers[0]
        let shadowed := pkg.libraries.filterMap fun l =>
          if l.name != lib.name && isBuildable l.roots l.globs imp.module then some l.name else none
        return {
          module := imp.module, importAll := imp.importAll, isExported := imp.isExported, isMeta := imp.isMeta
          provider? := some {package := pkg.name, library := lib.name}, shadowed : PlanMention }
      else if providers.size > 1 then
        throw <| planRefusal "duplicate-provider"
          s!"{imp.module} is provided by the packages {providers.map (·.1.name)}" m (check? := toString imp.module)
      else if toolchainMods.contains imp.module then
        return {
          module := imp.module, importAll := imp.importAll, isExported := imp.isExported, isMeta := imp.isMeta
          provider? := none, shadowed := #[] }
      else
        throw <| planRefusal "unknown-import"
          s!"{imp.module} is in neither the workspace nor the toolchain inventory" m (check? := toString imp.module)
    mentions := mentions.insert m ms
  -- the summaries: the ones given, and the unit's own, imports first
  let mut summaries : Std.HashMap Name (ModuleSummary × String) := {}
  for s in inp.summaries do
    if locals.contains s.module then
      throw <| planRefusal "summary-conflict" s!"a summary is given for {s.module}, a module of this unit" s.module
    summaries := summaries.insert s.module (s, recordDigest s.toJson)
  let localDeps (m : Name) : Array Name :=
    ((mentions[m]?).getD #[]).filterMap fun me => if me.provider?.isSome && locals.contains me.module then
      some me.module else none
  let order ← match postOrder localOrder localDeps with
    | .ok o => pure o
    | .error m => throw <| planRefusal "import-cycle" s!"the imports of this unit form a cycle through {m}" m
  let mut ownSummaries := #[]
  for m in order do
    let some (src, lib) := locals[m]? | continue
    let some hdr := headerBySource[src.path]? | continue
    let edges := ((mentions[m]?).getD #[]).map fun me => {
      module := me.module, importAll := me.importAll, isExported := me.isExported, isMeta := me.isMeta
      workspace := me.provider?.isSome : SummaryEdge }
    let wsImports := (edges.foldl (init := (OrdHashSet.empty : OrdHashSet Name)) fun set e =>
      if e.workspace then set.insert e.module else set).toArray
    let digests ← wsImports.mapM fun i => match summaries[i]? with
      | some (_, d) => pure d
      | none => throw <| missingSummary cfg i (some m)
    let s : ModuleSummary := {
      module := m, package := lib.package, library := lib.library, isModule := hdr.isModule
      edges, imports := digests }
    summaries := summaries.insert m (s, recordDigest s.toJson)
    ownSummaries := ownSummaries.push s
  let mut st : PlanState := {
    config := cfg, loadsLakeShared := inp.loadsLakeShared, locals, mentions, summaryMap := summaries
    libraryMap := inp.libraries.foldl (fun m r => m.insert r.library r) {}
    planned := localOrder.filter fun m => inp.planOnly?.all (·.contains m)
    summaries := ownSummaries
  }
  -- every module reached, imports first, each with a summary
  let allOrder ← match postOrder localOrder st.wsImportsOf with
    | .ok o => pure o
    | .error m => throw <| planRefusal "import-cycle" s!"the imports form a cycle through {m}" m
  for m in allOrder do discard <| st.summaryOf m
  -- the build's precompiled imports (`Module.precompileImports`) of every module reached
  let pre := allOrder.foldl (init := ({} : Std.HashMap Name (Array Name))) fun pre m =>
    pre.insert m ((st.wsImportsOf m).foldl (init := (OrdHashSet.empty : OrdHashSet Name)) fun s i =>
      importClosureStep s i (st.shouldPrecompileOf i) ((pre[i]?).getD #[])).toArray
  st := {st with pre}
  st ← st.extendTrans (st.planned.filter st.precompileImportsOf)
  -- the library records: given ones override; the others are made here for a library this unit holds wholly, those
  -- that the planned modules' shared libraries reach and those of the unit's precompiled libraries, which importers
  -- elsewhere load
  let mut todo : Array LibRef := st.planned.foldl (fun acc m => acc ++ st.importLibsOf m) #[]
  for pkg in cfg.packages do
    for lib in pkg.libraries do
      if lib.shouldPrecompile then
        todo := todo.push (.shared {package := pkg.name, library := lib.name})
  let mut seen : Std.HashSet LibRef := {}
  while true do
    let some r := todo.back? | break
    todo := todo.pop
    if seen.contains r then continue
    seen := seen.insert r
    match r with
    | .lakeShared => pure ()
    | .module i _ => todo := todo ++ st.moduleLibDeps i
    | .shared l =>
      if !st.libraryMap.contains l then
        if let some mods := st.heldModules inp.manifest l then
          st ← st.extendTrans mods
          let deps := (sharedLibDeps l.library (mods.map fun m => (st.trans[m]?).getD #[])
            fun m => (st.libOf m).library).map st.libOf
          let made : LibraryRecord :=
            {library := l, modules := mods.filterMap fun m => (st.summaryMap[m]?).map fun (_, d) => (m, d), deps}
          st := {st with libraryMap := st.libraryMap.insert l made, libraries := st.libraries.push made}
      if let some r' := st.libraryMap[l]? then
        todo := todo ++ r'.deps.map LibRef.shared
  return st

/--
The plan of the unit's module `m` (`prepare`). A module's shared libraries that cannot be planned are refused in its
plan (`dynlib-order`), with a structured reason.
-/
public def planModule (st : PlanState) (m : Name) : Except Refusal ModulePlan := do
  let some (src, libId) := st.locals[m]?
    | throw <| planRefusal "source-ownership" s!"{m} is not a module of this unit" m
  let some (pkg, lib) := st.libConfig libId
    | throw <| planRefusal "source-ownership" s!"the library of {m} is not in the config record" m
  let s ← st.summaryOf m
  let options := setupOptions {module := lib.leanOptions, overrides := {}}
  let level := importerLevel s.isModule (importsAtServerLevel s.isModule options (lib.weakLeanArgs ++ lib.leanArgs))
  -- the slots: the build's walk (`walkSlots`) over the summaries, from the mentions that a workspace module provides
  let target (e : SummaryEdge) : Option Name := if e.workspace then some e.module else none
  let mention (e : SummaryEdge) : Import := {module := e.module, importAll := e.importAll, isExported := e.isExported}
  let w : SlotWalk (Except Refusal) Name SummaryEdge PlanSlot := {
    name := id
    imports := fun i => (·.edges) <$> st.summaryOf i
    target
    importAll := (·.importAll), isExported := (·.isExported), isMeta := (·.isMeta)
    slot := fun i all => do return PlanSlot.of (← st.summaryOf i).isModule all
    kind := PlanSlot.kind
    hand := PlanSlot.hand
  }
  let direct := s.edges.filterMap fun e => DirectImport.ofMention? m {mention e with isMeta := e.isMeta} (target e)
  -- a build's `lean` compile's setup (`ImportArtsFor.build`)
  let slots ← walkSlots w level .build direct
  let slots := (slots.foldl (fun acc k v => acc.push (k, v)) #[]).qsort fun a b => Name.cmp a.1 b.1 == .lt
  -- the shared libraries
  let loads : Except Refusal (Array LibRef × Array LibRef) := do
    let dyn (reason : String) : Refusal :=
      (({rule := "dynlib-order", module? := m, artifact? := "ModulePlan"} : RefusalSite), reason)
    if lib.precompileImports && !pkg.externLibs.isEmpty then
      throw (dyn s!"its package's external libraries {pkg.externLibs} have no planned name")
    unless lib.dynlibs.isEmpty && lib.plugins.isEmpty do
      throw (dyn "its library declares shared libraries or plugins, which have no planned name")
    let impLibs := st.importLibsOf m
    -- the dependencies of every shared library reached, as the build gives them (`Dynlib.deps`)
    let mut depsOf : Std.HashMap LibRef (Array LibRef) := {}
    let mut todo := impLibs
    while true do
      let some r := todo.back? | break
      todo := todo.pop
      if depsOf.contains r then continue
      let ds ← match r with
        | .shared l => do
          let some (lpkg, llib) := st.libConfig l
            | throw (dyn s!"the library {l.package}/{l.library} is not in the config record")
          unless llib.moreLinkLibs.isEmpty && lpkg.externLibs.isEmpty do
            throw (dyn s!"the shared library of {l.library} links libraries that have no planned name")
          let some lrec := st.libraryMap[l]?
            | throw (dyn s!"no library record of {l.package}/{l.library}")
          pure (lrec.deps.map LibRef.shared)
        | .module i _ => do
          let some (ipkg, ilib) := st.libConfig (st.libOf i)
            | throw (dyn s!"the library of {i} is not in the config record")
          unless ilib.moreLinkLibs.isEmpty && ipkg.externLibs.isEmpty do
            throw (dyn s!"the shared library of {i} links libraries that have no planned name")
          discard <| st.summaryOf i
          pure (st.moduleLibDeps i)
        | .lakeShared => pure #[]
      depsOf := depsOf.insert r ds
      todo := todo ++ ds
    let nameOf : LibRef → String
      | .shared l => ((st.libConfig l).map (·.2.libName)).getD ""
      | .module _ n => n
      | .lakeShared => "Lake_shared"
    let isPlugin : LibRef → Bool
      | .shared l => ((st.libConfig l).map (·.2.isPlugin)).getD false
      | .module _ _ => true
      | .lakeShared => true
    let ordered ← match loadOrder impLibs nameOf (fun r => (depsOf[r]?).getD #[]) (fun _ => #[]) with
      | .ok o => pure o
      | .error cycle => throw (dyn s!"library dependency cycle: {cycle}")
    return moduleLoadLists ordered #[] #[] #[] isPlugin (if st.loadsLakeShared then some .lakeShared else none)
  let ineligible? : Option RefusalSite :=
    if usageEligible level lib.precompileModules then none
    else if s.isModule then some {rule := "module-system-file", module? := m, artifact? := "ModulePlan"}
    else some {rule := "precompile-modules", module? := m, artifact? := "ModulePlan"}
  return {
    toolchain := st.config.toolchain, platform := st.config.platform
    module := m, source := src.path, library := libId, isModule := s.isModule
    mentions := (st.mentions[m]?).getD #[], slots, packageId? := pkg.id?
    options, args := lib.weakLeanArgs ++ lib.leanArgs, loads
    ineligible?
  }

/-! ## Serializing a setup (`lake usage-setup-file`) -/

/-- The kind of a setup bindings record. -/
public def setupBindingsKind : String := "SetupBindings"

/-- The concrete files of one module's compile: the paths bound to each import slot, in the slot's shape, and to each
planned shared library and plugin, in the plan's order. -/
public structure SetupBindings where
  importArts : Array (Name × Array (Array String))
  dynlibs : Array String
  plugins : Array String
  deriving Inhabited

public def SetupBindings.toJson (b : SetupBindings) : Json :=
  renderRecord setupBindingsKind [
    ("importArts", .arr (b.importArts.map fun (m, ps) => Json.mkObj [("module", nameToJson m), ("paths", Lean.toJson ps)])),
    ("dynlibs", Lean.toJson b.dynlibs), ("plugins", Lean.toJson b.plugins)]

public def SetupBindings.ofJson? (j : Json) : Except Refusal SetupBindings := do
  let k := setupBindingsKind
  let j ← readRecord k ["dynlibs", "importArts", "plugins"] j
  let slot (j : Json) : Except String (Name × Array (Array String)) := do
    let j ← exactObject "a slot binding" ["module", "paths"] j
    return (← nameOfJson? (j.getObjValD "module"), ← fromJson? (j.getObjValD "paths"))
  return {
    importArts := ← recordField k "importArts" j (arrayOf slot)
    dynlibs := ← recordField k "dynlibs" j (arrayOf Json.getStr?)
    plugins := ← recordField k "plugins" j (arrayOf Json.getStr?)
  }

/-- The shape of a slot's paths (`mkMetaExportInfo`, `HandedSlot.rows?`): the `.olean` alone; or the `.olean` and
`.olean.server`, then the `.ir.sig` and `.ir`; or also the `.olean.private`; or, of a handed slot, the rows it keeps. -/
public def PlanSlot.shape : PlanSlot → List Nat
  | .legacy => [1]
  | .module => [2, 2]
  | .all => [3, 2]
  | .olean => [1, 0]
  | .oleanIr => [1, 2]
  | .oleanIrSig => [1, 1]
  | .irOnly => [0, 2]

/--
The setup of the planned module `p` with the files `b` bound to its slots and shared libraries, as the build writes it
(`StaticSetup.toSetup`). It is refused when the plan's shared libraries were refused, when a binding does not match the plan
(a missing, extra or misshapen slot, or a different number of shared libraries or plugins), or when the module's
options postpone compilation, which takes a second setup (`Module.postponeCompile`).
-/
public def serializeSetup (p : ModulePlan) (b : SetupBindings) : Except Refusal ModuleSetup := do
  let refuse (reason : String) : Refusal :=
    ({rule := "setup-binding", module? := p.module, artifact? := "SetupBindings"}, reason)
  let (dynlibs, plugins) ← p.loads
  if Compiler.compiler.postponeCompile.get p.options.toOptions then
    throw <| refuse "its options postpone compilation, which takes a second setup"
  unless b.dynlibs.size == dynlibs.size && b.plugins.size == plugins.size do
    throw <| refuse s!"{b.dynlibs.size} shared libraries and {b.plugins.size} plugins are bound, \
      the plan has {dynlibs.size} and {plugins.size}"
  let mut bound : NameMap (Array (Array String)) := {}
  for (m, ps) in b.importArts do
    if bound.contains m then throw <| refuse s!"the slot of {m} is bound twice"
    bound := bound.insert m ps
  unless bound.size == p.slots.size do
    throw <| refuse s!"{bound.size} slots are bound, the plan has {p.slots.size}"
  let mut importArts : NameMap ImportArtifacts := {}
  for (m, kind) in p.slots do
    let some ps := bound.find? m | throw <| refuse s!"the slot of {m} is not bound"
    unless ps.toList.map (·.size) == kind.shape do
      throw <| refuse s!"the slot of {m} is a {kind.toString} slot, of shape {kind.shape}, but is bound to {ps}"
    importArts := importArts.insert m (.ofArrays (ps.map (·.map System.FilePath.mk)))
  let s : StaticSetup := {name := p.module, level := importerLevel p.isModule, package? := p.packageId?, options := p.options}
  return s.toSetup importArts (b.dynlibs.map System.FilePath.mk)
    (b.plugins.map fun path => Lean.Plugin.ofFilePath (System.FilePath.mk path))

end Lake.UsagePlan
