module

import Lean
import Lake.CLI.Resident.State

/-!
Inventories Lake's process state and the types of the state it keeps, exits, process
spawns, the `Lake.Env` fields whose changes invalidate a resident workspace, and the resident
process's test settings.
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

-- src/lake/Lake/Build/Job/Basic.lean and Store.lean: the types whose values are a build's jobs or results.
private def buildResultTypes : Array Name :=
  #[`Lake.Job, `Lake.JobTask, `Lake.OpaqueJob, `Lake.OpaqueJobTask, `Lake.JobResult, `Lake.BuildStore]

-- The constants of a type but those under a function type: a function field holds a capture, whose captured values
-- its type does not show.
private partial def typeConsts (e : Expr) (acc : Array Name) : Array Name :=
  match e with
  | .const name _ => acc.push name
  | .app f a => typeConsts a (typeConsts f acc)
  | .lam _ t b _ => typeConsts b (typeConsts t acc)
  | .letE _ t v b _ => typeConsts b (typeConsts v (typeConsts t acc))
  | .mdata _ b | .proj _ _ b => typeConsts b acc
  | _ => acc

-- src/Lean/Declaration.lean, ConstructorVal: the binder types of a constructor, its fields among them.
private partial def binderTypes (type : Expr) (acc : Array Expr) : Array Expr :=
  match type with
  | .forallE _ d b _ => binderTypes b (acc.push d)
  | _ => acc

-- Whether a value of `type` can hold a build's job or result: `type` names one of `buildResultTypes`,
-- itself or through the fields of a Lake inductive type or the body of a Lake type definition.
private def holdsBuildResult (env : Environment) (type : Expr) : Bool := Id.run do
  let mut todo := typeConsts type #[]
  let mut seen : Lean.NameSet := {}
  while !todo.isEmpty do
    let name := todo.back!
    todo := todo.pop
    if seen.contains name then continue
    seen := seen.insert name
    if buildResultTypes.contains (userName name) then return true
    unless inLake env name do continue
    match env.find? name with
    | some (.inductInfo info) =>
      for ctor in info.ctors do
        if let some (.ctorInfo c) := env.find? ctor then
          for field in binderTypes c.type #[] do
            todo := typeConsts field todo
    | some info =>
      if let some value := info.value? (allowOpaque := true) then todo := typeConsts value todo
    | none => pure ()
  return false

private def state (env : Environment) (decls : Array (Name × ConstantInfo))
    (table : Array (Name × Lake.Resident.StateClass)) : IO Unit := do
  -- InitAttr.lean: IO Unit initializers have anonymous attribute parameters; inspect both attributes directly.
  let actual := decls.filterMap fun (name, _) =>
    if (builtinInitAttr.getParam? env name).isSome || (regularInitAttr.getParam? env name).isSome then
      some (userName name)
    else none
  check (actual.contains `Lake.buildLockHandle) "state: failed to discover a known builtin initializer"
  check (actual.contains `Lake.checkOnly) "state: failed to discover a known regular initializer"
  -- A build context holds its jobs through a field of a type definition (`registeredJobs : JobQueue`)
  check (holdsBuildResult env (.const `Lake.BuildContext [])) "state: the type scan misses a build context's jobs"
  for (name, cls) in table do
    match cls with
    | .reset => pure ()
    | .kept why =>
      check (!why.trimAscii.copy.isEmpty) s!"state: {name} is kept without a reason"
      -- A holder of a build's jobs, store or results must be reset when the build ends, never kept
      if let some (_, info) := decls.find? (userName ·.1 == name) then
        IO.println s!"residentInventory state: kept {name} : {info.type}"
        check (!holdsBuildResult env info.type)
          s!"state: {name} is kept, but its type holds a build's jobs or results"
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
  sites "spawns" decls #[`Lake.spawnProc, `Lake.spawnProcWithStderr, `Lake.outputProc, `Lake.runProc] table
  -- src/lake/Lake/Util/Proc.lean, Lake.spawnProc is the single raw spawn boundary.
  for (name, info) in decls do
    if references info #[`IO.Process.spawn, `IO.Process.output, `IO.Process.run] then
      check (userName name == `Lake.spawnProc) s!"spawns: {userName name} bypasses Lake.spawnProc"

private def fields (env : Environment) (decls : Array (Name × ConstantInfo)) (label structName : Name)
    (table : Array (Name × Lake.Resident.FieldClass)) : IO Unit := do
  -- src/Lean/Structure.lean, getStructureFieldsFlattened: the short field names, inherited ones included.
  let some _ := getStructureInfo? env structName
    | throw <| IO.userError s!"{label}: structure metadata is missing"
  let actual := getStructureFieldsFlattened env structName false
  sameNames label.toString actual (table.map (·.1))
  -- src/lake/Lake/CLI/Resident/Server.lean, envLoadView: the resident process compares exactly the
  -- `load` fields before it keeps a workspace, so its body reads each `load` field and no other.
  let some (_, view) := decls.find? (userName ·.1 == `Lake.Resident.envLoadView)
    | throw <| IO.userError s!"{label}: Lake.Resident.envLoadView is missing"
  let read := actual.filter fun field => references view #[structName ++ field]
  for (field, cls) in table do
    match cls with
    | .load =>
      check (read.contains field) s!"{label}: {field} is load, but envLoadView does not read it"
    | .buildOnly =>
      check (!read.contains field) s!"{label}: {field} is buildOnly, but envLoadView reads it"
  IO.println s!"residentInventory {label}: envLoadView reads {read.size} fields"

-- Test settings are not `Lake.Env` fields: each one's readers are checked separately from `envLoadView`.
private def testSettings (env : Environment) (decls : Array (Name × ConstantInfo)) : IO Unit := do
  let ignored ← evalIn (Array String) env `Lake.Resident.builtinIgnored
  let some (helpName, _) := decls.find? (userName ·.1 == `Lake.helpBuild)
    | throw <| IO.userError "lakeEnv: Lake.helpBuild is missing"
  let help ← evalIn String env helpName
  for (setting, listed) in #[
      ("LAKE_RESIDENT_MEMINFO_DELAY_MS", #[`Lake.Resident.MemorySettings.read, `Lake.Resident.configLines]),
      ("LAKE_RESIDENT_HASH_PIECE_DELAY_MS", #[`Lake.Resident.Settings.read, `Lake.Resident.configLines]),
      ("LAKE_RESIDENT_TURN_DELAY_MS", #[`Lake.Resident.Settings.read, `Lake.Resident.configLines]),
      ("LAKE_RESIDENT_IDLE_LOG", #[`Lake.Resident.Settings.read, `Lake.Resident.configLines])] do
    let readers := decls.filterMap fun (name, info) =>
      if (info.value? (allowOpaque := true)).any fun body =>
          (body.find? fun e => e == .lit (.strVal setting)).isSome then
        some (userName name)
      else none
    sameNames s!"lakeEnv test setting {setting}" readers listed
    check (!ignored.contains setting) s!"lakeEnv: test setting {setting} must be part of the key"
    check ((help.splitOn "\n").any (·.startsWith s!"  {setting} test setting:"))
      s!"lakeEnv: {setting} must be documented as a test setting"

private partial def exitParent (name : Name) : Name :=
  match userName name with
  | .str parent part =>
    if part.startsWith "_" || part.startsWith "match_" then exitParent parent else userName name
  | name => name

private def statusProjection (fields : Array Name) (e : Expr) : Bool :=
  match e.consumeMData with
  | .proj name _ _ => userName name == `Lake.Resident.Status
  | e =>
    match e.getAppFn with
    | .const name _ => fields.any fun field => userName name == `Lake.Resident.Status ++ field
    | _ => false

private def writesExit (fields : Array Name) (indices : Array Nat) (body : Expr) : Bool :=
  (body.find? fun e => Id.run do
    let .const name _ := e.getAppFn | return false
    unless userName name == `Lake.Resident.Status.mk do return false
    let args := e.getAppArgs
    unless args.size == fields.size do return false
    -- A fresh status fills the exit fields with their defaults; an update copies the other fields.
    unless args.any (statusProjection fields) do return false
    return indices.any fun i => !statusProjection fields args[i]!).isSome

/-- Every exit-state write, idle-log writer and process shutdown has one owner or a named exception. -/
private def exitDecision (env : Environment) (decls : Array (Name × ConstantInfo)) : IO Unit := do
  let some (statusName, _) := decls.find? (userName ·.1 == `Lake.Resident.Status)
    | throw <| IO.userError "exitDecision: Status is missing"
  let fields := getStructureFieldsFlattened env statusName false
  let oldAndNew := #[`exit, `exitWhy?, `exiting, `exitLogged, `capped]
  let indices := fields.zipIdx.filterMap fun (field, i) => if oldAndNew.contains field then some i else none
  check (!indices.isEmpty) "exitDecision: no exit field found in Status"
  let mut found : Array (Name × String) := #[]
  let mut deciders : Array Name := #[]
  for (name, info) in decls do
    let some i := env.getModuleIdxFor? name | continue
    unless (`Lake.CLI.Resident).isPrefixOf env.header.moduleNames[i]! do continue
    let .defnInfo _ := info | continue
    let some body := info.value? (allowOpaque := true) | continue
    let parent := exitParent name
    if references info #[`Lake.Resident.Server.decideExit] && !deciders.contains parent then
      deciders := deciders.push parent
    for (kind, present) in #[
        ("state", writesExit fields indices body),
        ("log", references info #[`Lake.Resident.Server.logExit, `Lake.Resident.Server.idleLog?]),
        ("shutdown", references info #[`Lake.Resident.shutdown, `IO.Process.forceExit])] do
      if present && !found.contains (parent, kind) then found := found.push (parent, kind)
  let writer := `Lake.Resident.Server.decideExit
  let classes : Array (Name × String) := #[
    (writer, "state"), (writer, "log"),
    (`Lake.Resident.Server.logExit, "log"),
    (`Lake.Resident.Server.requestExit, "state"),
    (`Lake.Resident.startServe, "shutdown"),
    (`Lake.Resident.Server.idleLoop, "shutdown"),
    (`Lake.Resident.Server.exitOnceAnswered, "shutdown"),
    (`Lake.Resident.shutdown, "shutdown")]
  let mut failures : Array String := #[]
  for (name, kind) in found do
    unless classes.contains (name, kind) || (kind == "shutdown" && deciders.contains name) do
      failures := failures.push s!"{name}: {kind} outside the one writer or its named class"
  for (name, kind) in classes do
    unless found.contains (name, kind) do failures := failures.push s!"{name}: stale class for {kind}"
  for name in #[`Lake.Resident.Server.endBuild, `Lake.Resident.Server.serveBuild, `Lake.Resident.serve] do
    unless deciders.contains name do failures := failures.push s!"{name}: does not call decideExit"
  for failure in failures do IO.println s!"FAIL: exitDecision: {failure}"
  check failures.isEmpty s!"exitDecision: {failures.size} failures"
  IO.println s!"residentInventory exitDecision: {found.size} sites"

end ResidentInventory

open ResidentInventory in
def main : IO Unit := do
  let env ← importModules scanned {}
  let decls := lakeDecls env
  state env decls (← evalIn (Array (Name × Lake.Resident.StateClass)) env `Lake.Resident.processState)
  sites "exits" decls #[`IO.Process.exit, `IO.Process.forceExit, `Lake.exitProcess]
    (← evalIn (Array (Name × String)) env `Lake.Resident.exitSites)
  spawns decls (← evalIn (Array (Name × String)) env `Lake.Resident.spawnSites)
  fields env decls `lakeEnv `Lake.Env
    (← evalIn (Array (Name × Lake.Resident.FieldClass)) env `Lake.Resident.lakeEnvFields)
  testSettings env decls
  exitDecision env decls

end
