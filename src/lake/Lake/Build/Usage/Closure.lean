/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lean.Util.ModuleUsage.Contrib
public import Lean.Util.Path
public import Lake.Build.Usage.Contracts

/-!
# A compile's closure, from its modules' contribution records

The modules a compile loads, in the order it loads them, each with its effective import (`Lean.EffectiveImport`, which
chooses the views a question reads it through, C1 R6), computed from the closure's `.qcontrib` records (each holds its
direct imports with their flags, and `isModule`) and the parts `importArts` names: no `.olean` is read, and no second
import graph is kept (D17).

The walk is `Lean.importModulesCore`'s, flag for flag: which modules a compile loads at all, and which of their imports
it follows, depend on the module system's import levels, and a module joins the order at its first discovery, which a
later import that raises a module's level can make (it walks the module's imports again). Every module the walk visits
must have an `importArts` entry with its origin (`ModuleSetup.importArtsComplete`): the toolchain's modules are named
like the workspace's, and a module is a toolchain module because its entry says so, never because it has no entry.
-/

open Lean Lean.ModuleUsage System

namespace Lake.Usage

/-- A closure module's contribution record, with the SHA-256 of its bytes and the file it was read from. -/
public structure LoadedContrib where
  contrib : Contrib
  sha256 : Sha256
  path : FilePath

/-- Where a decision gets each closure module's record: the `.qcontrib` its `importArts` entry names. -/
public abbrev ContribSource := Name → IO LoadedContrib

/-- A module the compile loads, with what the loader made of it (`Lean.EffectiveImport`). -/
public structure ClosureModule where
  name : Name
  importAll : Bool
  isExported : Bool
  /-- The `meta` flag of the import that discovered it. -/
  isMeta : Bool
  irPhases : IRPhases
  /-- Whether the loader read its `.olean` data, rather than only its IR (`meta` imports). -/
  hasData : Bool
  /-- Whether the loader read its `.ir.sig`/`.ir` parts. -/
  hasIR : Bool
  /-- The parts its `importArts` entry names. -/
  arts : ImportArtifacts
  /-- Where they are, as its entry says. -/
  origin : ImportOrigin
  loaded : LoadedContrib

/-- `cm`'s effective import, as the compile's environment holds it (`Lean.EffectiveImport`). -/
public def ClosureModule.entry (cm : ClosureModule) : ClosureEntry := {
  module := cm.name, importAll := cm.importAll, isExported := cm.isExported, isMeta := cm.isMeta
  irPhases := cm.irPhases, hasData := cm.hasData, hasIR := cm.hasIR }

/-- The view of `cm` that a read through `s` sees (C1 R6, `Selector.view?`), or `none` when `cm` serves no such read. -/
public def ClosureModule.viewFor (cm : ClosureModule) (s : Selector) : Option View :=
  s.view? cm.loaded.contrib.isModule cm.entry

/-- The view the loader builds `cm`'s constants and extension arrays from (`ImportedModule.mainModule?`). -/
public def ClosureModule.loadedView (cm : ClosureModule) : View := (cm.viewFor .loaded).getD .ir

/-- The view the interpreter reads `cm`'s IR from (`ImportedModule.irData?`). -/
public def ClosureModule.irView (cm : ClosureModule) : View := (cm.viewFor .ir).getD cm.loadedView

/-- The closure: its modules in import order (`Lean.EnvironmentHeader.moduleNames`), with each one's position, and
whether the compile runs in the server (`Elab.inServer`, which runs every module's initializers). -/
public structure Closure where
  root : Name
  modules : Array ClosureModule
  position : Std.HashMap Name Nat
  inServer : Bool

public def Closure.find? (c : Closure) (m : Name) : Option ClosureModule :=
  c.position[m]? >>= (c.modules[·]?)

public def Closure.contains (c : Closure) (m : Name) : Bool := c.position.contains m

/-- What the walk knows of a module it visited: the loader's flags (`ImportedModule`), whether its IR parts are
loaded, its record, and its `importArts` entry. -/
structure Visit where
  importAll : Bool
  isExported : Bool
  isMeta : Bool
  hasData : Bool
  needsIRTrans : Bool
  irPhases : IRPhases
  irLoaded : Bool
  loaded : LoadedContrib
  arts : ImportArtifacts
  origin : ImportOrigin

structure WalkState where
  visits : Std.HashMap Name Visit := {}
  order : Array Name := #[]

abbrev WalkM := StateT WalkState IO

/-- Whether the loader's `mainModule?` is some for `v`, whose module the loader gives the parts `importArts` names
(`oleanParts`, with the server part when `serverParts`). -/
def Visit.hasMain (v : Visit) (serverParts : Bool) : Bool :=
  if v.hasData then
    !v.loaded.contrib.isModule || !v.importAll || (v.arts.oleanParts serverParts).size ≥ 3
  else v.irLoaded && !v.arts.irParts.isEmpty

/--
The closure of a compile whose header imports are `imports`, loaded at `importModulesCore`'s global level for a root
that is a `module` file or not (`isModule`), with `setup`'s `importArts` and options. Fails if a module the loader
visits has no `importArts` entry, an entry without its origin or no record, or if `importArts` lacks a part the walk's
level needs.
-/
public partial def Closure.ofSetup (setup : ModuleSetup) (contrib : ContribSource) (imports : Array Import)
    (isModule : Bool) : IO Closure := do
  let inServer := isModule && match setup.options.values.find? `Elab.inServer with
    | some (.ofBool b) => b
    | _ => false
  -- `importModulesCore`'s global level: `.private` outside the module system, else `.server` or `.exported`
  let globalPrivate := !isModule
  let aboveExported := globalPrivate || inServer
  let rec go (imports : Array Import) (importAll isExported needsData needsIRTrans : Bool) : WalkM Unit := do
    for i in imports do
      let needsData := needsData && (i.isExported || importAll)
      let importAll := globalPrivate || importAll && i.importAll
      let isExported := isExported && i.isExported
      let needsIRTrans := needsIRTrans || (needsData && i.isMeta)
      let needsIR := needsIRTrans || importAll || aboveExported
      if !needsData && !needsIR then continue
      let irPhases : IRPhases :=
        if importAll then .all else if needsIRTrans then .comptime else .runtime
      -- the loader walks the imports of the module record it had before any bump, with this import's flags
      let goRec (v : Visit) : WalkM Unit := do
        if v.hasMain aboveExported then
          go v.loaded.contrib.imports importAll isExported needsData needsIRTrans
      if let some v := (← get).visits[i.module]? then
        let importAll := importAll || v.importAll
        let isExported := isExported || v.isExported
        let needsData := needsData || v.hasData
        let needsIRTrans := needsIRTrans || v.needsIRTrans
        let needsIR := needsIRTrans || importAll
        let irPhases := if irPhases == v.irPhases then irPhases else .all
        if importAll != v.importAll || isExported != v.isExported || needsIRTrans != v.needsIRTrans ||
            needsData != v.hasData || irPhases != v.irPhases then
          modify fun s => {s with visits := s.visits.insert i.module {v with
            importAll, isExported, irPhases, needsIRTrans, hasData := needsData, irLoaded := v.irLoaded || needsIR}}
          goRec v
        continue
      let some arts := setup.importArts.find? i.module
        | throw <| IO.userError s!"importArts names no {i.module}, which the compile loads"
      let some origin := arts.origin?
        | throw <| IO.userError s!"the importArts entry of {i.module} names no origin (importArtsComplete is not set)"
      -- MUTANT (never merge): one toolchain entry, `Lake.Util.Lift`'s, classified as a workspace entry
      let origin := if i.module == `Lake.Util.Lift then ImportOrigin.workspace else origin
      let loaded ← contrib i.module
      let v : Visit := {
        importAll, isExported, isMeta := i.isMeta, hasData := needsData, needsIRTrans, irPhases, irLoaded := needsIR
        loaded, arts, origin }
      goRec v
      modify fun s => {s with visits := s.visits.insert i.module v, order := s.order.push i.module}
  let ((), s) ← (go imports true isModule true false).run {}
  let mut modules := #[]
  let mut position := {}
  for m in s.order do
    let some v := s.visits[m]? | throw <| IO.userError s!"closure: lost the visit of {m}"
    if v.hasData && v.importAll && v.loaded.contrib.isModule && v.arts.oleanPrivate?.isNone then
      throw <| IO.userError s!"closure: {m} loads with `import all`, and importArts names no .olean.private"
    let hasIR := v.irLoaded && !v.arts.irParts.isEmpty
    position := position.insert m modules.size
    modules := modules.push {
      name := m, importAll := v.importAll, isExported := v.isExported, isMeta := v.isMeta
      irPhases := v.irPhases, hasData := v.hasData, hasIR, arts := v.arts, origin := v.origin, loaded := v.loaded }
  return {root := setup.name, modules, position, inServer}

end Lake.Usage
