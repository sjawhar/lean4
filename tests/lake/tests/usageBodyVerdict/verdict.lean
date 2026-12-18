module
import all Lake.Build.UsageCutoff
import all Lake.Build.Run
import Lake.Build.Index
import Lake.Build.UsagePack
import Lake.Load.Workspace
import Lean.Util.ModuleUsage
import Lean.Setup
-- `lean --run` interprets only code whose IR it loaded: that of the rest of Lake, which the probe calls
meta import Lake
/-!
A decision that bound an importee whose record changed before it read the importee's body compiles the module, and
the usage index's pre-filter rejects the candidate it reads (LINUX-2683: a binding of a `.usekey` keeps the key's path
and digest in place of its bytes, and gives no body once the key has other bytes).

Each fixture is the records of a module `P.B` and of its imports, written by this file, in a production build context
outside service mode. A run binds `P.B`'s imports in one decision (`importUsage?`, with `kept` and without), renames
another valid key over one import's `.usekey` (`replaced`) or leaves it (`unchanged`), and only then runs the decision
(`Module.usageVerdict`) or the pre-filter (`usagePrefilter`) of `P.B`'s records in the same decision. Without the
rename the decision keeps `P.B` (`upToDate`) and the pre-filter passes it (`passed`); with it they must give `compile`
and `usage`. A `fresh` decision, which binds the imports only after the rename, reads the new key and rechecks `P.B`:
the new key changes what `P.B` used. The first body read that the rename reaches is, per fixture:

- `used`: the constants `P.B` used of `P.A` (the decision's loop over them, and the pre-filter's);
- `spec`: the specialization-cache providers of a key `P.B` looked up (both);
- `resolved`: `P.A`, whose provides digest changed (`resolvedUnchanged`);
- `claimed`: `P.C`, whose kernel constants `kernelDisjoint` compares with those of `P.A`, whose provides changed.

The probe calls only functions whose types this change and its base share, so that both run it.
-/
open Lean Lake System ModuleUsage

/-- A digest for the fixtures. -/
def dg (a b : Nat) : Digest := ⟨a.toUInt64, b.toUInt64⟩

/-- An import of `P.B`: what its key's importer holds, and the provides digest that `P.B`'s `.usage` records for it. -/
structure Importee where
  name : Name
  closure : Digest
  own : Array (Name × Digest)
  kernel : Array Name
  specKeys : Array (Digest × Name) := #[]
  providesDigest : Digest
  recorded : Digest

/-- The `importer` object of the importee's key (`UsageSidecar.importerJson`'s layout). -/
def Importee.importerJson (i : Importee) : Json :=
  Json.mkObj [
    ("closure", toJson i.closure),
    ("importedClosures", Json.arr #[]),
    ("indirect", Json.arr #[]),
    ("moduleDigest", toJson (dg 3 0)),
    ("own", Json.arr (i.own.map fun (n, d) => Json.arr #[nameToJson n, toJson d])),
    ("provides", Json.arr #[Json.arr (i.kernel.map nameToJson), Json.arr #[]]),
    ("providesDigest", toJson i.providesDigest),
    ("specKeys", Json.arr (i.specKeys.map fun (d, n) => Json.arr #[toJson d, nameToJson n]))]

/-- The bytes of the importee's key (`Module.writeUsekey`'s layout), which binds its `.olean` of digest `olean`. -/
def Importee.keyBytes (i : Importee) (olean : Digest) : ByteArray :=
  (Json.mkObj [("version", toJson usekeyVersion), ("usage", toJson (dg 5 0)), ("local", toJson "0000000000000000"),
    ("olean", toJson olean), ("modsys", toJson (dg 6 0)), ("closure", toJson (dg 7 0)), ("extra", Json.arr #[]),
    ("importer", i.importerJson)]).compress.toUTF8

def importeeA : Importee := {
  name := `P.A, closure := dg 1 1
  own := #[(`P.A.a0, dg 2 0), (`P.A.a1, dg 2 1)]
  kernel := #[`P.A.a0, `P.A.a1].qsort Name.quickLt
  providesDigest := dg 4 1, recorded := dg 4 1 }

def importeeC : Importee := {
  name := `P.C, closure := dg 1 3
  own := #[(`P.C.c0, dg 2 5)]
  kernel := #[`P.C.c0]
  providesDigest := dg 4 5, recorded := dg 4 5 }

/-- `importeeA` with provides that changed since `P.B` was compiled. -/
def importeeAChanged : Importee := { importeeA with providesDigest := dg 4 2 }

/-- A fixture: `P.B`'s imports, the key renamed over one of them (`replacement`), what `P.B` used and looked up. -/
structure Fixture where
  name : String
  importees : Array Importee
  replacement : Importee
  used : Array (Name × Array (Name × Digest)) := #[]
  lookups : Array Digest := #[]
  /-- Whether the build has a cell (`ModuleCell`) of each import, from which `kernelDisjoint` takes its imports instead
  of fetching its input. -/
  cells : Bool := false
  /-- Whether the fixture runs the pre-filter and the fresh decision too. -/
  full : Bool := false

def fixtures : Array Fixture := #[
  { name := "used", importees := #[importeeA]
    replacement := { importeeA with own := #[(`P.A.a0, dg 2 9), (`P.A.a1, dg 2 1)] }
    used := #[(`P.A, #[(`P.A.a0, dg 2 0)])], full := true },
  { name := "spec", importees := #[{ importeeA with specKeys := #[(dg 5 1, `P.A.s0)] }]
    replacement := { importeeA with specKeys := #[(dg 5 1, `P.A.s1)] }
    lookups := #[dg 5 1], full := true },
  { name := "resolved", importees := #[importeeAChanged]
    replacement := { importeeAChanged with own := #[(`P.A.a0, dg 2 9), (`P.A.a1, dg 2 1)] }, cells := true },
  { name := "claimed", importees := #[importeeAChanged, importeeC]
    replacement := { importeeC with own := #[(`P.C.c0, dg 2 6)] }, cells := true }]

/-- A run of a fixture: what it runs (`verdict`, `prefilter`, or a `fresh` decision) and whether it renames the key. -/
structure RunSpec where
  kind : String
  replace : Bool

def RunSpec.name (r : RunSpec) : String :=
  if r.kind == "fresh" then "fresh" else s!"{r.kind} {if r.replace then "replaced" else "unchanged"}"

/-- What the run `r` must give. -/
def RunSpec.expected (r : RunSpec) : String :=
  match r.kind, r.replace with
  | "verdict", false => "upToDate"
  | "verdict", true => "compile"
  | "prefilter", false => "passed"
  | "prefilter", true => "usage"
  | _, _ => "recheck"

def Fixture.runs (f : Fixture) : Array RunSpec :=
  let both : Array RunSpec := #[{ kind := "verdict", replace := false }, { kind := "verdict", replace := true }]
  if f.full then
    both ++ #[{ kind := "fresh", replace := true }, { kind := "prefilter", replace := false },
      { kind := "prefilter", replace := true }]
  else both

def verdictName : UsageVerdict → String
  | .upToDate => "upToDate"
  | .recheck => "recheck"
  | .compile _ => "compile"

def verdictText : UsageVerdict → String
  | .compile why => s!"compile ({why})"
  | v => verdictName v

def prefilterName : UsagePrefilter → String
  | .key => "key"
  | .usage => "usage"
  | .passed _ => "passed"

/-- `name, digest` pairs as a `.usage` lists them. -/
def pairs (ps : Array (Name × Digest)) : Json :=
  Json.arr (ps.map fun (n, d) => Json.arr #[nameToJson n, toJson d])

/--
The run `r` of fixture `f` in `dir`, one action: writes the records of `P.B` (`modB`) and of its imports (`imports`, the
modules of `f.importees`), binds the imports, renames the replacement over its key if `r.replace`, then runs the
decision or the pre-filter. Returns the name of what it gave, with the compile's reason.
-/
def runFixture (f : Fixture) (r : RunSpec) (dir : FilePath) (modB : Lake.Module) (imports : Array Lake.Module) :
    JobM (String × String) := do
  IO.FS.createDirAll dir
  let mut importArts : NameMap ImportArtifacts := {}
  for i in f.importees do
    let olean := dir / s!"{i.name}.olean"
    IO.FS.writeFile olean s!"the .olean of {i.name}\n"
    IO.FS.writeBinFile (olean.withExtension "usekey") (i.keyBytes (← fileDigest olean))
    importArts := importArts.insert i.name (.ofArrays #[#[olean]])
  let presetup : ModulePreSetup := {
    trace := .nil, irSigTrace := .nil, localTrace := .nil, srcMTime := 0, srcHash := .nil
    srcFile := dir / "P.B.lean", isModule := false
    directImports := imports.map fun m => { module := m.name, module? := some m }
    directImportArts := {}, plugins := #[], dynlibs := #[], leanOptions := {} }
  -- `P.B`'s `.resolved` (no name: a check that reads it compares no provider), `.usage`, `.olean` and key
  let resolvedBytes := encodeResolved #[]
  let resolvedFile := dir / "P.B.resolved"
  IO.FS.writeBinFile resolvedFile resolvedBytes
  let digested := (f.importees.map fun i => (i.name, i.recorded)).qsort (Name.quickLt ·.1 ·.1)
  let importedClosures := (f.importees.map fun i => (i.name, i.closure)).qsort (Name.quickLt ·.1 ·.1)
  let specLookups := specProviders f.lookups (f.importees.map fun i => (i.name, i.specKeys))
  let usageBytes := (Json.mkObj [
    ("version", toJson usageVersion), ("noskip", toJson false), ("moduleDigest", toJson (dg 9 0)),
    ("closure", toJson (dg 8 0)), ("digested", pairs digested), ("importedClosures", pairs importedClosures),
    ("importedDigests", Json.arr #[]), ("own", Json.arr #[]),
    ("used", Json.arr (f.used.map fun (m, cs) => Json.arr #[nameToJson m, pairs cs])),
    ("extra", Json.arr #[]), ("resolvedDigest", toJson (Digest.ofBytes resolvedBytes)),
    ("resolvedAll", toJson false), ("providesDigest", toJson (dg 9 1)),
    ("provides", Json.arr #[Json.arr #[], Json.arr #[]]), ("indirect", Json.arr #[]), ("specKeys", Json.arr #[]),
    ("specLookups", Json.arr (specLookups.map fun (k, d) => Json.arr #[toJson k, toJson d]))]).compress.toUTF8
  let usageFile := dir / "P.B.usage"
  IO.FS.writeBinFile usageFile usageBytes
  let oleanB := dir / "P.B.olean"
  IO.FS.writeFile oleanB "the .olean of P.B\n"
  let modsys ← modsysHash (← ContentHashes.new) importArts
  let some closure ← foldClosureHash presetup fun m => return (f.importees.find? (·.name == m)).map (·.closure)
    | error "failed: the closure of P.B does not fold"
  let keyBytes := (Json.mkObj [("version", toJson usekeyVersion), ("usage", toJson (Digest.ofBytes usageBytes)),
    ("local", toJson presetup.localTrace.hash.hex), ("olean", toJson (← fileDigest oleanB)), ("modsys", toJson modsys),
    ("closure", toJson closure), ("extra", Json.arr #[]),
    ("importer", Json.mkObj [("closure", toJson (dg 8 0)), ("importedClosures", pairs importedClosures),
      ("indirect", Json.arr #[]), ("moduleDigest", toJson (dg 9 0)), ("own", Json.arr #[]),
      ("provides", Json.arr #[Json.arr #[], Json.arr #[]]), ("providesDigest", toJson (dg 9 1)),
      ("specKeys", Json.arr #[])])]).compress.toUTF8
  let usekeyFile := dir / "P.B.usekey"
  IO.FS.writeBinFile usekeyFile keyBytes
  if f.cells then
    publishFacts { cells := f.importees.map fun i =>
      (i.name, ({ allArts := .ofArrays #[#[dir / s!"{i.name}.olean"]], children := #[], outside := #[]
                  findable := true } : ModuleCell)) }
  let hashes ← ContentHashes.new
  if r.kind != "fresh" then
    for i in f.importees do
      for kept in [true, false] do
        let some _ ← importUsage? hashes importArts i.name (kept := kept) | error s!"failed: {i.name} was not bound"
  if r.replace then
    let replaced := f.replacement
    let olean := dir / s!"{replaced.name}.olean"
    let tmp := dir / "replacement"
    IO.FS.writeBinFile tmp (replaced.keyBytes (← fileDigest olean))
    IO.FS.rename tmp (olean.withExtension "usekey")
  if r.kind == "prefilter" then
    -- an importee as the decision bound it, as the usage index's lookup gives the pre-filter its importees
    let importee? (m : Name) : JobM (Option (Option Digest × UsageImport)) := do
      let some read := (← hashes.imports.get)[m]? | return none
      let .ok (some (olean, imp)) := read.2 | return none
      return some (← hashes.find? olean, imp)
    let memo ← IO.mkRef ({} : UsageMemo)
    let p ← usagePrefilter presetup importArts hashes importee? usekeyFile usageFile (dir / "P.B.compact") memo
    return (prefilterName p, prefilterName p)
  let files : UsageFiles := { usekey := usekeyFile, usage := usageFile, olean := oleanB, resolved? := some resolvedFile }
  let v ← modB.usageVerdict presetup importArts hashes files
  return (verdictName v, verdictText v)

def logText (log : Lake.Log) : String :=
  "; ".intercalate (log.entries.map (·.toString) |>.toList)

/-- Runs `r` of `f` in its own directory under `root` and its own build context of `ws`: what it gave, or why it failed. -/
def runCase (ws : Workspace) (root : FilePath) (f : Fixture) (r : RunSpec) :
    IO (Except String (String × String)) := do
  let some modB := ws.findModule? `P.B | return .error "P.B is not a module of the workspace"
  let some imports := f.importees.mapM (ws.findModule? ·.name) | return .error "an import is not a workspace module"
  let dir := root / f.name / r.name.replace " " "-"
  let ctx ← mkBuildContext ws {} (← mkJobQueue)
  let action := runFixture f r dir modB imports
  let run : BaseIO (Lake.EResult Lake.Log.Pos JobState (String × String)) := action.run.run'.run ctx |>.run {}
  match ← run with
  | .ok v _ => return .ok v
  | .error _ s => return .error (logText s.log)

/-- A workspace in `dir` whose library `P` has the modules `P.A`, `P.B` and `P.C`, loaded as Lake loads a workspace's
root (`loadWorkspaceRoot`), outside service mode. -/
def loadProbeWorkspace (dir : FilePath) : IO Workspace := do
  IO.FS.createDirAll dir
  IO.FS.writeFile (dir / "lakefile.toml") "name = \"probe\"\n\n[[lean_lib]]\nname = \"P\"\n"
  let (elan?, lean?, lake?) ← findInstall?
  let some lean := lean? | throw <| IO.userError "failed: no Lean installation found"
  let some lake := lake? | throw <| IO.userError "failed: no Lake installation found"
  let env ← match ← (Lake.Env.compute lake lean elan?).toBaseIO with
    | .ok env => pure env
    | .error e => throw <| IO.userError s!"failed: {e}"
  let some ws ← (loadWorkspaceRoot { lakeEnv := { env with remoteExec? := none }, wsDir := dir }).toBaseIO
    | throw <| IO.userError "failed: the probe workspace did not load"
  return ws

public def main : IO UInt32 := do
  let root := (← IO.currentDir) / "verdict"
  let ws ← loadProbeWorkspace (root / "ws")
  let mut failed := 0
  for f in fixtures do
    for r in f.runs do
      match ← runCase ws root f r with
      | .ok (got, text) =>
        if got == r.expected then
          IO.println s!"verdict: {f.name} {r.name}: {text}"
        else
          IO.eprintln s!"failed: {f.name} {r.name}: {text}, not {r.expected}"
          failed := failed + 1
      | .error why =>
        IO.eprintln s!"failed: {f.name} {r.name}: {why}"
        failed := failed + 1
  unless failed == 0 do return 1
  IO.println "ok"
  return 0
