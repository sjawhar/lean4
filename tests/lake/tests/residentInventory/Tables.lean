module

import Lean
import Lake.CLI.Resident.State

/-!
LINUX-2856, the watch's inventories ("The four lists"): `buildConfig` classes each field of
`Lake.BuildConfig`, `perBuildTables` classes each per-build table, `keepRows` holds
`Lake.Resident.keepRows` to the functions of Lake's built-in facets, and `hardLinks` finds each hard
link that Lake makes outside `Lake.hardLinkRecorded`. `lean --run Tables.lean <case>` prints one
`FAIL:` line for each failure of the case and exits 1 where there is one.
-/

public section

open Lean Meta

namespace ResidentTables

/-
The tables are read through their terms, reduced (`whnf`, `Lean.Meta.reduceEval`), and not through
their types, which the resident code defines with the watch. A table that does not exist is read as a
table of no rows, so that each member it would class fails:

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
  `facet : Name`, `never? : Option String` (the reason rule 5 never keeps the facet's keys) and
  `names : Array Name`: the declarations that the facet's function uses, through the Lake
  definitions it calls, to fetch (facet accessors, `fetchIn`, `fetchTargetJob`), to read the
  configuration (each field of a target's configuration, the target-holding ones among them) and to
  register a job (`Lake.withRegisterJob`).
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

/-- A row of `Lake.Resident.keepRows`, as this script reads it. -/
private structure Row where
  facet : Name
  never? : Option String
  names : Array Name

private def keepRowsOf (env : Environment) : IO (Option (Array Row)) :=
  runMeta env do
    unless (← getEnv).contains `Lake.Resident.keepRows do return none
    let mut rows : Array Row := #[]
    for e in ← arrayElems (mkConst `Lake.Resident.keepRows) do
      let facet ← nameOf (← mkProjection e `facet)
      let never ← optTextOf (← mkProjection e `never?)
      let names ← namesOf (← mkProjection e `names)
      rows := rows.push { facet, never? := never, names }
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

/-- The rows of a table of classes; a missing one (the head before the watch) as a table of no rows. -/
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

-- The plan's own examples ("The four lists"; rule 6 for the verbosity, which a caption can hold).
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

/-! ## `perBuildTables` and `keepRows`' never-kept facets -/

-- Rule 5 names these records; rule 6 the start values (the bootstrap include trace, read by kept `c.o` keys,
-- and the remote decision, which each key reads again).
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

/-! ## `keepRows` -/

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

private def facetCores : Array Name :=
  #[`Lake.Module.facetCore, `Lake.Package.facetCore, `Lake.LeanLib.facetCore, `Lake.LeanExe.facetCore,
    `Lake.ExternLib.facetCore, `Lake.InputFile.facetCore, `Lake.InputDir.facetCore]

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

/-- A facet accessor: an `abbrev` (or a facet's `fetch`) whose body is a facet's `facetCore` (`Build/Infos.lean`). -/
private def facetAccessor (env : Environment) (c : Name) : Bool := Id.run do
  let some (.defnInfo d) := env.find? c | return false
  unless (d.hints matches .abbrev) || lastString c == "fetch" do return false
  return d.value.getUsedConstants.any (facetCores.contains ·)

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

private def keepRows (env : Environment) (fails : Fails) : IO Unit := do
  let mut facets : Array (Name × Name) := #[]
  for init in initConfigs do
    match env.find? init with
    | none => fails.modify (·.push s!"keepRows: {init} is missing")
    | some info =>
      let pairs := insertPairs (info.value? (allowOpaque := true) |>.getD (.bvar 0)) #[]
      failIf fails pairs.isEmpty s!"keepRows: the scan of {init} found no facet"
      for pair in pairs do
        match pair with
        | (.const facetConst _, .const config _) =>
          facets := facets.push (← runMeta env (nameOf (mkConst facetConst)), config)
        | (facet, config) =>
          fails.modify (·.push s!"keepRows: {init} inserts {facet} ↦ {config}, which this scan cannot read")
  let rows ← match ← keepRowsOf env with
    | some rows => pure rows
    | none =>
      IO.println "residentInventory keepRows: Lake.Resident.keepRows is missing; read as a table of no rows"
      pure #[]
  for (facet, config) in facets do
    match rows.filter (·.facet == facet) with
    | #[] => fails.modify (·.push s!"keepRows: the facet {facet} ({config}) has no row")
    | #[row] =>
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

/-! ## `hardLinks` -/

-- Rule 9: `Lake.hardLinkRecorded` records each name it links; `publishNewFile` removes its own name at once.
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

end ResidentTables

open ResidentTables in
def main (args : List String) : IO UInt32 := do
  let [case] := args
    | throw <| IO.userError "usage: lean --run Tables.lean <buildConfig|perBuildTables|keepRows|hardLinks>"
  let env ← importModules scanned {}
  let fails : Fails ← IO.mkRef #[]
  match case with
  | "buildConfig" => buildConfig env fails
  | "perBuildTables" => perBuildTables env fails
  | "keepRows" => keepRows env fails
  | "hardLinks" => hardLinks env fails
  | _ => throw <| IO.userError s!"unknown case {case}"
  let failures ← fails.get
  for failure in failures do
    IO.println s!"FAIL: residentInventory {failure}"
  IO.println s!"residentInventory {case}: {failures.size} failures"
  return if failures.isEmpty then 0 else 1

end
