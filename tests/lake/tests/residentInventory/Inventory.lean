module

import Lean
import Lake.Config.FacetConfig
import Lake.CLI.Resident.State

/-!
LINUX-2856: inventories Lake's process state, module facets, exits, process spawns,
and the fields whose changes invalidate a resident workspace or its build graph.
-/

public section

open Lean

namespace ResidentInventory

/-
A `module` root imports Lake at the exported level, without private declarations, bodies or IR
(src/Lean/Elab/Import.lean, processHeaderCore). `main` therefore imports the scanned modules again
at the private level, which loads all of them (src/Lean/Environment.lean, importModules), and
evaluates Lake's tables in that environment, so this file's own code calls no Lake function.
`Lake.CLI.Main`'s import closure holds every CLI module of the `lake` executable.
-/
private def scanned : Array Lean.Import :=
  #[{ module := `Lake }, { module := `Lake.CLI.Main }, { module := `Lake.CLI.Resident.State }]

private unsafe def evalUnsafe (α : Type) (env : Environment) (name : Name) : IO α :=
  IO.ofExcept <| env.evalConst α {} name (checkMeta := false)

@[implemented_by evalUnsafe]
private opaque evalIn (α : Type) (env : Environment) (name : Name) : IO α

private def check (ok : Bool) (message : String) : IO Unit := do
  unless ok do throw <| IO.userError message

-- src/Lean/PrivateName.lean, privateToUserName?: a private declaration is listed by its user name.
private def userName (name : Name) : Name :=
  privateToUserName? name |>.getD name

-- src/Lean/Environment.lean, Environment.getModuleIdxFor?: use the defining module,
-- not the declaration's namespace, so private and generated declarations also count.
private def inLake (env : Environment) (name : Name) : Bool :=
  (env.getModuleIdxFor? name).any fun i => (`Lake).isPrefixOf env.header.moduleNames[i]!

private def lakeDecls (env : Environment) : Array (Name × ConstantInfo) :=
  env.constants.fold (init := #[]) fun decls name info =>
    if inLake env name then decls.push (name, info) else decls

private def sameNames (label : String) (actual listed : Array Name) : IO Unit := do
  check (!actual.isEmpty) s!"{label}: empty inventory (imports or scanner are incomplete)"
  let mut found : Lean.NameSet := {}
  for name in actual do
    check (!found.contains name) s!"{label}: two declarations have the name {name}"
    found := found.insert name
  let mut seen : Lean.NameSet := {}
  for name in listed do
    check (!seen.contains name) s!"{label}: duplicate table entry {name}"
    seen := seen.insert name
    check (actual.contains name) s!"{label}: stale table entry {name}"
  for name in actual do
    check (listed.contains name) s!"{label}: missing table entry {name}"
  IO.println s!"residentInventory {label}: {actual.size} entries"

private def state (env : Environment) (decls : Array (Name × ConstantInfo))
    (table : Array (Name × Lake.Resident.StateClass)) : IO Unit := do
  -- src/Lean/Compiler/InitAttr.lean, builtinInitAttr and isIOUnitBuiltinInitFn:
  -- getBuiltinInitFnNameFor? alone misses the IO Unit form (its parameter is anonymous).
  let actual := decls.filterMap fun (name, _) =>
    if (builtinInitAttr.getParam? env name).isSome then some (userName name) else none
  check (actual.contains `Lake.buildLockHandle) "state: failed to discover a known builtin initializer"
  for (name, cls) in table do
    match cls with
    | .reset => pure ()
    | .kept why => check (!why.trimAscii.copy.isEmpty) s!"state: {name} is kept without a reason"
  sameNames "state" actual (table.map (·.1))

-- src/Lean/Declaration.lean, ConstantInfo.value? (allowOpaque := true), and
-- src/Lean/Util/FoldConsts.lean, Expr.getUsedConstants: inspect bodies, not types.
private def references (info : ConstantInfo) (names : Array Name) : Bool :=
  (info.value? (allowOpaque := true)).any fun body =>
    body.getUsedConstants.any fun c => names.contains (userName c)

private def sites (label : String) (decls : Array (Name × ConstantInfo))
    (callees : Array Name) (table : Array (Name × String)) : IO Unit := do
  let actual := decls.filterMap fun (name, info) =>
    if references info callees then some (userName name) else none
  for (name, behaviour) in table do
    check (!behaviour.trimAscii.copy.isEmpty) s!"{label}: {name} has no server-mode behaviour"
  sameNames label actual (table.map (·.1))

private def spawns (decls : Array (Name × ConstantInfo)) (table : Array (Name × String)) : IO Unit := do
  sites "spawns" decls #[`Lake.spawnProc, `Lake.outputProc, `Lake.runProc] table
  -- src/lake/Lake/Util/Proc.lean, Lake.spawnProc is the single raw spawn boundary.
  for (name, info) in decls do
    if references info #[`IO.Process.spawn, `IO.Process.output, `IO.Process.run] then
      check (userName name == `Lake.spawnProc) s!"spawns: {userName name} bypasses Lake.spawnProc"

-- Facet names are `Lake.Module.facetKind ++ <name>` (src/lake/Lake/Build/Data.lean, builtin_facet).
private def facets (all : Lake.FacetConfigMap) (moduleOnly : Lake.DNameMap Lake.ModuleFacetConfig)
    (table : Array (Name × Lake.Resident.FacetClass)) : IO Unit := do
  let kinds := all.foldl (init := #[]) fun kinds name cfg => kinds.push (name, cfg.kind)
  let actual := kinds.filterMap fun (name, kind) => if kind == `module then some name else none
  let moduleNames := moduleOnly.foldl (init := #[]) fun names name _ => names.push name
  sameNames "module facet registry" moduleNames actual
  sameNames "facets" actual (table.map (·.1))
  for (name, cls) in table do
    match cls with
    | .check => pure ()
    | .derived =>
      let some (_, kind) := kinds.find? (·.1 == name)
        | throw <| IO.userError s!"facets: unknown kept facet {name}"
      check (kind == `module) s!"facets: keeps a non-module facet {name}"
  -- These three depend only on module.input; residentReuse's Count probe requests all three.
  for name in #[`module.lean, `module.header, `module.imports] do
    let derived := table.any fun (n, cls) => n == name && cls matches .derived
    check derived s!"facets: expected derived facet {name}"

private def fields (env : Environment) (label structName : Name)
    (table : Array (Name × Lake.Resident.FieldClass)) : IO Unit := do
  -- src/Lean/Structure.lean, getStructureFieldsFlattened: short field names, including
  -- inherited LogConfig fields, excluding the synthetic toLogConfig subobject projection.
  let some _ := getStructureInfo? env structName
    | throw <| IO.userError s!"{label}: structure metadata is missing"
  let actual := getStructureFieldsFlattened env structName false
  for (_, cls) in table do
    match cls with
    | .load | .derived | .buildOnly => pure ()
  sameNames label.toString actual (table.map (·.1))

end ResidentInventory

open ResidentInventory in
def main : IO Unit := do
  let env ← importModules scanned {}
  let decls := lakeDecls env
  state env decls (← evalIn (Array (Name × Lake.Resident.StateClass)) env `Lake.Resident.processState)
  facets (← evalIn Lake.FacetConfigMap env `Lake.initFacetConfigs)
    (← evalIn (Lake.DNameMap Lake.ModuleFacetConfig) env `Lake.Module.initFacetConfigs)
    (← evalIn (Array (Name × Lake.Resident.FacetClass)) env `Lake.Resident.facetClass)
  sites "exits" decls #[`IO.Process.exit, `IO.Process.forceExit, `Lake.exitProcess]
    (← evalIn (Array (Name × String)) env `Lake.Resident.exitSites)
  spawns decls (← evalIn (Array (Name × String)) env `Lake.Resident.spawnSites)
  fields env `buildConfig `Lake.BuildConfig
    (← evalIn (Array (Name × Lake.Resident.FieldClass)) env `Lake.Resident.buildConfigFields)
  fields env `lakeEnv `Lake.Env
    (← evalIn (Array (Name × Lake.Resident.FieldClass)) env `Lake.Resident.lakeEnvFields)

end
