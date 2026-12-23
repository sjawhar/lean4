module

import Lean
import Lake.CLI.Resident.State

/-!
The watch's inventories: `state` and `perBuildTables` class each global that the background walk or check reads
or writes, `buildConfig` classes each field of `Lake.BuildConfig`,
`perBuildTables` classes each per-build table, `keepRows` holds `Lake.Resident.keepRows` to the functions of Lake's
built-in facets, their actual memoization settings and a fixture build's job traces; `hardLinks` finds each hard link outside
`Lake.hardLinkRecorded`, `carryTriggers` finds each change of a name in a directory that does not wait on
`Lake.linkCarryCheck`, and `checkOnly` finds each site that writes a file, spawns a process, calls the build service or
takes a field out of a stream outside check-only mode. `checkOnlyShapes` tests its guard decisions on synthetic bodies.
`lean --run Tables.lean <case>` prints one `FAIL:` line for each failure of the case and exits 1 where there is one.
-/

public section

open Lean Meta

namespace ResidentTables

/-
The tables are read through their terms, reduced (`whnf`, `Lean.Meta.reduceEval`), and not through
their types, which the resident code defines with the watch; `backgroundGlobals`, which `whnf` does not reduce, is
evaluated (`backgroundRows`). A table that does not exist is read as a table of no rows, so that each member it would
class fails:

- `Lake.Resident.buildConfigFields : Array (Name × c)`, one row for each field of `Lake.BuildConfig`
  (by its field name), `c` being `report (why : String)` (the monitor applies it when it reports a
  job, a reused one too) or `result (why : String)` (a difference from the last build is the fallback
  `options`).
- `Lake.Resident.perBuildTables : Array (Name × c)`, one row for each `reset` row of
  `Lake.Resident.processState` (by its name) and each field of `Lake.BuildContext` that is no parent
  (as `Lake.BuildContext.<field>`), `c` being `record (writer : Name)` (one key's job writes it and
  another key's job or the build's end reads it, so the reuse writes it again through `writer`),
  `writerOnly (why : String)`, `untouched (why : String)` (no module or library job touches it),
  `start (fallback : Bool) (why : String)` (the process sets it at each build's start before any
  reuse; `fallback` where a kept result reads it, so that a change is the fallback `options`) or
  `neverKept (readers : Array Name) (why : String)` (its readers, by facet name, are never kept).
- `Lake.Resident.keepRows : Array r`, one row for each built-in facet, where `r` has the fields
  `facet : Name`, `memoize : Bool` (checked against the actual facet configuration), `never? : Option String`
  (the reason the process never keeps the facet's keys),
  `names : Array Name`: the declarations that the facet's function uses, through the Lake
  definitions it calls, to fetch (facet accessors, `fetchIn`, `fetchTargetJob`), to read the
  configuration (each field of a target's configuration, the target-holding ones among them) and to
  register a job (`Lake.withRegisterJob`); and `compare : c`, how the background check compares a rerun of a kept key
  with the kept job, `c` being `trace` (by its trace) or `result (fn : Name)` (the job carries no trace: by `fn`, a
  declaration that `Keep.lean` uses, on the two results, as a library's `modules` compares its modules by name and in
  order).
- `Lake.Resident.writeSites : Array (Name × c)`, one row for each Lake definition that changes a
  name in a directory before `Lake.linkCarryCheck` (by its name, as `carryTriggers` reads it), `c` being
  `afterTrigger (why : String)` (it runs only after a trigger in each of its callers, so that each
  caller that calls it before the check changes a name through it), `unstamped (why : String)` (it
  changes no name that the link record stamps: only `links/` and its lock, a log, `$TMPDIR`, or none,
  as a spawn of `git` that only reads) or `outsideBuild (why : String)` (it runs outside a build and a
  linking `lake cache` command).
- `Lake.Resident.backgroundGlobals : Array (Name × c)`, one row for each global (a row of `processState` by its name,
  or a field of `Lake.BuildContext` as `Lake.BuildContext.<field>`) that the background walk or check reads or writes,
  `c` being `own (why : String)` (a value of the walk's or the check's own, which no build reads: a field of the check's
  own build context), `unset (why : String)` (a hook that is unset while they run, as each of the reuse's hooks),
  `guarded (why : String)` (only a site that check-only mode stops writes it), `reset (why : String)` (a `reset` row
  that the check writes and that `resetProcessState` resets before the next build) or `shared (why : String)` (a build,
  the timer or a status reply also reads or writes it, through no lock that they wait on).
- `Lake.Resident.checkOnlySites : Array (Name × c)`, one row for each Lake definition that writes a file, spawns a
  process, calls the build service or takes a field out of a stream on a path not proved guarded by check-only mode,
  `c` being `unreachable (why : String)` (no run of the background check reaches it).
-/

private def scanned : Array Lean.Import :=
  #[{ module := `Lake }, { module := `Lake.CLI.Main }, { module := `Lake.CLI.Resident.State }]

private unsafe def evalUnsafe (α : Type) (env : Environment) (name : Name) : IO α :=
  IO.ofExcept <| env.evalConst α {} name (checkMeta := false)

@[implemented_by evalUnsafe]
private opaque evalIn (α : Type) (env : Environment) (name : Name) : IO α

/-- The failures of the case that runs. -/
private abbrev Fails := IO.Ref (Array String)

private def failIf (fails : Fails) (bad : Bool) (message : String) : IO Unit := do
  if bad then fails.modify (·.push message)

private def userName (name : Name) : Name :=
  privateToUserName? name |>.getD name

private def lastString : Name → String
  | .str _ s => s
  | _ => ""

private def inLake (env : Environment) (name : Name) : Bool :=
  (env.getModuleIdxFor? name).any fun i => (`Lake).isPrefixOf env.header.moduleNames[i]!

private def lakeDecls (env : Environment) : Array (Name × ConstantInfo) :=
  env.constants.fold (init := #[]) fun decls name info =>
    if inLake env name then decls.push (name, info) else decls

private def usedConsts (info : ConstantInfo) : Array Name :=
  match info.value? (allowOpaque := true) with
  | some body => body.getUsedConstants
  | none => #[]

private def runMeta (env : Environment) (x : MetaM α) : IO α := do
  let (a, _) ← (x.run' {} {}).toIO { fileName := "<residentInventory>", fileMap := default } { env }
  return a

/-! ## Reading a table's term -/

/-- The constructor of the closed term `e`, reduced, with its fields (the arguments after its parameters). -/
private def ctorView (e : Expr) : MetaM (Name × Array Expr) := do
  let e ← whnf e
  let .const c _ := e.getAppFn | throwError "not the value of a constructor:{indentExpr e}"
  let some (.ctorInfo info) := (← getEnv).find? c | throwError "not the value of a constructor:{indentExpr e}"
  return (c, e.getAppArgs.extract info.numParams e.getAppNumArgs)

private partial def listElems (e : Expr) : MetaM (List Expr) := do
  let (c, fields) ← ctorView e
  if c == ``List.cons then return fields[0]! :: (← listElems fields[1]!)
  if c == ``List.nil then return []
  throwError "not the value of a list:{indentExpr e}"

private def arrayElems (e : Expr) : MetaM (List Expr) := do
  listElems (← mkAppM ``Array.toList #[e])

private def nameOf (e : Expr) : MetaM Name := reduceEval e

/-- A string of a table: its literal, else (a term that does not reduce to one) the term itself. -/
private def textOf (e : Expr) : MetaM String := do
  try
    reduceEval e
  catch _ =>
    return toString (← ppExpr e)

private def boolOf (e : Expr) : MetaM Bool := do
  let (c, _) ← ctorView e
  if c == ``Bool.true then return true
  if c == ``Bool.false then return false
  throwError "not the value of a Bool:{indentExpr e}"

private def optTextOf (e : Expr) : MetaM (Option String) := do
  let (c, fields) ← ctorView e
  if c == ``Option.none then return none
  if c == ``Option.some then return some (← textOf fields[0]!)
  throwError "not the value of an Option:{indentExpr e}"

private def namesOf (e : Expr) : MetaM (Array Name) := do
  return (← (← arrayElems e).mapM nameOf).toArray

/-- A class of a table: its constructor's own name (`result` of `Lake.Resident.ConfigClass.result`) and fields. -/
private structure Cls where
  word : String
  fields : Array Expr

/-- The rows of the table `decl : Array (Name × c)`; `none` where no declaration has that name. -/
private def classRows (decl : Name) : MetaM (Option (Array (Name × Cls))) := do
  unless (← getEnv).contains decl do return none
  let mut rows : Array (Name × Cls) := #[]
  for row in ← arrayElems (mkConst decl) do
    let (_, pair) ← ctorView row
    let (c, fields) ← ctorView pair[1]!
    rows := rows.push (← nameOf pair[0]!, { word := lastString c, fields })
  return some rows

/--
The rows of `Lake.Resident.backgroundGlobals`, each class read as `classRows` reads one. The table is computed from
`processState` and `perBuildTables` (`map`, `filterMap`, `++`), which `whnf` does not reduce to an array, so it is
evaluated; its class type is `State.lean`'s, which this file imports.
-/
private def backgroundRows (env : Environment) (fails : Fails) (label : String) : IO (Array (Name × Cls)) := do
  unless env.contains `Lake.Resident.backgroundGlobals do
    fails.modify (·.push s!"{label}: Lake.Resident.backgroundGlobals is missing; read as a table of no rows")
    return #[]
  let rows ← evalIn (Array (Name × Lake.Resident.BackgroundClass)) env `Lake.Resident.backgroundGlobals
  return rows.map fun (name, cls) =>
    let (word, why) := match cls with
      | .own why => ("own", why)
      | .unset why => ("unset", why)
      | .guarded why => ("guarded", why)
      | .reset why => ("reset", why)
      | .shared why => ("shared", why)
    (name, { word, fields := #[mkStrLit why] })

/-- The projection `e.field`; `none` where the structure of `e` has no such field. -/
private def projection? (e : Expr) (field : Name) : MetaM (Option Expr) := do
  try
    let p ← mkProjection e field
    return some p
  catch _ =>
    return none

/-- A row of `Lake.Resident.keepRows`, as this script reads it. -/
private structure Row where
  facet : Name
  memoize : Bool
  never? : Option String
  names : Array Name
  /-- Its comparison of a rerun's result with the kept job's; `none` where the row has no field `compare`. -/
  compare? : Option Cls

private def keepRowsOf (env : Environment) : IO (Option (Array Row)) :=
  runMeta env do
    unless (← getEnv).contains `Lake.Resident.keepRows do return none
    let mut rows : Array Row := #[]
    for e in ← arrayElems (mkConst `Lake.Resident.keepRows) do
      let facet ← nameOf (← mkProjection e `facet)
      let memoize ← boolOf (← mkProjection e `memoize)
      let never ← optTextOf (← mkProjection e `never?)
      let names ← namesOf (← mkProjection e `names)
      let proj? ← projection? e `compare
      let compare? ← match proj? with
        | some p => do
          let (c, fields) ← ctorView p
          pure (some ({ word := lastString c, fields } : Cls))
        | none => pure none
      rows := rows.push { facet, memoize, never? := never, names, compare? }
    return some rows

/--
The failures of a table against the members it classes: each member it does not class (`missing`), each
entry that names no member, and each member it classes twice.
-/
private def sameNames (fails : Fails) (label : String) (actual listed : Array Name) (missing : String) :
    IO Unit := do
  failIf fails actual.isEmpty s!"{label}: empty inventory (imports or scanner are incomplete)"
  let mut seen : NameSet := {}
  for name in listed do
    failIf fails (seen.contains name) s!"{label}: duplicate table entry {name}"
    seen := seen.insert name
    failIf fails (!actual.contains name) s!"{label}: stale table entry {name}"
  for name in actual do
    failIf fails (!listed.contains name) s!"{label}: {name} {missing}"
  IO.println s!"residentInventory {label}: {actual.size} members, {listed.size} table entries"

/-- The rows of a table of classes; a missing table as one of no rows. -/
private def tableRows (env : Environment) (fails : Fails) (label : String) (decl : Name) :
    IO (Array (Name × Cls)) := do
  match ← runMeta env (classRows decl) with
  | some rows => return rows
  | none =>
    fails.modify (·.push s!"{label}: {decl} is missing; read as a table of no rows")
    return #[]

/-- The string field `i` of a class; empty where it has none. -/
private def textAt (env : Environment) (cls : Cls) (i : Nat) : IO String :=
  match cls.fields[i]? with
  | some e => runMeta env (textOf e)
  | none => pure ""

/-! ## `buildConfig` -/

-- Pinned classes: the monitor applies `failLv` to a replayed job's entries too, and the others change a kept result
-- (a registered job's caption can hold `verbosity`).
private def configPins : Array (Name × String) :=
  #[(`failLv, "report"), (`oldMode, "result"), (`trustHash, "result"), (`outputsFile?, "result"),
    (`verbosity, "result")]

private def buildConfig (env : Environment) (fails : Fails) : IO Unit := do
  -- src/Lean/Structure.lean, getStructureFieldsFlattened: `LogConfig`'s fields (`failLv`, `--wfail`) too
  let actual := getStructureFieldsFlattened env `Lake.BuildConfig false
  let rows ← tableRows env fails "buildConfig" `Lake.Resident.buildConfigFields
  for (field, cls) in rows do
    failIf fails (cls.word != "report" && cls.word != "result")
      s!"buildConfig: {field} has the class {cls.word}, neither report nor result"
    failIf fails (← textAt env cls 0).trimAscii.copy.isEmpty s!"buildConfig: {field} is classed without a reason"
  for (field, word) in configPins do
    if let some (_, cls) := rows.find? (·.1 == field) then
      failIf fails (cls.word != word) s!"buildConfig: {field} must be {word}, not {cls.word}"
  sameNames fails "buildConfig" actual (rows.map (·.1)) "has no class"

/-! ## The built-in facets, and what the background walk and check reach -/

private def initConfigs : Array Name :=
  #[`Lake.Module.initFacetConfigs, `Lake.LeanLib.initFacetConfigs, `Lake.Package.initFacetConfigs,
    `Lake.LeanExe.initFacetConfigs, `Lake.ExternLib.initFacetConfigs, `Lake.InputFile.initFacetConfigs,
    `Lake.InputDir.initFacetConfigs]

/-- The facet and configuration arguments of each `insert facet config` in a term (`DNameMap.insert`). -/
private partial def insertPairs (e : Expr) (acc : Array (Expr × Expr)) : Array (Expr × Expr) :=
  match e with
  | .app .. =>
    let args := e.getAppArgs
    let acc := match e.getAppFn, args.pop.back?, args.back? with
      | .const (.str _ "insert") _, some facet, some config => acc.push (facet, config)
      | _, _, _ => acc
    args.foldl (fun acc a => insertPairs a acc) (insertPairs e.getAppFn acc)
  | .lam _ t b _ | .forallE _ t b _ => insertPairs b (insertPairs t acc)
  | .letE _ t v b _ => insertPairs b (insertPairs v (insertPairs t acc))
  | .mdata _ b | .proj _ _ b => insertPairs b acc
  | _ => acc

/-- Each built-in facet, by its name, with its configuration, as each of `initConfigs` inserts it. -/
private def builtinFacets (env : Environment) (fails : Fails) (label : String) : IO (Array (Name × Name)) := do
  let mut facets : Array (Name × Name) := #[]
  for init in initConfigs do
    match env.find? init with
    | none => fails.modify (·.push s!"{label}: {init} is missing")
    | some info =>
      let pairs := insertPairs (info.value? (allowOpaque := true) |>.getD (.bvar 0)) #[]
      failIf fails pairs.isEmpty s!"{label}: the scan of {init} found no facet"
      for pair in pairs do
        match pair with
        | (.const facetConst _, .const config _) =>
          facets := facets.push (← runMeta env (nameOf (mkConst facetConst)), config)
        | (facet, config) =>
          fails.modify (·.push s!"{label}: {init} inserts {facet} ↦ {config}, which this scan cannot read")
  return facets

private def facetCores : Array Name :=
  #[`Lake.Module.facetCore, `Lake.Package.facetCore, `Lake.LeanLib.facetCore, `Lake.LeanExe.facetCore,
    `Lake.ExternLib.facetCore, `Lake.InputFile.facetCore, `Lake.InputDir.facetCore]

/-- A facet accessor: an `abbrev` (or a facet's `fetch`) whose body is a facet's `facetCore` (`Build/Infos.lean`). -/
private def facetAccessor (env : Environment) (c : Name) : Bool := Id.run do
  let some (.defnInfo d) := env.find? c | return false
  unless (d.hints matches .abbrev) || lastString c == "fetch" do return false
  return d.value.getUsedConstants.any (facetCores.contains ·)

/-
The background walk and check take no lock that a build, the timer or a status reply waits on: `state` and
`perBuildTables` class each global that the walk or the check reads or writes (`Lake.Resident.backgroundGlobals`). The
check runs the function of each key that the newest keep kept,
in a build context of its own, its fetches of other keys served from the kept store, and a facet with
`memoize := false` runs where a kept key fetches it: so it reads or writes each global that the configuration of a
facet that is not never kept uses, through the Lake definitions it calls, but not through a fetch of another key (a
facet accessor, `fetchIn`, `fetchTargetJob`, another facet's configuration). The walk (`Watch.runWalk`), the placement
of the events that it reads before the publish (`WatchState.onEvent`), the scheduling of the walk and the check with
their reset and release (`Reuse.startBackground`) and the check's driver (`Reuse.check`) are read from their bodies too.
-/

private def backgroundEntries : Array Name :=
  #[`Lake.Resident.Watch.runWalk, `Lake.Resident.WatchState.onEvent, `Lake.Resident.Reuse.startBackground,
    `Lake.Resident.Reuse.check]

-- The reuse's hooks (`Keep.lean`), with the stamps' start observer and own-write guard
private def rule6Hooks : Array Name :=
  #[`Lake.buildStartHook, `Lake.storeHook, `Lake.registerHook, `Lake.sourceStatHook, `Lake.outputStatHook,
    `Lake.remoteLineHook, `Lake.remoteStatHook, `Lake.serviceHook, `Lake.nativeHook, `Lake.stampOpenHook,
    `Lake.stampWriteHook]

private def backgroundClasses : Array String := #["own", "unset", "guarded", "reset", "shared"]

private def nameSet (names : Array Name) : NameSet :=
  names.foldl (init := {}) fun s n => s.insert n

/-- The declaration named `name`, by its user name where it is private. -/
private def findDecl? (env : Environment) (name : Name) : Option Name :=
  if env.contains name then some name
  else (lakeDecls env).findSome? fun (n, _) => if userName n == name then some n else none

/--
Each of `members` that the bodies of `starts` use, through the Lake definitions that they call, with the start that
reaches it first; neither a fetch of another key (a facet accessor, `fetchIn`, `fetchTargetJob`, another facet's
configuration) nor the facet tables are read.
-/
private def reachFrom (env : Environment) (starts : Array (Name × String)) (members : NameSet) :
    Std.HashMap Name String := Id.run do
  let mut found : Std.HashMap Name String := {}
  let mut seen : NameSet := {}
  for (start, via) in starts do
    if seen.contains start then continue
    seen := seen.insert start
    let mut todo := #[start]
    while !todo.isEmpty do
      let decl := todo.back!
      todo := todo.pop
      let some info := env.find? decl | continue
      for c in usedConsts info ++ (Lean.Compiler.getImplementedBy? env decl).toArray do
        let u := userName c
        let last := lastString u
        if members.contains u && !found.contains u then found := found.insert u via
        if last == "fetchIn" || last == "fetchTargetJob" || last.endsWith "FacetConfig" || last == "initFacetConfigs" ||
            facetAccessor env c then
          continue
        if inLake env c && !seen.contains c then
          seen := seen.insert c
          todo := todo.push c
  return found

/-- What the background walk and check read or write of `members`, each with what reaches it first (`reachFrom`). -/
private def backgroundReach (env : Environment) (fails : Fails) (label : String) (members : NameSet) :
    IO (Std.HashMap Name String) := do
  let rows := (← keepRowsOf env).getD #[]
  let mut starts : Array (Name × String) := #[]
  for (facet, config) in ← builtinFacets env fails label do
    if rows.any (fun row => row.facet == facet && row.never?.isNone) then
      starts := starts.push (config, s!"the check's run of {facet}")
  for entry in backgroundEntries do
    match findDecl? env entry with
    | some decl => starts := starts.push (decl, s!"rule 10's walk or check ({entry})")
    | none =>
      fails.modify (·.push s!"{label}: {entry}, which this case reads as part of rule 10's walk or check, is missing")
  return reachFrom env starts members

/--
The failures of `Lake.Resident.backgroundGlobals` (`rows`) against `part`, the globals that the case `label` classes:
each member of `part` that has no row and that the walk or the check reads or writes (`reached`) or that is one of the
reuse's hooks (`rule6Hooks`), and each row of a member of `part` without one of `backgroundClasses` and its reason, or
against a pin: a hook of the reuse is `unset`, a field of `BuildContext` is `own`, and only a member of `resets` is
`reset`.
-/
private def classBackground (env : Environment) (fails : Fails) (label : String) (part resets : Array Name)
    (rows : Array (Name × Cls)) (reached : Std.HashMap Name String) : IO Unit := do
  let mut classed : NameSet := {}
  for (global, cls) in rows do
    unless part.contains global do continue
    failIf fails (classed.contains global) s!"{label}: duplicate entry {global} in Lake.Resident.backgroundGlobals"
    classed := classed.insert global
    failIf fails (!backgroundClasses.contains cls.word)
      s!"{label}: {global} has the background class {cls.word}, none of own, unset, guarded, reset and shared"
    failIf fails (← textAt env cls 0).trimAscii.copy.isEmpty s!"{label}: {global} is classed {cls.word} without a reason"
    failIf fails (rule6Hooks.contains global && cls.word != "unset")
      s!"{label}: {global}, a hook of rule 6, must be unset while the walk and the check run, not {cls.word}"
    failIf fails ((`Lake.BuildContext).isPrefixOf global && cls.word != "own")
      s!"{label}: {global}, a field of the check's own build context, must be own, not {cls.word}"
    failIf fails (cls.word == "reset" && !resets.contains global)
      s!"{label}: {global} is classed reset, but processState does not reset it"
  for global in part do
    if classed.contains global then continue
    match reached[global]? with
    | some via =>
      fails.modify (·.push s!"{label}: {global}, which {via} reads or writes, has no class in \
        Lake.Resident.backgroundGlobals")
    | none =>
      failIf fails (rule6Hooks.contains global)
        s!"{label}: {global}, a hook of rule 6, has no class in Lake.Resident.backgroundGlobals"
  let count := (part.filter reached.contains).size
  IO.println s!"residentInventory {label}: the walk and the check read or write {count} of its {part.size} globals"

/-! ## `state` -/

/--
Each `kept` row of `processState` that the background walk or check reads or writes, classed for them; `perBuildTables`
classes the `reset` rows and the fields of `BuildContext`.
-/
private def state (env : Environment) (fails : Fails) : IO Unit := do
  let rows ← evalIn (Array (Name × Lake.Resident.StateClass)) env `Lake.Resident.processState
  let kept := rows.filterMap fun (name, cls) => match cls with
    | .kept _ => some name
    | .reset => none
  let reached ← backgroundReach env fails "state" (nameSet kept)
  let background ← backgroundRows env fails "state"
  classBackground env fails "state" kept #[] background reached

/-! ## `perBuildTables` and `keepRows`' never-kept facets -/

-- `remoteStats` and `moduleTimes?` are records that the reuse writes again; the process sets the start values at each
-- build's start (the bootstrap include trace, read by kept `c.o` keys, and the remote decision, which each key reads
-- again).
private def tablePins : Array (Name × String × Option Bool) :=
  #[(`Lake.BuildContext.remoteStats, "record", none), (`Lake.BuildContext.moduleTimes?, "record", none),
    (`Lake.BuildContext.leanIncludeDirs, "start", some true), (`Lake.remoteDecisionRef, "start", some false)]

/-- The constants that the bodies of `Lake.CLI.Resident.Keep`'s declarations use: what the reuse writes again. -/
private def keepWrites (env : Environment) : NameSet := Id.run do
  let some idx := env.getModuleIdx? `Lake.CLI.Resident.Keep | return {}
  let mut used : NameSet := {}
  for (name, info) in lakeDecls env do
    if env.getModuleIdxFor? name == some idx then
      for c in usedConsts info do used := used.insert (userName c)
  return used

private def perBuildTables (env : Environment) (fails : Fails) : IO Unit := do
  let state ← evalIn (Array (Name × Lake.Resident.StateClass)) env `Lake.Resident.processState
  let resets := state.filterMap fun (name, cls) => match cls with
    | .reset => some name
    | .kept _ => none
  let ctx := `Lake.BuildContext
  let ctxFields := (getStructureFields env ctx).filter fun f => (isSubobjectField? env ctx f).isNone
  let actual := resets ++ ctxFields.map (ctx ++ ·)
  let rows ← tableRows env fails "perBuildTables" `Lake.Resident.perBuildTables
  let writes := keepWrites env
  let keep ← keepRowsOf env
  for (table, cls) in rows do
    match cls.word with
    | "record" =>
      match cls.fields[0]? with
      | none => fails.modify (·.push s!"perBuildTables: {table} is a record with no writer")
      | some e =>
        let writer ← runMeta env (nameOf e)
        failIf fails (!env.contains writer) s!"perBuildTables: {table}'s writer {writer} is no declaration"
        failIf fails (!writes.contains writer)
          s!"perBuildTables: {table} is a record, but Keep.lean does not write it again through {writer}"
    | "writerOnly" | "untouched" =>
      failIf fails (← textAt env cls 0).trimAscii.copy.isEmpty
        s!"perBuildTables: {table} is classed {cls.word} without a reason"
    | "start" =>
      failIf fails (← textAt env cls 1).trimAscii.copy.isEmpty
        s!"perBuildTables: {table} is classed start without a reason"
    | "neverKept" =>
      let readers ← match cls.fields[0]? with
        | some e => runMeta env (namesOf e)
        | none => pure #[]
      failIf fails readers.isEmpty s!"perBuildTables: {table} is classed neverKept with no reader"
      failIf fails (← textAt env cls 1).trimAscii.copy.isEmpty
        s!"perBuildTables: {table} is classed neverKept without a reason"
      for reader in readers do
        let row? := keep.bind fun rows => rows.find? fun row => row.facet == reader
        failIf fails (row?.all fun row => row.never?.isNone)
          s!"perBuildTables: {table}'s reader {reader} must be never kept, but keepRows gives it a kept row"
    | word => fails.modify (·.push s!"perBuildTables: {table} has the unknown class {word}")
  for (table, word, fallback?) in tablePins do
    if let some (_, cls) := rows.find? (·.1 == table) then
      failIf fails (cls.word != word) s!"perBuildTables: {table} must be {word}, not {cls.word}"
      if let (some want, "start", some e) := (fallback?, cls.word, cls.fields[0]?) then
        let fallback ← runMeta env (boolOf e)
        failIf fails (fallback != want) s!"perBuildTables: {table} must be start with fallback {want}"
  sameNames fails "perBuildTables" actual (rows.map (·.1)) "has no class"
  let reached ← backgroundReach env fails "perBuildTables" (nameSet actual)
  let background ← backgroundRows env fails "perBuildTables"
  classBackground env fails "perBuildTables" actual resets background reached
  for (global, _) in background do
    failIf fails (!state.any (·.1 == global) && !actual.contains global)
      s!"perBuildTables: Lake.Resident.backgroundGlobals classes {global}, which is neither a row of processState nor \
        a field of Lake.BuildContext"

/-! ## `keepRows` -/

-- The configurations of a target, whose fields a facet's branches read (`Config/*Config.lean`).
private def configStructs : Array Name :=
  #[`Lake.PackageConfig, `Lake.WorkspaceConfig, `Lake.LeanConfig, `Lake.LeanLibConfig, `Lake.LeanExeConfig,
    `Lake.ExternLibConfig, `Lake.InputFileConfig, `Lake.InputDirConfig]

private def targetFields : Array String :=
  #["needs", "extraDepTargets", "dynlibs", "plugins", "moreLinkObjs", "moreLinkLibs", "externLibs",
    "defaultFacets", "defaultTargets"]

/-- A projection of a field of a target's configuration that is no parent. -/
private def configField (env : Environment) (c : Name) : Bool := Id.run do
  let some info := env.getProjectionFnInfo? c | return false
  let struct := info.ctorName.getPrefix
  unless configStructs.contains struct do return false
  return (isSubobjectField? env struct (.mkSimple (lastString c))).isNone

/--
What a facet's function names: from its configuration constant `start`, the constants of each body,
through the Lake definitions they use, to a fixed point. A facet accessor, `fetchIn`, `fetchTargetJob`,
a configuration field and `Lake.withRegisterJob` are named and not read further; another facet's
configuration and the facet tables are not read; any other Lake definition is read.
-/
private def facetNames (env : Environment) (start : Name) : NameSet := Id.run do
  let mut named : NameSet := {}
  let mut seen : NameSet := ({} : NameSet).insert start
  let mut todo := #[start]
  while !todo.isEmpty do
    let decl := todo.back!
    todo := todo.pop
    let some info := env.find? decl | continue
    for c in usedConsts info do
      let u := userName c
      let last := lastString u
      if facetCores.contains u || last == "fetchIn" || last == "fetchTargetJob" || u == `Lake.withRegisterJob ||
          (inLake env c && targetFields.contains last) || configField env c || facetAccessor env c then
        named := named.insert u
      else if last.endsWith "FacetConfig" || last == "initFacetConfigs" then
        continue
      else if inLake env c && !seen.contains c then
        seen := seen.insert c
        todo := todo.push c
  return named

/-
The background check keeps a key whose rerun gives the kept job's trace, and where the job carries no trace, the kept
result by the comparison that its row names. The fixture build of `traces/` (its target `facetTraces`, run with the
process off before this case) writes `facet-traces.txt`: for each facet job of its store that ended `.ok`, `nil` or
`traced` (whether its trace's hash is `Hash.nil`), its facet and its key; for each facet that it does not fetch,
`skipped`, the facet and why.
-/

private def tracesFile : System.FilePath := System.FilePath.mk "traces" / "facet-traces.txt"

/-- What the fixture build gives of each facet: the keys of its jobs whose trace is `.nil`, whether it gave a job that
ended `.ok`, and why it skipped the facet. -/
private structure Traces where
  nil : Std.HashMap String (Array String) := {}
  seen : Std.HashSet String := {}
  skipped : Std.HashMap String String := {}

private def readTraces : IO (Option Traces) := do
  unless (← tracesFile.pathExists) do return none
  let mut t : Traces := {}
  for line in (← IO.FS.readFile tracesFile).splitOn "\n" do
    match line.splitOn " " with
    | "nil" :: facet :: key :: _ =>
      t := {t with seen := t.seen.insert facet, nil := t.nil.insert facet ((t.nil.getD facet #[]).push key)}
    | "traced" :: facet :: _ => t := {t with seen := t.seen.insert facet}
    | "skipped" :: facet :: why => t := {t with skipped := t.skipped.insert facet (" ".intercalate why)}
    | _ => pure ()
  return some t

private def facetMemoization (env : Environment) (fails : Fails) (facets : Array (Name × Name)) :
    IO (Array (Name × Bool)) := do
  let mut actual := #[]
  for (facet, config) in facets do
    try
      let memoize ← runMeta env do
        let some field ← projection? (mkConst config) `memoize
          | throwError "the facet configuration has no memoize field"
        boolOf field
      actual := actual.push (facet, memoize)
    catch e =>
      fails.modify (·.push s!"keepRows: cannot read {facet}'s actual memoize field from {config}: {e}")
  failIf fails actual.isEmpty "keepRows: empty facet memoization inventory"
  return actual

/--
The actual memoized configuration, not the row's metadata, selects each comparison and required fixture job.
A job with a `.nil` trace needs a result comparison. Only the two LLVM-only facets may be skipped.
-/
private def keepCompare (env : Environment) (fails : Fails) (rows : Array Row)
    (facets : Array (Name × Bool)) : IO Unit := do
  let traces? ← readTraces
  failIf fails traces?.isNone
    s!"keepRows: {tracesFile} is missing, so the fixture build of traces/ (its target facetTraces) did not run"
  let uses := keepWrites env
  let mut checked := 0
  for (name, memoize) in facets do
    unless memoize do continue
    let some row := rows.find? (·.facet == name) | continue
    unless row.never?.isNone do continue
    checked := checked + 1
    let facet := toString row.facet
    match row.compare? with
    | none =>
      fails.modify (·.push s!"keepRows: the row of {row.facet} names no comparison of a rerun's result with the kept \
        job's (its field compare)")
    | some cls =>
      failIf fails (cls.word != "trace" && cls.word != "result")
        s!"keepRows: the row of {row.facet} has the comparison {cls.word}, neither trace nor result"
      failIf fails (cls.word == "result" && cls.fields.isEmpty)
        s!"keepRows: the row of {row.facet} compares results with no declaration"
      if let (true, some e) := (cls.word == "result", cls.fields[0]?) then
        let fn ← runMeta env (nameOf e)
        failIf fails (findDecl? env fn).isNone
          s!"keepRows: the row of {row.facet} compares results with {fn}, which is no declaration"
        failIf fails (!uses.contains fn)
          s!"keepRows: the row of {row.facet} compares results with {fn}, which Keep.lean does not use"
      if let some keys := (traces?.bind fun t => t.nil[facet]?) then
        failIf fails (cls.word != "result") s!"keepRows: the job of {keys[0]!} has the trace .nil in the fixture build, \
          so the row of {row.facet} must name a comparison of its result, not {cls.word}"
    if let some traces := traces? then
      failIf fails (!traces.seen.contains facet && !traces.skipped.contains facet)
        s!"keepRows: the fixture build gives no job of {row.facet} that ended .ok"
  if let some traces := traces? then
    failIf fails traces.seen.isEmpty "keepRows: the fixture build gives no finished facet job"
    for (facet, why) in traces.skipped.toList do
      let allowed := !Lean.Internal.hasLLVMBackend () && #["module.bc", "module.bc.o"].contains facet
      failIf fails (!allowed || why.trimAscii.copy.isEmpty)
        s!"keepRows: the fixture build skips {facet} without an applicable LLVM-only reason"
      IO.println s!"residentInventory keepRows: the fixture build skipped {facet}: {why}"
  failIf fails (checked == 0) "keepRows: empty comparison inventory of eligible memoized facets"
  IO.println s!"residentInventory keepRows: {checked} rows of facets that rule 10's check runs"

private def keepRows (env : Environment) (fails : Fails) : IO Unit := do
  let facets ← builtinFacets env fails "keepRows"
  let memoization ← facetMemoization env fails facets
  let rows ← match ← keepRowsOf env with
    | some rows => pure rows
    | none =>
      IO.println "residentInventory keepRows: Lake.Resident.keepRows is missing; read as a table of no rows"
      pure #[]
  for (facet, config) in facets do
    match rows.filter (·.facet == facet) with
    | #[] => fails.modify (·.push s!"keepRows: the facet {facet} ({config}) has no row")
    | #[row] =>
      if let some (_, actual) := memoization.find? (·.1 == facet) then
        failIf fails (row.memoize != actual)
          s!"keepRows: the facet {facet} has memoize {row.memoize} in keepRows, but its configuration {config} has {actual}"
      if let some why := row.never? then
        failIf fails why.trimAscii.copy.isEmpty s!"keepRows: the facet {facet} is never kept without a reason"
      let used := facetNames env config
      for name in used do
        failIf fails (!row.names.contains name)
          s!"keepRows: the function of {facet} uses {name}, which its row does not name"
      for name in row.names do
        failIf fails (!used.contains name)
          s!"keepRows: the row of {facet} names {name}, which its function does not use"
    | _ => fails.modify (·.push s!"keepRows: the facet {facet} has more than one row")
  for row in rows do
    failIf fails (!facets.any (·.1 == row.facet)) s!"keepRows: the row of {row.facet} names no built-in facet"
  IO.println s!"residentInventory keepRows: {facets.size} facets, {rows.size} rows"
  keepCompare env fails rows memoization

/-! ## `hardLinks` -/

-- The link record: `Lake.hardLinkRecorded` records each name it links; `publishNewFile` removes its own name at once.
private def linkers : Array Name := #[`Lake.hardLinkRecorded, `Lake.publishNewFile]

-- Count occurrences, not just the set of referenced constants: restoreArtifact has two hard-link sites.
private partial def linkCount : Expr → Nat
  | .const name _ => if name == `IO.FS.hardLink then 1 else 0
  | .app f a => linkCount f + linkCount a
  | .lam _ _ b _ | .forallE _ _ b _ => linkCount b
  | .letE _ _ v b _ => linkCount v + linkCount b
  | .mdata _ b | .proj _ _ b => linkCount b
  | _ => 0

private def hardLinks (env : Environment) (fails : Fails) : IO Unit := do
  let mut sites := 0
  let mut recorder := false
  for (name, info) in lakeDecls env do
    let count := (info.value? (allowOpaque := true)).map linkCount |>.getD 0
    if count == 0 then continue
    let user := userName name
    if user == `Lake.hardLinkRecorded then recorder := true
    unless linkers.contains user do
      sites := sites + count
      for site in [:count] do
        fails.modify (·.push s!"hardLinks: {user}, site {site + 1}, calls IO.FS.hardLink, not Lake.hardLinkRecorded")
  failIf fails (!recorder) "hardLinks: Lake.hardLinkRecorded is missing, or does not call IO.FS.hardLink"
  IO.println s!"residentInventory hardLinks: {sites} sites link outside the recorder"

/-! ## `carryTriggers` -/

/-
The link carry check: each change of a name in a directory under a package's build
directory or the Lake cache that a build makes waits on `Lake.linkCarryCheck`. The case reads each Lake definition's
body as the paths that it runs, and holds each change to the check on its path. It reads only the paths where the
shared check-only flag is false: in check-only mode no site changes a name (`checkOnly` holds that), so a branch on
`Lake.getCheckOnly`'s result keeps only its flag-false path (`carryFlagShapes` tests both directions).

- A change is a call of a primitive below, a spawn of a process (`spawnFns`, outside those definitions themselves), a
  call of a constant with `@[implemented_by]` whose implementation the scan does not read, or a call of a definition
  that `Lake.Resident.writeSites` classes `afterTrigger` and that changes a name before the check (its callers change
  names through it).
- The check holds after a call of `Lake.linkCarryCheck`, and does not hold after a call of
  `Lake.LinkRecord.beginLinkBuild`, which starts a build whose check has not run.

The scan reads these forms exactly, and no others:

- `Bind.bind`, `*>` and `<*`: the action, then its continuation.
- `ite`, `dite`, `cond` and matchers: each alternative is a path, read inside its own leading binders, and after them
  the check holds only where it holds at the end of each alternative.
- A `do` block's join point (`__do_jp`), read where it is applied, from the check as it holds there. A term that a `let`
  binds with no parameters is read where it occurs.
- A call of a Lake definition. After it, the check holds where the definition holds it at its exit on each of its own
  paths (a trigger whose check comes after a skip, `writeFileHash`, does not), and where it held at the call and the
  definition reaches no `beginLinkBuild`, through its calls and their arguments. Each argument runs from the check as
  it holds at the call, or with the check held where the definition runs that parameter only where the check holds;
  its checks hold for nothing after the call, and an argument that can end with the check not held leaves it not held
  after the call. The scan derives the definitions that run a parameter only where the check holds, to a fixed point,
  rather than listing them: `buildAction` runs its `build` after its check, and a definition that passes its parameter
  only into such a parameter runs it so too, as `buildNativeArtifact` passes its `build` to `NativeAction.fetch`, which
  passes it to `buildArtifactUnlessUpToDate`, which passes it to `buildAction`. The case checks that the scan finds
  this of each runner in `buildRunners`, so that the compile or link in each of their callers' arguments (`buildO`,
  `buildLeanO`, `buildModuleO`, `buildNativeSharedLib`, ...) runs with the check held.
- A call of a constant with `@[implemented_by]`, read as a call of its implementation.
- The lifts of `lifts`, each of which runs one action argument once, where it is called, and catches no failure; an
  action written as a function of its state or context (`StateT.run (fun s => …) s₀`) runs inside its binders.

Every other form may run or not, as a path beside one that runs nothing: its changes count from the check as it holds
where it is written, and no check in it holds for anything after it. That covers each argument of any other function
(`pure`, `Functor.map`, `tryCatch`, `tryFinally`, `EIO.toBaseIO`, `ExceptT.run`, ...), the other arguments of a lift,
an `if`'s condition and a `match`'s discriminants, a join point's arguments, a local function with parameters and its
arguments, a lambda applied where it is written, and a projection.

A definition waits where no change on any of its paths comes before the check; each other definition that changes a
name must have a class. Each trigger of `carryPins` must wait, and reach the check on some path.

The case `carryShapes` reads the definitions of `CarryShapes.lean` with this code, `CarryShapes.check` standing for
`Lake.linkCarryCheck` and `CarryShapes.beginLinkBuild` for `Lake.LinkRecord.beginLinkBuild`, and checks each shape's
verdict.
-/

private def carryCheckFn : Name := `Lake.linkCarryCheck

private def carryDropFn : Name := `Lake.LinkRecord.beginLinkBuild

-- The primitives that change a name, also `IO.FS.removeDir`, which removes a name as `IO.FS.removeDirAll` does, and
-- the temporary files and directories of `IO.FS`, whose names are in `$TMPDIR`
private def changePrims : Array Name :=
  #[`IO.FS.writeFile, `IO.FS.writeBinFile, `IO.FS.removeFile, `IO.FS.removeDir, `IO.FS.removeDirAll,
    `IO.FS.rename, `IO.FS.createDir, `IO.FS.createDirAll, `IO.FS.hardLink, `IO.setAccessRights,
    `IO.FS.createTempFile, `IO.FS.createTempDir, `IO.FS.withTempFile, `IO.FS.withTempDir]

-- An open of a file makes a name in each mode but these: `readWrite` opens only a file that exists
private def openPrims : Array Name := #[`IO.FS.Handle.mk, `IO.FS.withFile]
private def keepModes : Array Name := #[`IO.FS.Mode.read, `IO.FS.Mode.readWrite]

/-
`Util/Proc.lean`'s spawns, each of which reaches `Lake.spawnProc` (the case `spawns`). The spawns of `lean`, the C
compiler, the linker, `leantar` and `tar` change names; a spawn's command is a value that this scan does not read, so
each spawn is a change, and a definition whose spawns change no name that the record stamps is classed.
-/
private def spawnFns : Array Name :=
  #[`Lake.spawnProc, `Lake.spawnProcWithStderr, `Lake.runForwarded, `Lake.outputProc, `Lake.runProc,
    `Lake.outputLending, `Lake.rawProc, `Lake.proc, `Lake.captureProc', `Lake.captureProc, `Lake.captureProc?,
    `Lake.testProc]

-- `m inst α β x k`: `k` runs after `x` (`Lean.Elab.Do`'s `mkBindApp` emits `Bind.bind`)
private def sequencers : Array Name := #[`Bind.bind, `SeqRight.seqRight, `SeqLeft.seqLeft]

-- Each lift with the place, among its explicit arguments, of the action that it runs: the first of `EIO.toIO` and
-- `IO.toEIO` maps an error
private def lifts : Array (Name × Nat) :=
  #[(`liftM, 0), (`MonadLiftT.monadLift, 0), (`MonadLift.monadLift, 0), (`BaseIO.toIO, 0), (`BaseIO.toEIO, 0),
    (`IO.toEIO, 1), (`EIO.toIO, 1), (`Functor.discard, 0), (`id, 0), (`inline, 0), (`StateT.run, 0),
    (`StateT.run', 0), (`ReaderT.run, 0)]

-- `Lean.Elab.Do` names each join point `__do_jp`, with macro scopes
private def isJoinPoint (n : Name) : Bool :=
  n.eraseMacroScopes == `__do_jp

-- The acts that trigger the carry check, each of which waits on the check itself: `buildArtifactUnlessUpToDate` holds
-- `fetchArt?`, `resolveArtifact` the `.fetch` paths, and `Module.recBuildElabArts.fetchFromCache?` the `.unpack` path
private def carryPins : Array Name :=
  #[`Lake.buildAction, `Lake.hardLinkRecorded, `Lake.removeFileIfExists, `Lake.clearFileHash,
    `Lake.Module.clearOutputArtifacts, `Lake.restoreArtifact, `Lake.relinkToEntry, `Lake.buildArtifactUnlessUpToDate,
    `Lake.restoreServiceArtifact?, `Lake.writeFetchTrace, `Lake.writeBuildTrace, `Lake.Module.unpackLtar,
    `Lake.NativeArtifact.notePromoted, `Lake.writeFileHash, `Lake.fetchFileHash, `Lake.Cache.insertEntry,
    `Lake.resolveArtifact, `Lake.Module.recBuildElabArts.fetchFromCache?,
    `Lake.Module.recBuildElabArts.unpackLocalLtar, `Lake.Module.recBuildElabArts.acceptKept,
    `Lake.Module.recBuildElabArts.setAside, `Lake.Module.promote, `Lake.writeStampChanges,
    `Lake.Cache.saveArtifactIfMatches, `Lake.Package.fetchBuildArchive, `Lake.Module.packLtar]

-- The definitions that take a build as their parameter `build` and run it only inside `buildAction`, directly or
-- through one another
private def buildRunners : Array Name :=
  #[`Lake.buildAction, `Lake.buildUnlessUpToDate?, `Lake.buildUnlessUpToDate, `Lake.buildFileUnlessUpToDate',
    `Lake.buildArtifactUnlessUpToDate, `Lake.NativeAction.fetch, `Lake.buildNativeArtifact]

private def carryClasses : Array String := #["afterTrigger", "unstamped", "outsideBuild"]

-- A `partial def`'s body is in `<name>._unsafe_rec` (`Lean.Compiler.mkUnsafeRecName`), a well-founded definition's
-- in `<name>._unary` or `<name>._mutual`: each is read as the body of `<name>`.
private def ownerOf (name : Name) : Name :=
  match name with
  | .str p s => if s == "_unsafe_rec" || s == "_unary" || s == "_mutual" then p else name
  | _ => name

-- A theorem runs nothing.
private def bodyOf : ConstantInfo → Option Expr
  | .defnInfo d => some d.value
  | .opaqueInfo o => some o.value
  | _ => none

private partial def binders (type : Expr) (acc : Array (Name × BinderInfo)) : Array (Name × BinderInfo) :=
  match type with
  | .forallE n _ b bi => binders b (acc.push (n, bi))
  | _ => acc

/-- The count of the leading lambdas of `e`, a definition's or a term's parameters, and the term inside them. -/
private partial def lambdas (e : Expr) (n : Nat) : Nat × Expr :=
  match e with
  | .lam _ _ b _ => lambdas b (n + 1)
  | .mdata _ b => lambdas b n
  | _ => (n, e)

/-- What a body does that this case reads. -/
private inductive Ev where
  | check
  /-- A call of `beginLinkBuild`, after which the check does not hold. -/
  | drop
  | change (what : Name)
  /-- An occurrence of the definition's own parameter `i`. -/
  | param (i : Nat)
  /-- A call of a Lake definition, with the events of each explicit argument `j` that it may run. -/
  | call (decl : Name) (args : Array (Nat × Array Ev))
  /-- A run of the term `j` that a `let` of the definition binds. -/
  | jump (j : Nat)
  /-- A call that cannot return normally: nothing after it on its path runs (read in check-only mode only). -/
  | stop
  /-- Paths, one of which runs; an empty one stands for running none of the others. -/
  | branch (alts : Array (Array Ev))
  deriving Inhabited

private def rawSpawns : Array Name := #[`IO.Process.spawn, `IO.Process.output, `IO.Process.run]

-- `Util/RemoteExec.lean`: each request to the build service goes through one of these
private def serviceFns : Array Name := #[`Lake.RemoteExec.call, `Lake.RemoteExec.hello, `Lake.RemoteExec.probe]

private def writeModes : Array Name :=
  #[`IO.FS.Mode.write, `IO.FS.Mode.writeNew, `IO.FS.Mode.append, `IO.FS.Mode.readWrite]

-- A stream's writes count as a handle's: `IO.FS.Stream.ofHandle` makes a file-backed stream, and Lake's `OutStream`
-- coerces a handle to one (`Util/Log.lean`), so a helper that writes to a stream it is given can write a file
private def contentPrims : Array Name :=
  #[`IO.FS.Handle.write, `IO.FS.Handle.putStr, `IO.FS.Handle.putStrLn, `IO.FS.Handle.truncate,
    `IO.FS.Handle.flush, `IO.FS.Stream.write, `IO.FS.Stream.putStr, `IO.FS.Stream.putStrLn, `IO.FS.Stream.flush,
    `Lean.ModuleUsage.writeFileReplacing, `Lean.writeModule]

-- The scan does not follow a value through a structure, so each form that takes a field out of a stream is a site
-- of its own: a named projection, a raw projection, and an eliminator (`casesOn`, `rec`; a `match` on a stream
-- compiles to one in its matcher's body, which the scan reads as a definition of its own)
private def streamProjSite (env : Environment) (i : Nat) : Name :=
  `IO.FS.Stream ++ ((getStructureFields env `IO.FS.Stream)[i]?.getD `proj)

private def streamFieldSite (env : Environment) (c : Name) : Bool :=
  c.getPrefix == `IO.FS.Stream && (isAuxRecursor env c || isRecCore env c ||
    (getStructureFields env `IO.FS.Stream).any (c == `IO.FS.Stream ++ ·))

-- What a guard's `throw`, `error` (`Util/Error.lean`, `Util/Log.lean`, `Util/MainM.lean`) or `failure` elaborates to
private def terminators : Array Name :=
  #[`MonadExcept.throw, `MonadExceptOf.throw, `throwThe, `Lake.MonadError.error, `Lake.MonadLog.error,
    `Lake.MainM.error, `Alternative.failure, `EStateM.throw]

private structure Scan where
  env : Environment
  /-- Each definition, by its constant's name, to the definition whose body is read for it: its own (`ownerOf`), or its
  `@[implemented_by]` implementation's. -/
  owner : Std.HashMap Name Name
  /-- The constants with `@[implemented_by]` whose implementation the scan does not read. -/
  unread : NameSet
  /-- The link carry check. -/
  checkFn : Name
  /-- `beginLinkBuild`. -/
  dropFn : Name
  /-- The body is one of `spawnFns`, whose own spawns are no changes. -/
  spawnFn : Bool
  /-- The count of the body's parameters. -/
  params : Nat
  checkOnlyMode : Bool := false
  /-- The scan of the paths where the shared check-only flag (`flags`) is false: in check-only mode no site
  changes a name (`checkOnly`), so a branch on the flag keeps only its flag-false path. -/
  flagFalse : Bool := false
  flags : NameSet := {}
  guarded : NameSet := {}
  /-- The guarded wrappers that return normally only where the flag is false (their flag-true path throws). -/
  exits : NameSet := {}

/-- The terms that a definition's `let`s bind, by number, each after the terms it can run. -/
private abbrev ScanM := StateM (Array (Array Ev))

/-- A binder inside the body's parameters. -/
private inductive Bound where
  /-- A lambda's parameter, which the scan does not follow. -/
  | plain
  | flag (positive : Bool)
  /-- The term `j` that a `let` binds, with its count of leading parameters: an occurrence runs a join point that it
  applies and a term with no parameters, and may run any other. -/
  | term (j : Nat) (jp : Bool) (params : Nat)
  deriving Inhabited

/-- The binders inside the body's parameters, innermost last. -/
private abbrev Ctx := Array Bound

private def boundAt (ctx : Ctx) (i : Nat) : Bound :=
  if i < ctx.size then ctx[ctx.size - 1 - i]! else .plain

private partial def flagPolarity? (ctx : Ctx) (e : Expr) : Option Bool := do
  let e := e.consumeMData
  if let .bvar i := e then
    let .flag positive := boundAt ctx i | none
    return positive
  let .const c _ := e.getAppFn | none
  let args := e.getAppArgs
  if (c == `Bool.not || c == `Bool.Internal.not || c == `Not) && args.size == 1 then
    return !(← flagPolarity? ctx args[0]!)
  if c == `Eq && args.size == 3 && args[0]!.isConstOf `Bool then
    for (x, y) in #[(args[1]!, args[2]!), (args[2]!, args[1]!)] do
      if y.isConstOf `Bool.true then return ← flagPolarity? ctx x
      if y.isConstOf `Bool.false then return !(← flagPolarity? ctx x)
  if ((c == `CoeSort.coe && args.any (·.isConstOf `boolToSort)) ||
      (c == `Coe.coe && args.any (·.isConstOf `boolToProp))) then
    return ← flagPolarity? ctx (← args.back?)
  none

private partial def readsCheckFlag (env : Environment) (flags : NameSet) (e : Expr) : Bool := Id.run do
  let e := e.consumeMData
  -- `show t from v` elaborates to `have this : t := v; this`, with any lift to the expected monad applied to `this`
  if let .letE _ _ v b _ := e then
    return readsCheckFlag env flags (b.instantiate1 v)
  let .const c _ := e.getAppFn | return false
  let args := e.getAppArgs
  if c == `Lake.getCheckOnly && flags.contains c then return true
  if c == `ST.Ref.get || c == `ST.Prim.Ref.get then
    return args.back?.any fun a => a.isConstOf `Lake.checkOnly && flags.contains `Lake.checkOnly
  let some (_, k) := lifts.find? (·.1 == c) | return false
  let bis := ((env.find? c).map fun info => binders info.type #[]).getD #[]
  let explicit := (Array.range args.size).filterMap fun j =>
    if (bis[j]?.map (·.2.isExplicit)).getD true then args[j]? else none
  return explicit[k]?.any (readsCheckFlag env flags)

private def mayRun (es acc : Array Ev) : Array Ev :=
  if es.isEmpty then acc else acc.push (.branch #[es, #[]])

mutual
/-- The events of `e`, which runs in sequence after `acc`, under the binders `ctx`. -/
private partial def evs (s : Scan) (ctx : Ctx) (e : Expr) (acc : Array Ev) : ScanM (Array Ev) := do
  match e with
  | .app .. =>
    let args := e.getAppArgs
    match e.getAppFn.consumeMData with
    | .const c _ => appEvs s ctx c args acc
    | .bvar i => bvarEvs s ctx i args acc
    | fn => return mayRun (← ranEvs s ctx fn) (← maybeArgs s ctx args acc)
  | .const c _ => appEvs s ctx c #[] acc
  | .bvar i => bvarEvs s ctx i #[] acc
  | .letE n _ v b _ =>
    if s.checkOnlyMode || s.flagFalse then
      if let some positive := flagPolarity? ctx v then
        return ← evs s (ctx.push (.flag positive)) b acc
    let es ← ranEvs s ctx v
    let j := (← get).size
    modify (·.push es)
    evs s (ctx.push (.term j (isJoinPoint n) (lambdas v 0).1)) b acc
  | .lam .. => return mayRun (← ranEvs s ctx e) acc
  | .proj t i b =>
    let acc := mayRun (← evs s ctx b #[]) acc
    return if s.checkOnlyMode && t == `IO.FS.Stream then acc.push (.change (streamProjSite s.env i)) else acc
  | .mdata _ b => evs s ctx b acc
  | _ => return acc

/-- An occurrence of the loose bound variable `i`, applied to `args`, after `acc`. -/
private partial def bvarEvs (s : Scan) (ctx : Ctx) (i : Nat) (args : Array Expr) (acc : Array Ev) :
    ScanM (Array Ev) := do
  let acc ← maybeArgs s ctx args acc
  if ctx.size ≤ i then
    return if i < ctx.size + s.params then acc.push (.param (s.params - 1 - (i - ctx.size))) else acc
  match boundAt ctx i with
  | .plain | .flag _ => return acc
  | .term j jp params =>
    return if params == 0 || (jp && !args.isEmpty) then acc.push (.jump j) else mayRun #[.jump j] acc

/-- The events of `e` where it runs: a function from inside its leading binders, any other term as it is. -/
private partial def ranEvs (s : Scan) (ctx : Ctx) (e : Expr) : ScanM (Array Ev) :=
  match e with
  | .lam _ _ b _ => ranEvs s (ctx.push .plain) b
  | .mdata _ b => ranEvs s ctx b
  | _ => evs s ctx e #[]

/-- Arguments that each may run or not, after `acc`. -/
private partial def maybeArgs (s : Scan) (ctx : Ctx) (args : Array Expr) (acc : Array Ev) : ScanM (Array Ev) :=
  args.foldlM (init := acc) fun acc a => do return mayRun (← ranEvs s ctx a) acc

/--
The events of `c` applied to `args`, after `acc`. Implicit and instance arguments run nothing at the call, so only the
explicit ones are read.
-/
private partial def appEvs (s : Scan) (ctx : Ctx) (c : Name) (args : Array Expr) (acc : Array Ev) :
    ScanM (Array Ev) := do
  let alts (lo hi : Nat) (acc : Array Ev) (flag? : Option Bool := none) : ScanM (Array Ev) := do
    let mut paths ← (args.extract lo hi).mapM (ranEvs s ctx ·)
    if paths.size == 2 then
      if let some positive := flag? then
        let safe := if positive then 1 else 0
        paths := if s.flagFalse then #[paths[safe]!] else paths.modify safe (#[.check] ++ ·)
    return acc.push (.branch paths)
  let maybe (lo hi : Nat) (acc : Array Ev) : ScanM (Array Ev) := maybeArgs s ctx (args.extract lo hi) acc
  let bis := ((s.env.find? c).map fun info => binders info.type #[]).getD #[]
  let explicitAt := (Array.range args.size).filter fun j => (bis[j]?.map (·.2.isExplicit)).getD true
  let explicit := explicitAt.map (args[·]!)
  let event (ev : Ev) : ScanM (Array Ev) := do return (← maybeArgs s ctx explicit acc).push ev
  -- `ite`, `dite`: `α c inst t e`; `cond`: `α b t e`; a sequencer: `m inst α β x k`
  if (c == `ite || c == `dite) && args.size ≥ 5 then
    alts 3 5 (← maybe 1 2 acc) (if s.checkOnlyMode || s.flagFalse then flagPolarity? ctx args[1]! else none) >>=
      maybe 5 args.size
  else if c == `cond && args.size ≥ 4 then
    alts 2 4 (← maybe 1 2 acc) (if s.checkOnlyMode || s.flagFalse then flagPolarity? ctx args[1]! else none) >>=
      maybe 4 args.size
  else if (s.checkOnlyMode || s.flagFalse) && c == `Bind.bind && args.size ≥ 6 &&
      readsCheckFlag s.env s.flags args[4]! then
    let first ← evs s ctx args[4]! acc
    let next ← match args[5]!.consumeMData with
      | .lam _ _ b _ => ranEvs s (ctx.push (.flag true)) b
      | _ => ranEvs s ctx args[5]!
    maybe 6 args.size (first ++ next)
  else if sequencers.contains c && args.size ≥ 6 then
    maybe 6 args.size ((← evs s ctx args[4]! acc) ++ (← ranEvs s ctx args[5]!))
  else match getMatcherInfoCore? s.env c with
    | some info =>
      let d := info.getFirstDiscrPos
      let a := info.getFirstAltPos
      let z := a + info.numAlts
      if args.size ≥ z then maybe z args.size (← alts a z (← maybe d (d + info.numDiscrs) acc))
      else maybeArgs s ctx explicit acc
    | none =>
      if c == s.checkFn then event .check
      else if c == s.dropFn then event .drop
      else if s.checkOnlyMode && terminators.contains c then event .stop
      else if s.checkOnlyMode && s.guarded.contains (userName c) then
        -- After a call of a wrapper whose flag-true path throws, the flag is false on the path that goes on
        if s.exits.contains (userName c) then event .check else maybeArgs s ctx explicit acc
      else if changePrims.contains c || s.unread.contains c ||
          (s.checkOnlyMode && (contentPrims.contains c || streamFieldSite s.env c || rawSpawns.contains c ||
            spawnFns.contains c || serviceFns.contains c)) ||
          (!s.checkOnlyMode && spawnFns.contains c && !s.spawnFn) then
        event (.change c)
      else if openPrims.contains c then
        let keeps := if s.checkOnlyMode then
            args.any (·.isConstOf `IO.FS.Mode.read) && !args.any (fun a => writeModes.any a.isConstOf)
          else args.any fun a => keepModes.any a.isConstOf
        if keeps then maybeArgs s ctx explicit acc else event (.change c)
      else match lifts.find? (·.1 == c) with
        | some (_, k) =>
          let others := (Array.range explicit.size).filterMap fun i => if i == k then none else explicit[i]?
          let acc ← maybeArgs s ctx others acc
          match explicit[k]? with
          | some x => return acc ++ (← ranEvs s ctx x)
          | none => return acc
        | none =>
          match s.owner[c]? with
          | some d =>
            let mut calls : Array (Nat × Array Ev) := #[]
            for j in explicitAt do
              let es ← ranEvs s ctx args[j]!
              unless es.isEmpty do calls := calls.push (j, es)
            return acc.push (.call d calls)
          | none => maybeArgs s ctx explicit acc
end

private structure Seen where
  /-- The check holds on some path. -/
  guard : Bool := false
  changes : Bool := false
  /-- What changes a name on a path where the check does not hold. -/
  unguarded : Array Name := #[]
  /-- The definition's parameters that occur where the check does not hold. -/
  unheld : Array Nat := #[]
  deriving Inhabited, BEq

/-- What the round before found of each definition. -/
private structure Known where
  /-- The definition holds the check at its exit on each of its paths. -/
  exitHeld : Name → Bool
  /--
  The check, held where the definition is called, holds after it: the definition reaches no `beginLinkBuild`, or it
  holds the check at its exit on each of its paths.
  -/
  keepsHeld : Name → Bool
  /-- The definition runs its argument `j` only where the check holds. -/
  argHeld : Name → Nat → Bool
  /-- The definition is classed `afterTrigger`, and changes a name before the check. -/
  isOpen : Name → Bool

private def noteChange (s : Seen) (held : Bool) (what : Name) : Seen :=
  {s with changes := true, unguarded := if held then s.unguarded else s.unguarded.push what}

private def addNew (xs : Array Nat) (x : Nat) : Array Nat :=
  if xs.contains x then xs else xs.push x

private def mergeSeen (s d : Seen) : Seen where
  guard := s.guard || d.guard
  changes := s.changes || d.changes
  unguarded := s.unguarded ++ d.unguarded
  unheld := d.unheld.foldl addNew s.unheld

/--
Each term that a `let` binds, walked from where the check does not hold and from where it does: whether the check
holds after it, and what it does.
-/
private abbrev Sums := Array ((Bool × Seen) × (Bool × Seen))

/-- Walks the events `es` of the body of `self` from `held` (whether the check holds): whether it holds after them. -/
private partial def walkEvs (k : Known) (self : Name) (sums : Sums) (es : Array Ev) (held : Bool) (s : Seen) :
    Bool × Seen :=
  es.foldl (init := (held, s)) fun (held, s) ev =>
    match ev with
    | .check => (true, {s with guard := true})
    | .drop => (false, s)
    -- Nothing after it runs on this path, so this path keeps no other path's effect unguarded after a branch
    | .stop => (true, s)
    | .change what => (held, noteChange s held what)
    | .param i => (held, if held then s else {s with unheld := addNew s.unheld i})
    | .call d args =>
      -- An argument may run during the call: one that can end with the check not held, where it held, leaves it so
      let (s, argsKeep) := args.foldl (init := (s, true)) fun (s, argsKeep) (j, es) =>
        let start := held || k.argHeld d j
        let (h, s) := walkEvs k self sums es start s
        (s, argsKeep && (if start then h else (walkEvs k self sums es true {}).1))
      let s := if d != self && k.isOpen d then noteChange s held d else s
      let s := if !held && k.exitHeld d then {s with guard := true} else s
      ((if held then k.keepsHeld d else k.exitHeld d) && argsKeep, s)
    | .jump j =>
      match sums[j]? with
      | some (free, kept) =>
        let (h, d) := if held then kept else free
        (h, mergeSeen s d)
      | none => (held, s)
    | .branch alts =>
      if alts.isEmpty then (held, s) else
        alts.foldl (init := (true, s)) fun (out, s) alt =>
          let (h, s) := walkEvs k self sums alt held s
          (out && h, s)

/-- A definition's body events and the events of the terms that its `let`s bind. -/
private abbrev Defs := Std.HashMap Name (Array Ev × Array (Array Ev))

/-- What a round finds of a definition. -/
private structure DefResult where
  /-- The check holds at the definition's exit on each of its paths. -/
  exit : Bool
  seen : Seen
  deriving Inhabited, BEq

/-- Each `let`'s term is walked before the terms that can run it, since it is numbered before them. -/
private def walkDef (k : Known) (self : Name) (body : Array Ev × Array (Array Ev)) : DefResult :=
  let sums := body.2.foldl (init := (#[] : Sums)) fun sums es =>
    sums.push (walkEvs k self sums es false {}, walkEvs k self sums es true {})
  let (exit, seen) := walkEvs k self sums body.1 false {}
  {exit, seen}

/-- Each definition's result of a round. -/
private abbrev Results := Std.HashMap Name DefResult

private def knownOf (r : Results) (arity : Std.HashMap Name Nat) (drops : NameSet) (mayOpen : Name → Bool) :
    Known where
  exitHeld d := (r[d]?.map (·.exit)).getD false
  keepsHeld d := !drops.contains d || (r[d]?.any (·.exit))
  argHeld d j := j < arity.getD d 0 && (r[d]?.any fun x => !x.seen.unheld.contains j)
  isOpen d := mayOpen d && (r[d]?.any fun x => !x.seen.unguarded.isEmpty)

/-- Whether the events `es` reach `beginLinkBuild`: a drop, or a call of one of `reach`, in an argument too. -/
private partial def evsDrop (reach : NameSet) (es : Array Ev) : Bool :=
  es.any fun
    | .drop => true
    | .call d args => reach.contains d || args.any (evsDrop reach ·.2)
    | .branch alts => alts.any (evsDrop reach ·)
    | _ => false

/--
The definitions that reach `beginLinkBuild`, in their bodies or their terms. A drop is found, never assumed, so that a
definition that calls itself, and reaches no drop, keeps the check.
-/
private def dropReach (defs : Defs) : NameSet := Id.run do
  let mut reach : NameSet := {}
  let mut grew := true
  while grew do
    grew := false
    for (d, (body, terms)) in defs do
      if !reach.contains d && (evsDrop reach body || terms.any (evsDrop reach ·)) then
        reach := reach.insert d
        grew := true
  return reach

/--
Each definition's result once the results that its callers read settle, with the round in which they settled, 0 where
they did not in 256 rounds. Where the check holds settles first, with no definition open: each round reads the round
before, from none, and can only add paths where the check holds. Then, from the `afterTrigger` definitions whose own
changes come before the check, which ones are open settles, and each round can only add open ones.
-/
private def settleScan (defs : Defs) (arity : Std.HashMap Name Nat) (drops : NameSet) (afterTrigger : Name → Bool) :
    Nat × Results := Id.run do
  let mut results : Results := {}
  let mut opens := false
  for round in [1:257] do
    let k := knownOf results arity drops fun d => opens && afterTrigger d
    let mut next : Results := {}
    let mut same := true
    for (d, body) in defs do
      let r := walkDef k d body
      if same && results[d]? != some r then same := false
      next := next.insert d r
    results := next
    if same then
      if opens then return (round, results)
      opens := true
  return (0, results)

/-- What the scan finds of a set of definitions. -/
private structure ScanResult where
  results : Results
  arity : Std.HashMap Name Nat
  /-- The type of each definition, by its name. -/
  types : Std.HashMap Name Expr
  /-- The definitions that reach `beginLinkBuild`. -/
  drops : NameSet
  /-- The round in which the results settled, 0 where they did not. -/
  rounds : Nat

/--
Scans the definitions `decls`, with `checkFn` as the link carry check, `dropFn` as `beginLinkBuild`, and `afterTrigger`
giving those classed so. A constant with `@[implemented_by]` is not scanned: a call of it is read as a call of its
implementation, or as a change where the implementation is not one of `decls`.
-/
private def scanDecls (env : Environment) (decls : Array (Name × ConstantInfo)) (checkFn dropFn : Name)
    (afterTrigger : Name → Bool) (flags : NameSet := {}) : ScanResult := Id.run do
  let implOf (name : Name) : Option Name := Lean.Compiler.getImplementedBy? env name
  let mut owner : Std.HashMap Name Name := {}
  for (name, info) in decls do
    if (bodyOf info).isSome && (implOf name).isNone then owner := owner.insert name (ownerOf (userName name))
  let mut unread : NameSet := {}
  for (name, _) in decls do
    if let some impl := implOf name then
      match owner[impl]? with
      | some d => owner := owner.insert name d
      | none => unread := unread.insert name
  let mut defs : Defs := {}
  let mut arity : Std.HashMap Name Nat := {}
  let mut types : Std.HashMap Name Expr := {}
  for (name, info) in decls do
    let some body := bodyOf info | continue
    if (implOf name).isSome then continue
    let d := ownerOf (userName name)
    if userName name == d then types := types.insert d info.type
    let (params, inner) := lambdas body 0
    arity := arity.insert d (max params (arity.getD d 0))
    let (es, terms) := defs.getD d (#[], #[])
    let scan : Scan := {
      env, owner, unread, checkFn, dropFn, spawnFn := spawnFns.contains d, params, flagFalse := !flags.isEmpty,
      flags}
    let (es', terms) := Id.run (StateT.run (evs scan #[] inner #[]) terms)
    defs := defs.insert d (es ++ es', terms)
  let drops := dropReach defs
  let (rounds, results) := settleScan defs arity drops afterTrigger
  return {results, arity, types, drops, rounds}

/-- The carry scan of synthetic bodies with the shared flag false: a branch on `Lake.getCheckOnly` keeps only its
flag-false path, where a change must still follow the check. -/
private def carryFlagShapes (env : Environment) (fails : Fails) : IO Unit := do
  let hole := mkSort .zero
  let done := mkApp (mkConst `Pure.pure) (mkConst `Unit.unit)
  let rename := mkAppN (mkConst `IO.FS.rename) #[hole, hole]
  let check := mkApp (mkConst carryCheckFn) (mkStrLit "probe")
  let seq (first next : Expr) :=
    mkAppN (mkConst `Bind.bind) #[hole, hole, hole, hole, first, .lam `_ hole next .default]
  let branch (yes no : Expr) :=
    mkAppN (mkConst `ite) #[hole, mkAppN (mkConst `Eq) #[mkConst `Bool, .bvar 0, mkConst `Bool.true], hole, yes, no]
  let flag := mkConst `Lake.getCheckOnly
  let scan : Scan := {
    env, owner := {}, unread := {}, checkFn := carryCheckFn, dropFn := carryDropFn, spawnFn := false, params := 0,
    flagFalse := true, flags := nameSet #[`Lake.getCheckOnly]
  }
  let known : Known := {
    exitHeld := fun _ => false, keepsHeld := fun _ => true, argHeld := fun _ _ => false, isOpen := fun _ => false
  }
  for (label, body, want) in #[
      -- `clearFileHash`: `if ← getCheckOnly then return`, then the check, then the change
      ("a change after a branch whose flag-false path checks", seq flag (seq (branch done check) rename), true),
      ("a change after a branch whose flag-false path does not check", seq flag (seq (branch check done) rename), false),
      ("a change on the flag-false path after a check on the flag-true path", seq flag (branch check rename), false)] do
    let events := Id.run (StateT.run (evs scan #[] body #[]) #[])
    let waits := (walkDef known .anonymous events).seen.unguarded.isEmpty
    failIf fails (waits != want) s!"carryTriggers: {label}: waits on the check = {waits}, expected {want}"

private def carryTriggers (env : Environment) (fails : Fails) : IO Unit := do
  let rows ← tableRows env fails "carryTriggers" `Lake.Resident.writeSites
  let mut classes : Std.HashMap Name String := {}
  for (decl, cls) in rows do
    failIf fails (classes.contains decl) s!"carryTriggers: duplicate table entry {decl}"
    classes := classes.insert decl cls.word
    failIf fails (!carryClasses.contains cls.word)
      s!"carryTriggers: {decl} has the class {cls.word}, none of afterTrigger, unstamped and outsideBuild"
    failIf fails (← textAt env cls 0).trimAscii.copy.isEmpty s!"carryTriggers: {decl} is classed without a reason"
  let flags := nameSet (#[`Lake.getCheckOnly, `Lake.checkOnly].filter env.contains)
  let r := scanDecls env (lakeDecls env) carryCheckFn carryDropFn (fun d => classes[d]? == some "afterTrigger") flags
  failIf fails (r.rounds == 0) "carryTriggers: the scan does not settle in 256 rounds"
  let sorted := r.results.toArray.qsort fun a b => a.1.toString < b.1.toString
  let mut writers := 0
  let mut waiting := 0
  for (d, x) in sorted do
    let s := x.seen
    unless s.changes do continue
    writers := writers + 1
    if s.unguarded.isEmpty then
      waiting := waiting + 1
    else if !classes.contains d then
      fails.modify (·.push s!"carryTriggers: {d} changes a name ({s.unguarded[0]!}) before rule 9's check, \
        and Lake.Resident.writeSites does not class it")
  for (decl, _) in rows do
    failIf fails (!(r.results[decl]?.any fun x => !x.seen.unguarded.isEmpty))
      s!"carryTriggers: stale table entry {decl}: it changes no name before rule 9's check"
  for p in carryPins do
    match r.results[p]? with
    | none => fails.modify (·.push s!"carryTriggers: {p}, a trigger of rule 9's list, is no Lake definition")
    | some x =>
      let s := x.seen
      unless s.guard && s.unguarded.isEmpty do
        let why :=
          if s.unguarded.isEmpty then "it reaches no check" else s!"it changes a name through {s.unguarded[0]!} first"
        fails.modify (·.push s!"carryTriggers: {p}, a trigger of rule 9's list, does not wait on the check ({why})")
  let known := knownOf r.results r.arity r.drops fun _ => false
  for d in buildRunners do
    match r.types[d]?.bind fun t => (binders t #[]).findIdx? (·.1 == `build) with
    | none => fails.modify (·.push s!"carryTriggers: {d} is no Lake definition with a parameter build")
    | some j =>
      failIf fails (!known.argHeld d j) s!"carryTriggers: {d} runs its build where rule 9's check does not hold"
  failIf fails (writers == 0) "carryTriggers: empty inventory (imports or scanner are incomplete)"
  for (d, what) in #[(`Lake.untar, "its IO.FS.createDirAll"), (`Lake.compileO, "its spawn of the C compiler")] do
    failIf fails (!(r.results[d]?.any (·.seen.changes))) s!"carryTriggers: the scan finds no change in {d} ({what})"
  IO.println s!"residentInventory carryTriggers: {writers} definitions change a name, {waiting} of them only after \
    rule 9's check; {rows.size} table entries; settled in round {r.rounds}"
  carryFlagShapes env fails

/-! ## `carryShapes` -/

/-
The shapes of `CarryShapes.lean`, read by `carryTriggers`' scan with `CarryShapes.check` as the link carry check and
`CarryShapes.beginLinkBuild` as `beginLinkBuild`: each assertion is the scan's verdict on a shape.
-/
private def carryShapes (env : Environment) (fails : Fails) : IO Unit := do
  let inShapes (name : Name) : Bool :=
    (env.getModuleIdxFor? name).any fun i => env.header.moduleNames[i]! == `CarryShapes
  let decls : Array (Name × ConstantInfo) := env.constants.fold (init := #[]) fun ds name info =>
    if inShapes name then ds.push (name, info) else ds
  -- `writeImpl` stands for an `afterTrigger` definition, so that a caller of `writtenOpaque` changes a name through it
  let r := scanDecls env decls `CarryShapes.check `CarryShapes.beginLinkBuild (· == `CarryShapes.writeImpl)
  failIf fails (r.rounds == 0) "carryShapes: the scan does not settle in 256 rounds"
  let known := knownOf r.results r.arity r.drops fun _ => false
  -- Each verdict is read where the scan found the definition, so that a shape it did not scan fails its assertion
  let exitFree (d : Name) : Bool := r.results[d]?.any (!·.exit)
  let unguarded (d : Name) : Bool := r.results[d]?.any fun x => !x.seen.unguarded.isEmpty
  let waits (d : Name) : Bool := r.results[d]?.any fun x => x.seen.changes && x.seen.unguarded.isEmpty
  let runsBuild (d : Name) (held : Bool) : Bool :=
    (r.types[d]?.bind fun t => (binders t #[]).findIdx? (·.1 == `build)).any (known.argHeld d · == held)
  failIf fails (!exitFree `CarryShapes.falseGuard)
    "carryShapes: falseGuard holds the check at its exit, though `pure`'s argument may run or not"
  for (d, why) in [(`CarryShapes.badRunner, "its local function may run or not"),
      (`CarryShapes.goodRunner, "its local function, and that function's argument, may run or not")] do
    failIf fails (!runsBuild d false) s!"carryShapes: {d} runs its build with the check held, though {why}"
  for (d, why) in [(`CarryShapes.caller, "falseGuard does not hold the check at its exit"),
      (`CarryShapes.pureWrapped, "`pure`'s argument may run or not"),
      (`CarryShapes.badCaller, "badRunner runs its build where the check does not hold"),
      (`CarryShapes.goodCaller, "goodRunner runs its build where the check does not hold"),
      (`CarryShapes.mapConstWriter, "`mapConst`'s arguments may run or not"),
      (`CarryShapes.mapWriter, "`<$>`'s arguments may run or not"),
      (`CarryShapes.catchWriter, "the arguments of `tryCatch` may run or not"),
      (`CarryShapes.finallyWriter, "the arguments of `tryFinally` may run or not"),
      (`CarryShapes.finallyGuarded, "the body of `try … finally` may run or not"),
      (`CarryShapes.correctWriter, "its local function may run or not"),
      (`CarryShapes.lambdaWriter, "a lambda applied where it is written may run or not"),
      (`CarryShapes.runItWriter, "an argument's check holds for nothing after the call"),
      (`CarryShapes.dropWriter, "`beginLinkBuild` drops the check"),
      (`CarryShapes.dropCaller, "startBuild drops the check in `beginLinkBuild`"),
      (`CarryShapes.implWriter, "writtenOpaque is read as its implementation, writeImpl, which writes"),
      (`CarryShapes.outsideCaller, "outsideOpaque's implementation is not read, so its call is a change")] do
    failIf fails (!unguarded d) s!"carryShapes: {d} changes no name where the check does not hold, though {why}"
  failIf fails (!waits `CarryShapes.implCheckWriter)
    "carryShapes: implCheckWriter's write does not wait on the check, though checkedOpaque is read as its \
      implementation, checkImpl, which checks"
  failIf fails (!waits `CarryShapes.recursiveCallee)
    "carryShapes: recursiveCallee's write does not wait on the check, though countDown, which calls itself, reaches \
      no beginLinkBuild"
  failIf fails (!waits `CarryShapes.readerRunWriter)
    "carryShapes: readerRunWriter's write does not wait on the check, though `ReaderT.run` runs its action, a lambda \
      that checks"
  IO.println s!"residentInventory carryShapes: {decls.size} constants scanned; settled in round {r.rounds}"

/-! ## `checkOnly` -/

/-
The background check runs the function of each kept key in check-only mode, in which every site that writes a
file, spawns a process or calls a cache or the service obeys one flag and does nothing. The
case uses the structured event scanner of `carryTriggers`, with `contentPrims` (the writes of a handle and of a stream)
in addition to the name-changing primitives and all non-read opens; each form that takes a field out of a stream (a
named or raw projection, `casesOn`, `rec`) is a site too. A bind of `getCheckOnly` or of the shared flag's read marks
its result; only a conditional on that result excludes an effect from the true/check-only branch, either by holding the
effect in its false branch or by ending its true branch with a call that cannot return (`terminators`, as
`if ← getCheckOnly then throw e` elaborates, the effect then sequenced after the conditional). A discarded or late read
establishes nothing. Join points and sequencing retain the scanner's conservative path rules; an unknown shape is not a
guard. Wrappers obey the same body check, including calls to other wrappers already proved guarded; after a call of a
guarded wrapper that returns normally only where the flag is false (`spawnProc`, which throws in check-only mode), the
flag is false. Each remaining effect must be guarded on its own path or be classed in `Lake.Resident.checkOnlySites` as
unreachable by the check.
-/

/-- The guarded wrappers, and those of them that return normally only where the flag is false. -/
private structure Wrappers where
  guarded : NameSet := {}
  exits : NameSet := {}

/-- The check of one body: whether the flag is false at its normal exit on each path (`exit`), and its effects. -/
private def checkBody (env : Environment) (flags : NameSet) (d : Name) (body : Expr) (w : Wrappers := {}) :
    DefResult := Id.run do
  let (params, inner) := lambdas body 0
  let scan : Scan := {
    env, owner := {}, unread := {}, checkFn := .anonymous, dropFn := .anonymous,
    spawnFn := false, params, checkOnlyMode := true, flags, guarded := w.guarded, exits := w.exits
  }
  let events := Id.run (StateT.run (evs scan #[] inner #[]) #[])
  let known : Known := {
    exitHeld := fun _ => false, keepsHeld := fun _ => true,
    argHeld := fun _ _ => false, isOpen := fun _ => false
  }
  return walkDef known d events

private def checkBodySeen (env : Environment) (flags : NameSet) (d : Name) (body : Expr) (w : Wrappers := {}) :
    Seen :=
  (checkBody env flags d body w).seen

private def checkBodyUnguarded (env : Environment) (flags : NameSet) (d : Name) (body : Expr) (w : Wrappers := {}) :
    Array Name :=
  (checkBodySeen env flags d body w).unguarded

/-- The guarded wrappers, from each definition's bodies (`bodies`) and its own body (`mains`), whose normal exit
decides whether a call of it leaves the flag false. -/
private def guardedWrappers (env : Environment) (bodies : Std.HashMap Name (Array Expr))
    (mains : Std.HashMap Name Expr) (flags : NameSet) : Wrappers := Id.run do
  let mut w : Wrappers := {}
  let mut grew := true
  while grew do
    grew := false
    for f in spawnFns ++ serviceFns do
      if w.guarded.contains f then continue
      let terms := bodies.getD f #[]
      if terms.isEmpty || terms.all (fun body => !(checkBodySeen env flags f body).changes) then
        continue
      if terms.all (fun body => (checkBodyUnguarded env flags f body w).isEmpty) then
        let exits := mains[f]?.any fun body => (checkBody env flags f body w).exit
        w := {w with guarded := w.guarded.insert f, exits := if exits then w.exits.insert f else w.exits}
        grew := true
  return w

private def checkOnlyShapes (env : Environment) (fails : Fails) : IO Unit := do
  let flags := nameSet #[`Lake.getCheckOnly]
  let hole := mkSort .zero
  let unit := mkConst `Unit.unit
  let done := mkApp (mkConst `Pure.pure) unit
  let write := mkAppN (mkConst `IO.FS.writeFile) #[hole, mkStrLit "x"]
  let seq (first next : Expr) :=
    mkAppN (mkConst `Bind.bind) #[hole, hole, hole, hole, first, .lam `_ hole next .default]
  let branch (yes no : Expr) :=
    mkAppN (mkConst `ite) #[hole, mkAppN (mkConst `Eq) #[mkConst `Bool, .bvar 0, mkConst `Bool.true],
      hole, yes, no]
  let flag := mkConst `Lake.getCheckOnly
  let guarded := seq flag (branch done write)
  let discarded := seq flag write
  let late := seq write (seq flag done)
  let wrongBranch := seq flag (branch write done)
  let partialGuard := seq flag (branch done (seq write done))
  let throwE := mkAppN (mkConst `MonadExcept.throw) #[hole, hole, hole, hole, mkStrLit "e"]
  let errorE := mkAppN (mkConst `Lake.MonadLog.error) #[hole, hole, hole, hole, mkStrLit "e"]
  let lift (action : Expr) := mkAppN (mkConst `MonadLiftT.monadLift) #[hole, hole, hole, hole, action]
  for (label, body, want) in #[
      ("leading conditional guard", guarded, true),
      ("discarded flag read", discarded, false),
      ("effect before flag read", late, false),
      ("effect in check-only branch", wrongBranch, false),
      ("nested guarded effect", partialGuard, true),
      ("effect after a guarded action", seq guarded write, false),
      -- `if ← getCheckOnly then throw e` with the effect sequenced after the `ite`, as `do` elaborates it
      ("effect after a throw on the flag-true path", seq flag (seq (branch throwE done) write), true),
      ("effect after an error on the flag-true path", seq flag (seq (branch errorE done) write), true),
      ("effect after a branch that ends no path", seq flag (seq (branch done done) write), false),
      ("effect after a throw on the flag-false path", seq flag (seq (branch done throwE) write), false),
      ("flag read through show", seq (mkHave `this hole flag (lift (.bvar 0))) (branch done write), true),
      ("let whose body is not the flag", seq (mkHave `this hole flag done) (branch done write), false)] do
    let safe := (checkBodyUnguarded env flags .anonymous body).isEmpty
    failIf fails (safe != want) s!"checkOnlyShapes: {label}: guarded = {safe}, expected {want}"
  for prim in #[`IO.FS.Handle.write, `IO.FS.Handle.putStr, `IO.FS.Handle.putStrLn, `IO.FS.Handle.truncate,
      `IO.FS.Stream.write, `IO.FS.Stream.putStr, `IO.FS.Stream.putStrLn, `IO.FS.Stream.flush] do
    let body := mkApp (mkConst prim) hole
    failIf fails (!(checkBodyUnguarded env {} .anonymous body).contains prim)
      s!"checkOnlyShapes: content write {prim} was not detected"
  -- `Stream.ofHandle` gives a stream whose writes are the handle's, as `OutStream`'s coercion from a handle does
  let fileStream := mkAppN (mkConst `IO.FS.Stream.putStr) #[mkApp (mkConst `IO.FS.Stream.ofHandle) hole, hole]
  failIf fails (!(checkBodyUnguarded env {} .anonymous fileStream).contains `IO.FS.Stream.putStr)
    "checkOnlyShapes: a write to a file-backed stream (IO.FS.Stream.ofHandle) was not detected"
  let streamFields := getStructureFields env `IO.FS.Stream
  failIf fails streamFields.isEmpty "checkOnlyShapes: IO.FS.Stream has no fields"
  for i in [0:streamFields.size] do
    let site := `IO.FS.Stream ++ streamFields[i]!
    failIf fails (!(checkBodyUnguarded env {} .anonymous (mkApp (.proj `IO.FS.Stream i hole) hole)).contains site)
      s!"checkOnlyShapes: a raw projection of IO.FS.Stream's {streamFields[i]!} was not detected"
    failIf fails (!(checkBodyUnguarded env {} .anonymous (mkApp (mkConst site) hole)).contains site)
      s!"checkOnlyShapes: the named projection {site} was not detected"
  -- As `IO.FS.Stream.casesOn s (fun _ _ _ _ putStr _ => putStr "x")`: the minor premise runs a field it binds
  for elim in #[`IO.FS.Stream.casesOn, `IO.FS.Stream.recOn, `IO.FS.Stream.rec] do
    failIf fails (!(checkBodyUnguarded env {} .anonymous (mkAppN (mkConst elim) #[hole, hole, hole])).contains elim)
      s!"checkOnlyShapes: an elimination of IO.FS.Stream ({elim}) was not detected"
  let guardedProj := checkBodySeen env flags .anonymous
    (seq flag (branch done (mkApp (.proj `IO.FS.Stream 0 hole) hole)))
  failIf fails (!guardedProj.changes || !guardedProj.unguarded.isEmpty)
    s!"checkOnlyShapes: a raw projection of a stream on the flag-false path: site = {guardedProj.changes}, guarded = \
      {guardedProj.unguarded.isEmpty}, expected both"
  let wrappersOf (body : Expr) : Wrappers :=
    guardedWrappers env (({} : Std.HashMap Name (Array Expr)).insert `Lake.spawnProc #[body])
      (({} : Std.HashMap Name Expr).insert `Lake.spawnProc body) flags
  for (label, body, want) in #[
      ("guarded wrapper", guarded, true),
      ("wrapper discards flag", discarded, false),
      ("wrapper reads flag after effect", late, false)] do
    let safe := (wrappersOf body).guarded.contains `Lake.spawnProc
    failIf fails (safe != want) s!"checkOnlyShapes: {label}: guarded = {safe}, expected {want}"
  let spawn := mkApp (mkConst `IO.Process.spawn) hole
  let caller := seq (mkApp (mkConst `Lake.spawnProc) hole) (mkApp (mkConst `IO.FS.Handle.putStr) hole)
  for (label, wrapper, want) in #[
      ("write after a wrapper whose guard throws", seq flag (seq (branch throwE done) spawn), true),
      ("write after a wrapper whose guard returns", seq flag (branch done spawn), false)] do
    let w := wrappersOf wrapper
    failIf fails (!w.guarded.contains `Lake.spawnProc) s!"checkOnlyShapes: {label}: the wrapper is not guarded"
    let safe := (checkBodyUnguarded env flags .anonymous caller w).isEmpty
    failIf fails (safe != want) s!"checkOnlyShapes: {label}: guarded = {safe}, expected {want}"
  IO.println "residentInventory checkOnlyShapes: conditional guards, ordering, wrappers, handle and stream writes"

private def siteVerb (prim : Name) : String :=
  if serviceFns.contains prim then "calls the build service"
  else if rawSpawns.contains prim || spawnFns.contains prim then "spawns a process"
  else if prim.getPrefix == `IO.FS.Stream && !contentPrims.contains prim then "takes a field out of a stream"
  else "writes a file"

-- Sites of the kinds that check-only mode must stop, which the scan must detect before any guarded wrapper hides
-- them: a `.hash` file's write, a compiler's spawn, a request to the service
private def checkPins : Array (Name × String) :=
  #[(`Lake.writeFileHash, "its IO.FS.writeFile"), (`Lake.compileO, "its spawn of the C compiler"),
    (`Lake.callService, "its request to the build service")]

private def checkOnly (env : Environment) (fails : Fails) : IO Unit := do
  let flags := nameSet (#[`Lake.getCheckOnly, `Lake.checkOnly].filter env.contains)
  let mut terms : Std.HashMap Name (Array Expr) := {}
  let mut mains : Std.HashMap Name Expr := {}
  for (name, info) in lakeDecls env do
    let user := userName name
    let some body := bodyOf info | continue
    let d := ownerOf user
    terms := terms.insert d ((terms.getD d #[]).push body)
    if user == d then mains := mains.insert d body
  for flag in #[`Lake.getCheckOnly, `Lake.checkOnly] do
    failIf fails (!flags.contains flag) s!"checkOnly: the shared check-only flag API {flag} is missing"
  let getter? := (env.find? `Lake.getCheckOnly).bind bodyOf
  failIf fails (!(getter?.any (readsCheckFlag env (nameSet #[`Lake.checkOnly]))))
    "checkOnly: Lake.getCheckOnly is not a read of the shared Lake.checkOnly flag"
  let wrappers := guardedWrappers env terms mains flags
  let rows ← tableRows env fails "checkOnly" `Lake.Resident.checkOnlySites
  let mut classed : NameSet := {}
  for (decl, cls) in rows do
    failIf fails (classed.contains decl) s!"checkOnly: duplicate table entry {decl}"
    classed := classed.insert decl
    failIf fails (cls.word != "unreachable") s!"checkOnly: {decl} has the class {cls.word}, not unreachable"
    failIf fails (← textAt env cls 0).trimAscii.copy.isEmpty s!"checkOnly: {decl} is classed without a reason"
  let sorted := terms.toArray.qsort fun a b => a.1.toString < b.1.toString
  let mut sites : NameSet := {}
  let mut detected : NameSet := {}
  let mut siteCount := 0
  let mut guardedSites := 0
  for (d, bodies) in sorted do
    if checkPins.any (·.1 == d) && bodies.any (fun body => (checkBodySeen env flags d body).changes) then
      detected := detected.insert d
    let seen := bodies.map fun body => checkBodySeen env flags d body wrappers
    unless seen.any (·.changes) do continue
    sites := sites.insert d
    siteCount := siteCount + 1
    let unguarded := seen.flatMap (·.unguarded)
    if unguarded.isEmpty then
      guardedSites := guardedSites + 1
    else if !classed.contains d then
      for prim in unguarded.toList.eraseDups do
        fails.modify (·.push s!"checkOnly: {d} {siteVerb prim} ({prim}) on a path not proved guarded by the shared \
          check-only flag, and Lake.Resident.checkOnlySites does not class it as unreachable")
  for (decl, _) in rows do
    failIf fails (!sites.contains decl)
      s!"checkOnly: stale table entry {decl}: it writes no file, spawns no process and calls no build service"
  for (d, what) in checkPins do
    failIf fails (!detected.contains d) s!"checkOnly: the scan finds no site in {d} ({what})"
  failIf fails (siteCount == 0) "checkOnly: empty effect-site inventory"
  IO.println s!"residentInventory checkOnly: {siteCount} definitions write a file, spawn a process, call the build \
    service or take a field out of a stream, {guardedSites} of them in check-only mode; {rows.size} table entries"
  checkOnlyShapes env fails

/-! ## `loadRecorder` -/

/-
The load's reads: each definition of `Lake.Load`, and of the CLI's `--packages` parse and `mkLoadConfig`, that reads a
file, probes a path, lists a directory or starts a process (each `git` query among them) has a row in
`Lake.Resident.loadReadSites`. A read is a call of a primitive below, or of a Lake definition outside that scope that
reaches one through its calls, or of a definition of the scope that reads and has no row; a call of a definition that
has a row is that definition's read, not its caller's. A `recorded` row calls the load's recorder (`Lake.noteLoad`)
and gives its count of reads, so that a read added to it fails until its row says how it is recorded.
-/

private def readPrims : Array Name :=
  #[`IO.FS.readFile, `IO.FS.readBinFile, `IO.FS.lines, `IO.FS.Handle.read, `IO.FS.Handle.readToEnd,
    `IO.FS.Handle.readBinToEnd, `IO.FS.Handle.getLine, `Lean.readModuleData, `Lean.importModules,
    `System.FilePath.pathExists, `System.FilePath.isDir, `System.FilePath.metadata, `System.FilePath.symlinkMetadata,
    `IO.FS.realPath, `Lean.findOLean, `System.FilePath.readDir, `System.FilePath.walkDir, `IO.Process.spawn,
    `IO.Process.output, `IO.Process.run]

-- An open reads its file unless its mode is one that only writes
private def writeOnlyModes : Array Name := #[`IO.FS.Mode.write, `IO.FS.Mode.writeNew, `IO.FS.Mode.append]

private def loadCliDecls : Array Name := #[`Lake.lakeLongOption, `Lake.LakeOptions.mkLoadConfig]

-- Where the load of `lake build` starts: the driver's parse of the command line, its `mkLoadConfig`, and the load
private def loadStarts : Array Name := #[`Lake.lakeLongOption, `Lake.LakeOptions.mkLoadConfig, `Lake.loadWorkspace]

-- Definitions that read nothing themselves but must tell the recorder: the update path's override sources
-- (`loadWorkspace`), the manifest that the update path writes, and an entry's revision that each fresh load fetches
-- again (`PackageEntry.materialize`)
private def loadPins : Array Name :=
  #[`Lake.loadWorkspace, `Lake.Workspace.writeManifest, `Lake.PackageEntry.materialize]

private def loadClasses : Array String := #["recorded", "byCaller", "pinnedByManifest", "notLoad", "resident"]

private def inLoadScope (env : Environment) (name : Name) : Bool :=
  loadCliDecls.contains (ownerOf (userName name)) ||
    (env.getModuleIdxFor? name).any fun i => (`Lake.Load).isPrefixOf env.header.moduleNames[i]!

/-- The reads in `e`: each call of a primitive (an open, unless its mode only writes) or of a constant that `reads`
holds, in the order written. -/
private partial def readCalls (reads : Name → Bool) (e : Expr) : Array Name :=
  match e with
  | .app .. =>
    let fn := e.getAppFn
    let args := e.getAppArgs
    let here : Array Name := match fn with
      | .const c _ =>
        if c == `IO.FS.Handle.mk || c == `IO.FS.withFile then
          if args.any (fun a => match a with | .const m _ => writeOnlyModes.contains m | _ => false) then #[] else #[c]
        else if readPrims.contains c || reads c then #[c] else #[]
      | _ => readCalls reads fn
    args.foldl (init := here) fun acc a => acc ++ readCalls reads a
  | .const c _ => if readPrims.contains c || c == `IO.FS.Handle.mk || c == `IO.FS.withFile || reads c then #[c] else #[]
  | .lam _ _ b _ => readCalls reads b
  | .letE _ _ v b _ => readCalls reads v ++ readCalls reads b
  | .mdata _ b | .proj _ _ b => readCalls reads b
  | _ => #[]

-- The facet tables, values whose functions a build runs, not the load (as `reachFrom` skips them)
private def facetTable (c : Name) : Bool :=
  let last := lastString (userName c)
  last.endsWith "FacetConfig" || last == "initFacetConfigs"

/-- The owners (`ownerOf`) of the Lake definitions that `starts` reach through their calls, not through `stop`. A
`partial def`'s calls are those of its body (`<name>._unsafe_rec`). -/
private def reachOwners (env : Environment) (starts : Array Name) (stop : NameSet) : NameSet := Id.run do
  let mut reached : NameSet := {}
  let mut seen : NameSet := {}
  let mut todo : Array Name := #[]
  for s in starts do
    if let some d := findDecl? env s then todo := todo.push d
  while !todo.isEmpty do
    let decl := todo.back!
    todo := todo.pop
    if seen.contains decl then continue
    seen := seen.insert decl
    let owner := ownerOf (userName decl)
    if stop.contains owner then continue
    reached := reached.insert owner
    let some info := env.find? decl | continue
    let body := (#[decl.str "_unsafe_rec"].filter env.contains) ++ usedConsts info ++
      (Lean.Compiler.getImplementedBy? env decl).toArray
    for c in body do
      if inLake env c && !facetTable c && !seen.contains c then todo := todo.push c
  return reached

private def loadRecorder (env : Environment) (fails : Fails) : IO Unit := do
  let decls := lakeDecls env
  -- The Lake definitions outside the scope that reach a primitive: those that call one, then their callers; a `partial
  -- def`'s body (`<name>._unsafe_rec`) is its own
  let mut callers : Std.HashMap Name (Array Name) := {}
  let mut reaching : NameSet := {}
  let mut todo : Array Name := #[]
  for (n, info) in decls do
    if inLoadScope env n || facetTable n then continue
    let some body := info.value? (allowOpaque := true) | continue
    if !(readCalls (fun _ => false) body).isEmpty then
      reaching := reaching.insert n
      todo := todo.push n
    for c in body.getUsedConstants ++ (Lean.Compiler.getImplementedBy? env n).toArray do
      callers := callers.insert c ((callers.getD c #[]).push n)
    let owner := ownerOf n
    if owner != n then callers := callers.insert n ((callers.getD n #[]).push owner)
  while !todo.isEmpty do
    let n := todo.back!
    todo := todo.pop
    for caller in callers.getD n #[] do
      unless reaching.contains caller do
        reaching := reaching.insert caller
        todo := todo.push caller
  -- The scope's bodies, by owner
  let mut bodies : Std.HashMap Name (Array Expr) := {}
  for (n, info) in decls do
    unless inLoadScope env n do continue
    let some body := bodyOf info | continue
    let d := ownerOf (userName n)
    bodies := bodies.insert d ((bodies.getD d #[]).push body)
  let rows ← tableRows env fails "loadRecorder" `Lake.Resident.loadReadSites
  let mut classes : Std.HashMap Name Cls := {}
  for (decl, cls) in rows do
    failIf fails (classes.contains decl) s!"loadRecorder: duplicate table entry {decl}"
    classes := classes.insert decl cls
    failIf fails (!loadClasses.contains cls.word)
      s!"loadRecorder: {decl} has the class {cls.word}, none of {loadClasses.toList}"
    let why ← textAt env cls (if cls.word == "recorded" then 1 else 0)
    failIf fails why.trimAscii.copy.isEmpty s!"loadRecorder: {decl} is classed {cls.word} without a reason"
  -- The sites, to a fixed point: a call of an unclassed site of the scope is a read of its caller
  let owners := bodies.toArray.qsort fun a b => a.1.toString < b.1.toString
  let mut sites : Std.HashMap Name (Array Name) := {}
  let mut changed := true
  let mut rounds := 0
  while changed && rounds < 64 do
    changed := false
    rounds := rounds + 1
    for (d, bs) in owners do
      let isRead (c : Name) : Bool :=
        if inLoadScope env c then
          let u := ownerOf (userName c)
          u != d && !classes.contains u && sites.contains u
        else reaching.contains c
      let calls := bs.flatMap (readCalls isRead)
      if calls.isEmpty then continue
      if (sites[d]?.map (·.size)) != some calls.size then
        sites := sites.insert d calls
        changed := true
  failIf fails changed "loadRecorder: the sites do not settle in 64 rounds"
  let usesRecorder (d : Name) : Bool :=
    (bodies.getD d #[]).any fun body => body.getUsedConstants.contains `Lake.noteLoad
  for (d, calls) in owners.filterMap (fun (d, _) => (sites[d]?).map (d, ·)) do
    unless classes.contains d do
      fails.modify (·.push s!"loadRecorder: {d} reads ({calls.toList.eraseDups}) outside the load recorder, and \
        Lake.Resident.loadReadSites does not class it")
  let loadReach := reachOwners env loadStarts {}
  let updateFree := reachOwners env #[`Lake.loadWorkspace] (({} : NameSet).insert `Lake.Workspace.updateAndMaterialize)
  for (d, cls) in rows do
    let calls := sites.getD d #[]
    if calls.isEmpty then
      fails.modify (·.push s!"loadRecorder: stale table entry {d}: it reads nothing outside the classed definitions")
      continue
    match cls.word with
    | "recorded" =>
      failIf fails (!usesRecorder d) s!"loadRecorder: {d} is classed recorded but does not call Lake.noteLoad"
      let n? : Option Nat ← match cls.fields[0]? with
        | some e => do
          try pure (some (← runMeta env (reduceEval (α := Nat) e))) catch _ => pure none
        | none => pure none
      failIf fails (n? != some calls.size)
        s!"loadRecorder: {d} reads {calls.size} times ({calls.toList.eraseDups}), and its row says {n?}"
    | "byCaller" =>
      for (caller, bs) in owners do
        unless caller != d && loadReach.contains caller do continue
        unless bs.any (fun body => body.getUsedConstants.any fun c => ownerOf (userName c) == d) do continue
        let ok := (classes[caller]?.map (·.word)).any (fun w => w == "recorded" || w == "byCaller")
        failIf fails (!ok) s!"loadRecorder: {d} is classed byCaller, but its caller {caller}, which the load \
          reaches, notes no read"
    | "pinnedByManifest" =>
      failIf fails (updateFree.contains d) s!"loadRecorder: {d} is classed pinnedByManifest, but the load reaches it \
        outside Lake.Workspace.updateAndMaterialize"
    | "notLoad" | "resident" =>
      failIf fails (loadReach.contains d) s!"loadRecorder: {d} is classed {cls.word}, but the load reaches it"
    | _ => pure ()
  for pin in loadPins do
    failIf fails (!usesRecorder pin) s!"loadRecorder: {pin} does not call Lake.noteLoad"
  failIf fails sites.isEmpty "loadRecorder: empty inventory (imports or scanner are incomplete)"
  IO.println s!"residentInventory loadRecorder: {sites.size} definitions read, {rows.size} table entries; settled in \
    round {rounds}"

end ResidentTables

open ResidentTables in
def main (args : List String) : IO UInt32 := do
  let [case] := args
    | throw <| IO.userError "usage: lean --run Tables.lean \
        <state|buildConfig|perBuildTables|keepRows|hardLinks|checkOnly|checkOnlyShapes|carryTriggers|carryShapes|\
        loadRecorder>"
  let fails : Fails ← IO.mkRef #[]
  if case == "carryShapes" then
    carryShapes (← importModules #[{ module := `CarryShapes }] {}) fails
  else
    let env ← importModules scanned {}
    match case with
    | "state" => state env fails
    | "buildConfig" => buildConfig env fails
    | "perBuildTables" => perBuildTables env fails
    | "keepRows" => keepRows env fails
    | "hardLinks" => hardLinks env fails
    | "checkOnly" => checkOnly env fails
    | "checkOnlyShapes" => checkOnlyShapes env fails
    | "carryTriggers" => carryTriggers env fails
    | "loadRecorder" => loadRecorder env fails
    | _ => throw <| IO.userError s!"unknown case {case}"
  let failures ← fails.get
  for failure in failures do
    IO.println s!"FAIL: residentInventory {failure}"
  IO.println s!"residentInventory {case}: {failures.size} failures"
  return if failures.isEmpty then 0 else 1

end
