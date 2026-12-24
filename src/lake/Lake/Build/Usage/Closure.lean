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

The modules a compile loads, in the order it loads them, at the level it loads each one, computed from the closure's
`.qcontrib` records (each holds its direct imports with their flags, and `isModule`) and the parts `importArts` names:
no `.olean` is read, and no second import graph is kept (D17).

The walk is `Lean.importModulesCore`'s, flag for flag: which modules a compile loads at all, and which of their imports
it follows, depend on the module system's import levels, and a module joins the order at its first discovery, which a
later import that raises a module's level can make (it walks the module's imports again). Toolchain modules get no
slot in `importArts`; the walk reaches them through their importers' records like any other module, so membership,
and not only order, needs it.
-/

open Lean Lean.ModuleUsage System

namespace Lake.Usage

/-- A closure module's contribution record, with the SHA-256 of its bytes and the file it was read from. -/
public structure LoadedContrib where
  contrib : Contrib
  sha256 : Sha256
  path : FilePath

/-- Where a decision gets each closure module's record: `importArts` for a workspace module, the toolchain otherwise. -/
public abbrev ContribSource := Name → IO LoadedContrib

/-- A module the compile loads, with what the loader made of it (`Lean.EffectiveImport`). -/
public structure ClosureModule where
  name : Name
  /-- The level its data loads at; meaningless when `hasData` is false. -/
  level : LoadLevel
  importAll : Bool
  isExported : Bool
  /-- The `meta` flag of the import that discovered it. -/
  isMeta : Bool
  irPhases : IRPhases
  /-- Whether the loader read its `.olean` data, rather than only its IR (`meta` imports). -/
  hasData : Bool
  /-- Whether the loader read its `.ir.sig`/`.ir` parts. -/
  hasIR : Bool
  /-- The parts `importArts` names, or `none` for a toolchain module. -/
  arts? : Option ImportArtifacts
  loaded : LoadedContrib

/-- The closure: its modules in import order (`Lean.EnvironmentHeader.moduleNames`), with each one's position. -/
public structure Closure where
  root : Name
  modules : Array ClosureModule
  position : Std.HashMap Name Nat

public def Closure.find? (c : Closure) (m : Name) : Option ClosureModule :=
  c.position[m]? >>= (c.modules[·]?)

public def Closure.contains (c : Closure) (m : Name) : Bool := c.position.contains m

/-- What the walk knows of a module it visited: the loader's flags (`ImportedModule`), whether its IR parts are
loaded, and its record. -/
structure Visit where
  importAll : Bool
  isExported : Bool
  isMeta : Bool
  hasData : Bool
  needsIRTrans : Bool
  irPhases : IRPhases
  irLoaded : Bool
  loaded : LoadedContrib
  arts? : Option ImportArtifacts

structure WalkState where
  visits : Std.HashMap Name Visit := {}
  order : Array Name := #[]

abbrev WalkM := StateT WalkState IO

/-- Whether the loader's `mainModule?` is some for `v`, whose module the loader gives the parts it can read: the
`importArts` parts for a workspace module (`oleanParts`, with the server part when `serverParts`); every part on disk
for a toolchain module (`readModuleDataPartsOfMod` loads all three `.olean` parts of a `module` file,
`readIRPartsOfMod` its IR when its `.ir.sig` exists). -/
def Visit.hasMain (v : Visit) (serverParts : Bool) : Bool :=
  if v.hasData then
    if !v.loaded.contrib.isModule then true
    else if !v.importAll then true
    else match v.arts? with
      | some arts => (arts.oleanParts serverParts).size ≥ 3
      | none => true
  else if !v.irLoaded then false
  else match v.arts? with
    | some arts => !arts.irParts.isEmpty
    | none => v.loaded.contrib.isModule

/--
The closure of a compile whose header imports are `imports`, loaded at `importModulesCore`'s global level for a root
that is a `module` file or not (`isModule`), with `setup`'s `importArts` and options. Fails if a module the loader
visits has no record, or if `importArts` lacks a part the walk's level needs.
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
      let arts? := setup.importArts.find? i.module
      let loaded ← contrib i.module
      let v : Visit := {
        importAll, isExported, isMeta := i.isMeta, hasData := needsData, needsIRTrans, irPhases, irLoaded := needsIR
        loaded, arts? }
      goRec v
      modify fun s => {s with visits := s.visits.insert i.module v, order := s.order.push i.module}
  let ((), s) ← (go imports true isModule true false).run {}
  let mut modules := #[]
  let mut position := {}
  for m in s.order do
    let some v := s.visits[m]? | throw <| IO.userError s!"closure: lost the visit of {m}"
    let level : LoadLevel :=
      if !v.loaded.contrib.isModule then .plain
      else if v.importAll then .private
      else if inServer then .server
      else .exported
    if v.hasData && level matches .private then
      if let some arts := v.arts? then
        if arts.oleanPrivate?.isNone then
          throw <| IO.userError s!"closure: {m} loads with `import all`, and importArts names no .olean.private"
    let hasIR := v.irLoaded && match v.arts? with
      | some arts => !arts.irParts.isEmpty
      | none => v.loaded.contrib.isModule
    position := position.insert m modules.size
    modules := modules.push {
      name := m, level, importAll := v.importAll, isExported := v.isExported, isMeta := v.isMeta
      irPhases := v.irPhases, hasData := v.hasData, hasIR, arts? := v.arts?, loaded := v.loaded }
  return {root := setup.name, modules, position}

/-- The modules of the closure in import order, each with its level: what `module`, `modules`, `moduleIdx` and
`moduleOrder` answer from (`Question.closureAnswer`). -/
public def Closure.order (c : Closure) : Array (Name × LoadLevel) :=
  c.modules.map fun m => (m.name, m.level)

end Lake.Usage
