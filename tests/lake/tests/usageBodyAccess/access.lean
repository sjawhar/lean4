module
import all Lake.Build.UsageCutoff
import all Lake.Build.Run
import Lake.Build.Index
import Lake.Load.Workspace
import Lean.Util.ModuleUsage.Basic
import Lean.Elab.SyntheticMVars
import Lean.ResolveName
import Lean.Util.FindExpr
import Lean.Util.Path
import Lean.Structure
import Lean.ProjFns
import Lean.AuxRecursor
import Lean.PrivateName
import Lean.AddDecl
import Lean.ImportingFlag
-- `lean --run` interprets only code whose IR it loaded: that of the rest of Lake, which cases 5 and 6 call
meta import Lake
/-!
LINUX-2265's condition on LINUX-2683's binding of a usage record: no reader can read a body field without the
accessor. A binding (`UsageImport`) holds its head and `deferred`, where it finds its body (`UsageImportDeferred`: the
body itself, or the key's path and digest), from which only `UsageImport.body` gives the body (`UsageImportBody`), in
`JobM`, failing if the body does not parse. Each case below holds:

1. No body field elaborates on a binding: `fun (imp : Lake.UsageImport) => imp.<field>` for each field of
   `UsageImportBody`, read from the environment, which holds at least `own`, `provides`, `indirect`, `specKeys`,
   `providedIds`, `indirectIds` and `kernelLows`. (Controls: each does on a body, and each head field and `deferred`
   does on a binding.)
2. A binding's fields, flattened, are exactly `moduleDigest`, `closure`, `importedClosures`, `providesDigest` and
   `deferred`.
3. No empty body: neither `(default : Lake.UsageImportBody)` nor `({} : Lake.UsageImportBody)` elaborates.
4. Of the definitions of `import Lake` (theorems aside), only `UsageImport.body`, `UsekeySidecar.bodyOfBytes`, the
   declarations under them, and those that Lean generates for `UsageImport` (its projections, constructor, recursors,
   no-confusion declarations, `noConfusionType` and `SizeOf` functions) read `UsageImport.deferred` or take a
   `UsageImport` apart. The scan prints every other one, and it finds a scratch definition in `Lake.UsageImport` that
   returns `imp.deferred`, which this file adds to the same environment.
5. A binding whose body is `UsekeySidecar.bodyOfBytes` of bytes that are not a key makes `UsageImport.body` fail in
   `JobM` with the parse's message, and gives no body: whether it holds those bytes, or the path of a file of those
   bytes with their digest.
6. For a valid key's bytes, written to a file, the body that `UsageImport.body` gives through `SidecarKept.keep`, with
   the key's path and digest and with its bytes, is the body of `fromJson?` of the same bytes, field by field and for
   each forced table.

Cases 1 to 4 elaborate and scan in the environment of `import Lake`, which `importModules` reads with every module's
private part and its environment extensions, so that instances and structure instances elaborate there as in a file
that imports Lake (controls show that they do); cases 5 and 6 run in a production build context.
-/
open Lean Elab Lake System

/-- The fields that a binding keeps beside `deferred`. -/
def headFields : Array Name := #[`moduleDigest, `closure, `importedClosures, `providesDigest]

/-- The fields that leave a binding for `UsageImportBody`: a body holds at least these. -/
def bodyFieldsAtLeast : Array Name :=
  #[`own, `provides, `indirect, `specKeys, `providedIds, `indirectIds, `kernelLows]

/-- Runs `x` in `env`. -/
def runIn {α : Type} (env : Environment) (x : TermElabM α) : IO α := do
  let ctx : Core.Context := { fileName := "access.lean", fileMap := default, maxHeartbeats := 0 }
  let (a, _) ← x.run'.run'.toIO ctx { env }
  return a

/-- The syntax of the term `src`. -/
def parseTerm (src : String) : TermElabM Syntax := do
  match Parser.runParserCategory (← getEnv) `term src with
  | .ok stx => return stx
  | .error e => throwError "`{src}` does not parse: {e}"

/-- Whether the term `src` elaborates with no error; nothing that elaborating it adds to the state stays. -/
def elaborates (src : String) : TermElabM Bool := do
  let stx ← parseTerm src
  let saved ← saveState
  let attempt : TermElabM Bool := Term.withoutErrToSorry do
    let e ← instantiateMVars (← Term.elabTermAndSynthesize stx none)
    return !e.hasSyntheticSorry && !(← Lean.MonadLog.hasErrors)
  -- the positions of `stx`, which a message's hint reads, are in `src`
  let ok ← withTheReader Core.Context (fun ctx => { ctx with fileMap := .ofString src }) do
    tryCatch attempt fun _ => pure false
  restoreState saved
  return ok

/-- The structure that `name` resolves to. -/
def structureOf (name : Name) : TermElabM Name := do
  let n ← resolveGlobalConstNoOverload (mkIdent name)
  unless isStructure (← getEnv) n do throwError "{name} is not a structure"
  return n

def case1 : TermElabM (Array String) := do
  let body := getStructureFieldsFlattened (← getEnv) (← structureOf `Lake.UsageImportBody)
    (includeSubobjectFields := false)
  let mut errs := #[]
  for f in bodyFieldsAtLeast do
    unless body.contains f do errs := errs.push s!"case 1: UsageImportBody has no field {f}"
  for f in body do
    if (← elaborates s!"fun (imp : Lake.UsageImport) => imp.{f}") then
      errs := errs.push s!"case 1: a binding has the body field {f}"
    unless (← elaborates s!"fun (b : Lake.UsageImportBody) => b.{f}") do
      errs := errs.push s!"case 1 (control): a body does not have its field {f}"
  for f in headFields.push `deferred do
    unless (← elaborates s!"fun (imp : Lake.UsageImport) => imp.{f}") do
      errs := errs.push s!"case 1 (control): a binding does not have its field {f}"
  return errs

def case2 : TermElabM (Array String) := do
  let fields := getStructureFieldsFlattened (← getEnv) (← structureOf `Lake.UsageImport)
    (includeSubobjectFields := false)
  let want := headFields.push `deferred
  if fields.size == want.size && want.all fields.contains then return #[]
  return #[s!"case 2: a binding's fields are {fields}, not {want}"]

def case3 : TermElabM (Array String) := do
  let mut errs := #[]
  for src in #["(default : Lake.UsageImportBody)", "({} : Lake.UsageImportBody)"] do
    if (← elaborates src) then errs := errs.push s!"case 3: `{src}` elaborates"
  -- the type, an instance and a structure instance of all defaults elaborate
  for src in #["fun (b : Lake.UsageImportBody) => b", "(default : Nat)", "({} : Lake.LogConfig)"] do
    unless (← elaborates src) do errs := errs.push s!"case 3 (control): `{src}` does not elaborate"
  return errs

/-- `n` without its private prefix. -/
def declUserName (n : Name) : Name := (privateToUserName? n).getD n

/-- Whether the definition `ci` (theorems aside) reads `UsageImport.deferred`, as its projection function or as a
projection of its index `idx`, or takes a `UsageImport` apart (`casesOn`, `rec`, `recOn`). -/
def readsDeferred (idx : Nat) (ci : ConstantInfo) : Bool :=
  match ci with
  | .thmInfo _ => false
  | _ =>
    match ci.value? (allowOpaque := true) with
    | none => false
    | some v => (v.find? fun e => match e with
      | .const n _ =>
        let u := declUserName n
        u == `Lake.UsageImport.deferred || u == `Lake.UsageImport.casesOn || u == `Lake.UsageImport.rec ||
          u == `Lake.UsageImport.recOn
      | .proj s i _ => declUserName s == `Lake.UsageImport && i == idx
      | _ => false).isSome

/-- Whether `n` may read `deferred`: `UsageImport.body`, `UsekeySidecar.bodyOfBytes` and the
declarations under them, or one that Lean generates for `UsageImport`. A declaration that only sits in the namespace
`Lake.UsageImport` may not. -/
def mayRead (env : Environment) (n : Name) : Bool :=
  let u := declUserName n
  (`Lake.UsageImport.body).isPrefixOf u || (`Lake.UsekeySidecar.bodyOfBytes).isPrefixOf u ||
    (env.getProjectionFnInfo? n).any (fun info => declUserName info.ctorName == `Lake.UsageImport.mk) ||
    u == `Lake.UsageImport.mk || u == `Lake.UsageImport.noConfusionType ||
    ((`Lake.UsageImport).isPrefixOf u && (isAuxRecursor env n || isNoConfusion env n)) ||
    (u.getPrefix == `Lake.UsageImport && match u with
      | .str _ s => s.startsWith "_sizeOf_"
      | _ => false)

/-- The definitions of `env`'s Lake modules, and of no module (those added to `env` itself), that read `deferred`
(`readsDeferred`) and may not (`mayRead`). No other module can name `Lake.UsageImport`. -/
def deferredReaders (env : Environment) (idx : Nat) : Array Name :=
  env.constants.fold (init := #[]) fun acc n ci =>
    let inLake := match env.getModuleIdxFor? n with
      | some i => env.header.moduleNames[i.toNat]!.getRoot == `Lake
      | none => true
    if inLake && readsDeferred idx ci && !mayRead env n then acc.push n else acc

/-- The scratch definition of case 4. -/
def scratchName : Name := `Lake.UsageImport.scratchReadsDeferred

/-- Adds `scratchName`, which returns `imp.deferred`, to the environment. -/
def addScratch : TermElabM Unit := do
  let value ← instantiateMVars
    (← Term.elabTermAndSynthesize (← parseTerm "fun (imp : Lake.UsageImport) => imp.deferred") none)
  let type ← instantiateMVars (← Meta.inferType value)
  addDecl <| .defnDecl { name := scratchName, levelParams := [], type, value, hints := .opaque, safety := .safe }

def case4 : TermElabM (Array String) := do
  let some idx := (getStructureFields (← getEnv) (← structureOf `Lake.UsageImport)).findIdx? (· == `deferred)
    | return #["case 4: a binding has no field deferred"]
  addScratch
  let readers := deferredReaders (← getEnv) idx
  let mut errs := #[]
  unless readers.contains scratchName do
    errs := errs.push s!"case 4: the scan does not find {scratchName}, which reads imp.deferred"
  for n in readers do
    unless n == scratchName do errs := errs.push s!"case 4: {n} reads deferred"
  return errs

def logText (log : Lake.Log) : String :=
  "; ".intercalate (log.entries.map (·.toString) |>.toList)

/-- Runs `x` as one action in a new production build context of `ws`. -/
def runJob {α : Type} (ws : Workspace) (x : JobM α) : IO (Lake.EResult Lake.Log.Pos Lake.JobState α) := do
  let ctx ← mkBuildContext ws {} (← mkJobQueue)
  let run : BaseIO (Lake.EResult Lake.Log.Pos Lake.JobState α) := x.run.run'.run ctx |>.run {}
  return ← run

/-- A digest for the fixtures. -/
def dg (a b : Nat) : ModuleUsage.Digest := ⟨a.toUInt64, b.toUInt64⟩

/-- An importer (`UsageSidecar.importerJson`'s layout) of `v`'s names and digests, with `v + 2` entries in each body
list, and `own` in its place if given. -/
def importerFields (v : Nat) (own? : Option Json := none) : List (String × Json) :=
  let n (s : String) (i : Nat) : Name := .mkNum (Name.mkStr3 "Acc" s!"M{v % 3}" s!"{s}{v}") i
  let names (ns : Array Name) : Json := .arr (ns.map ModuleUsage.nameToJson)
  let k := v + 2
  let own := (Array.range k).map (n "own")
  [("closure", toJson (dg 1 v)),
   ("importedClosures",
    .arr ((Array.range (v % 3 + 1)).map fun i => .arr #[ModuleUsage.nameToJson (n "imp" i), toJson (dg 2 i)])),
   ("indirect", names ((Array.range k).map (n "ind"))),
   ("moduleDigest", toJson (dg 3 v)),
   ("own", own?.getD (.arr (own.map fun c => .arr #[ModuleUsage.nameToJson c, toJson (dg (v + 6) c.hash.toNat)]))),
   ("provides", .arr #[names own, names ((Array.range k).map (n "exp"))]),
   ("providesDigest", toJson (dg 4 v)),
   ("specKeys", .arr ((Array.range k).map fun i => .arr #[toJson (dg 5 i), ModuleUsage.nameToJson (n "spec" i)]))]

/-- The bytes of a key (`Module.writeUsekey`'s layout) of format version `version` whose importer is `importer`. -/
def keyBytes (importer : Json) (version := usekeyVersion) : ByteArray :=
  (Json.mkObj [("version", toJson version), ("usage", toJson (dg 7 0)), ("local", toJson "0000000000000000"),
    ("olean", toJson (dg 8 0)), ("modsys", toJson (dg 9 0)), ("closure", toJson (dg 10 0)), ("extra", .arr #[]),
    ("importer", importer)]).compress.toUTF8

/-- Bytes that a key's body cannot be parsed from. -/
def badKeys : Array (String × ByteArray) := #[
  ("bytes that are not a key's text", "not a usage key".toUTF8),
  ("a key whose importer.own has the wrong type",
    keyBytes (Json.mkObj (importerFields 0 (own? := some (.str "wrong"))))),
  ("a key of another format version", keyBytes (Json.mkObj (importerFields 0)) (version := usekeyVersion + 1))]

def case5 (ws : Workspace) (dir : FilePath) : IO (Array String) := do
  let .ok (some key) :=
      parseUsageSidecar.parse UsekeySidecar usekeyVersion (keyBytes (Json.mkObj (importerFields 1)))
    | return #["case 5: the valid key does not parse"]
  let mut errs := #[]
  for (what, bytes) in badKeys, i in [0:badKeys.size] do
    let msg? := match UsekeySidecar.bodyOfBytes bytes with
      | Except.ok _ => none
      | Except.error msg => some msg
    if msg?.isNone then errs := errs.push s!"case 5: UsekeySidecar.bodyOfBytes gives a body of {what}"
    let msg := msg?.getD ""
    let path := dir / s!"bad{i}.usekey"
    IO.FS.writeBinFile path bytes
    let forms : Array (String × UsageImportDeferred) := #[
      ("its bytes", .kept (.mk fun _ => UsekeySidecar.bodyOfBytes bytes)),
      ("its path and digest", .record path (ModuleUsage.Digest.ofBytes bytes) (← Std.Mutex.new none))]
    for (form, deferred) in forms do
      let imp : UsageImport := { key.importer with deferred }
      let read : JobM Unit := discard imp.body
      match ← runJob ws read with
      | .ok _ _ => errs := errs.push s!"case 5: UsageImport.body of {form} gives a body of {what}"
      | .error _ s =>
        let logged := s.log.entries.any fun e =>
          e.level == .error && (msg.isEmpty || (e.message.splitOn msg).length > 1)
        unless logged do
          errs := errs.push s!"case 5: UsageImport.body of {form} fails on {what} without the message {msg}"
  return errs

/-- Whether `a` and `b` are the same body, their tables forced. -/
def sameBody (a b : Lake.UsageImportBody) : Bool :=
  a.own.toList == b.own.toList && a.provides == b.provides && a.indirect == b.indirect &&
    a.specKeys == b.specKeys && a.providedIds.get == b.providedIds.get &&
    a.indirectIds.get == b.indirectIds.get && a.kernelLows.get == b.kernelLows.get

def case6 (ws : Workspace) (dir : FilePath) : IO (Array String) := do
  let mut errs := #[]
  for v in [0:6] do
    let bytes := keyBytes (Json.mkObj (importerFields v))
    let path := dir / s!"key{v}.usekey"
    IO.FS.writeBinFile path bytes
    match parseUsageSidecar.parse UsekeySidecar usekeyVersion bytes with
    | .ok (some key) =>
      for keepBytes in [false, true] do
        let kept : UsekeySidecar ← SidecarKept.keep key path bytes (ModuleUsage.Digest.ofBytes bytes) keepBytes
        let same : JobM Bool := do
          let head := kept.importer.moduleDigest == key.importer.moduleDigest &&
            kept.importer.closure == key.importer.closure &&
            kept.importer.importedClosures == key.importer.importedClosures &&
            kept.importer.providesDigest == key.importer.providesDigest
          let some keptBody ← kept.importer.body | return false
          let some keyBody ← key.importer.body | return false
          return head && sameBody keptBody keyBody
        match ← runJob ws same with
        | .ok true _ => pure ()
        | .ok false _ =>
          errs := errs.push s!"case 6: key {v}, keepBytes {keepBytes}: the kept binding is not fromJson?'s"
        | .error _ s => errs := errs.push s!"case 6: key {v}, keepBytes {keepBytes}: {logText s.log}"
    | _ => errs := errs.push s!"case 6: key {v} does not parse"
  return errs

/-- A minimal workspace in `dir`, loaded as Lake loads a workspace's root (`loadWorkspaceRoot`). -/
def loadProbeWorkspace (dir : FilePath) : IO Workspace := do
  IO.FS.createDirAll dir
  IO.FS.writeFile (dir / "lakefile.toml") "name = \"probe\"\n"
  let (elan?, lean?, lake?) ← findInstall?
  let some lean := lean? | throw <| IO.userError "failed: no Lean installation found"
  let some lake := lake? | throw <| IO.userError "failed: no Lake installation found"
  let env ← match ← (Lake.Env.compute lake lean elan?).toBaseIO with
    | .ok env => pure env
    | .error e => throw <| IO.userError s!"failed: {e}"
  let some ws ← (loadWorkspaceRoot { lakeEnv := env, wsDir := dir }).toBaseIO
    | throw <| IO.userError "failed: the probe workspace did not load"
  return ws

public def main : IO UInt32 := do
  initSearchPath (← findSysroot)
  -- the extensions' states, which instances and structure instances read, need the imported modules' initializers
  unsafe enableInitializersExecution
  let env ← importModules #[{ module := `Lake }] {} (loadExts := true)
  let elaborated ← runIn env do
    return #[← case1, ← case2, ← case3, ← case4]
  let dir := (← IO.currentDir) / "access"
  let ws ← loadProbeWorkspace (dir / "ws")
  let results := elaborated ++ #[← case5 ws dir, ← case6 ws dir]
  for r in results, i in [1:results.size + 1] do
    if r.isEmpty then IO.println s!"access: case {i} holds"
    for e in r do IO.eprintln s!"failed: {e}"
  unless results.all (·.isEmpty) do return 1
  IO.println "ok"
  return 0
