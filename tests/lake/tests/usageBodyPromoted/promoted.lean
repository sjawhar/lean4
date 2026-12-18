module
import all Lake.Build.UsageCutoff
import all Lake.Build.Run
import Lake.Build.Index
import Lake.Build.UsagePack
import Lake.Load.Workspace
import Lean.Util.ModuleUsage.Basic
import Lean.Setup
-- `lean --run` interprets only code whose IR it loaded: that of the rest of Lake, which the probe calls
meta import Lake
/-!
LINUX-2683: a binding of an importee that a promotion of this process can still rewrite gives the body it bound, even
when the promotion rewrites the importee's records between the binding and a body read. A promotion (`Module.promote`)
removes a module's pack and writes it again with the records of the service's compile. In each case, one `JobM` action
in a production build context binds the importee `P.<case>` (`importUsage?`, with `kept` and without), whose records
are a pack, rewrites the pack as a promotion does, and only then reads the held bindings' bodies:

- `promotable`: in service mode, before any promotion is ruled out: each binding gives the body it bound (the key's
  bytes are kept, `keepsKeyBytes`);
- `ruled-out-after`: as `promotable`, with the promotion ruled out (`noteUnpromotable`, as `Module.serviceFor` notes
  a kept result) only after the binding: each binding gives the body it bound, and a binding made after the promotion
  gives the promoted record's body;
- `ruled-out`: in service mode, with the promotion ruled out before the binding: no binding gives a body (it holds the
  key's path and digest, and the key has other bytes);
- `service-off`: outside service mode, where nothing is promoted: no binding gives a body.

The bodies are compared with `fromJson?` of each record. Nothing may be logged.
-/
open Lean Lake System ModuleUsage

/-- A digest for the fixtures. -/
def dg (a b : Nat) : ModuleUsage.Digest := ⟨a.toUInt64, b.toUInt64⟩

/-- The importer of module `m` (`UsageSidecar.importerJson`'s layout): the same head for every `v`, and a body of `v`'s
own names and digests, with every list nonempty. -/
def importerJson (m : Name) (v : Nat) : Json :=
  let n (s : String) (i : Nat) : Name := m.str s!"{s}{v}_{i}"
  let names (ns : Array Name) : Json := .arr (ns.map nameToJson)
  let own := (Array.range 3).map (n "own")
  Json.mkObj [("closure", toJson (dg 0 1)),
   ("importedClosures", .arr #[.arr #[nameToJson `B, toJson (dg 0 2)]]),
   ("indirect", names #[n "ind" 0, n "ind" 1]),
   ("moduleDigest", toJson (dg 0 3)),
   ("own", .arr ((Array.range 3).map fun i => .arr #[nameToJson (n "own" i), toJson (dg (v + 1) i)])),
   ("provides", .arr #[names own, names #[n "exp" 0, n "exp" 1]]),
   ("providesDigest", toJson (dg 0 4)),
   ("specKeys", .arr #[.arr #[toJson (dg (v + 1) 9), nameToJson (n "spec" 0)]])]

/-- A key of module `m` (`Module.writeUsekey`'s layout) that records `olean` as the digest of its `.olean`, with
`importerJson m v`, written by the compile of input `v`. -/
def keyBytes (m : Name) (olean : ModuleUsage.Digest) (v : Nat) : ByteArray :=
  (Json.mkObj [("version", toJson usekeyVersion), ("usage", toJson (dg 5 v)), ("local", toJson "0000000000000000"),
    ("olean", toJson olean), ("modsys", toJson (dg 6 0)), ("closure", toJson (dg 7 0)), ("extra", .arr #[]),
    ("importer", importerJson m v), ("input", toJson s!"000000000000000{v}")]).compress.toUTF8

/-- The body of `fromJson?` of the importer of the key `bytes`. -/
def referenceOf (bytes : ByteArray) : Except String UsageImport := do
  let some text := String.fromUTF8? bytes | throw "not UTF-8"
  fromJson? (← (← Json.parse text).getObjVal? "importer")

/-- Whether `a` and `b` are the same body, their tables forced. -/
def sameBody (a b : UsageImportBody) : Bool :=
  a.own.toList == b.own.toList && a.provides == b.provides && a.indirect == b.indirect &&
    a.specKeys == b.specKeys && a.providedIds.get == b.providedIds.get &&
    a.indirectIds.get == b.indirectIds.get && a.kernelLows.get == b.kernelLows.get

/-- A case: whether the build is in service mode, and when the promotion of the importee is ruled out. -/
structure CaseSpec where
  name : String
  service : Bool
  ruledOutBefore : Bool := false
  ruledOutAfter : Bool := false

def CaseSpec.givesBody (c : CaseSpec) : Bool := c.service && !c.ruledOutBefore

def cases : Array CaseSpec := #[
  { name := "promotable", service := true },
  { name := "ruled-out-after", service := true, ruledOutAfter := true },
  { name := "ruled-out", service := true, ruledOutBefore := true },
  { name := "service-off", service := false }]

def logText (log : Lake.Log) : String :=
  "; ".intercalate (log.entries.map (·.toString) |>.toList)

/-- Fails the probe with `msg` unless `ok`. -/
def expect (ok : Bool) (msg : String) : JobM Unit :=
  unless ok do error s!"failed: {msg}"

/-- The case's one action: the importee `m`'s records are the pack `pack`, of the key `first`, and `promote` rewrites
it with the key `second`; `ref` and `promoted` are `fromJson?` of the two keys' importers. -/
def probe (c : CaseSpec) (m : Name) (importArts : NameMap ImportArtifacts) (pack : FilePath) (second : ByteArray)
    (ref promoted : UsageImport) (promote : IO Unit) : JobM Unit := do
  let some refBody ← ref.body | error "failed: the first key's reference has no body"
  let some promotedBody ← promoted.body | error "failed: the promoted key's reference has no body"
  expect (!sameBody refBody promotedBody) "the first key and the promoted one have the same body"
  if c.ruledOutBefore then noteUnpromotable m
  let hashes ← ContentHashes.new
  let mut held : Array UsageImport := #[]
  for kept in [false, true] do
    let some (_, imp) ← importUsage? hashes importArts m (kept := kept) | error s!"failed: {m} was not bound"
    held := held.push imp
  promote
  expect ((← UsagePack.readSidecarBytes? (pack.withExtension "usekey")).map (·.data) == some second.data)
    "the promotion did not rewrite the key"
  if c.ruledOutAfter then noteUnpromotable m
  for imp in held do
    match ← imp.body, c.givesBody with
    | some body, true => expect (sameBody body refBody) "a held binding's body is not the one it bound"
    | none, false => pure ()
    | some _, false => error "failed: a held binding gives a body of a key that changed after the binding"
    | none, true => error "failed: a held binding gives no body after the promotion"
  if c.ruledOutAfter then
    let some (_, imp) ← importUsage? (← ContentHashes.new) importArts m | error s!"failed: {m} was not bound again"
    let some body ← imp.body | error "failed: a binding made after the promotion gives no body"
    expect (sameBody body promotedBody) "a binding made after the promotion does not give the promoted body"
  let log ← getLog
  unless log.entries.isEmpty do error s!"failed: the probe logged: {logText log}"

/-- Runs the case `c` in its own directory under `root` and its own build context of `ws`: `none` if it passes, else
why it fails. -/
def runCase (ws : Workspace) (root : FilePath) (c : CaseSpec) : IO (Option String) := do
  let dir := root / c.name
  IO.FS.createDirAll dir
  let m := Name.mkStr2 "P" (c.name.replace "-" "")
  let olean := dir / s!"{m}.olean"
  IO.FS.writeFile olean s!"the .olean of {m}\n"
  let oleanDigest ← fileDigest olean
  let first := keyBytes m oleanDigest 0
  let second := keyBytes m oleanDigest 1
  -- as `Module.packUsageRecords` packs a module's records
  let pack := UsagePack.packOf (olean.withExtension "usekey")
  UsagePack.write pack (some first) (some "the .usage of input 0".toUTF8) (some "the .resolved of input 0".toUTF8)
  let .ok ref := referenceOf first | return some "the first key has no importer"
  let .ok promoted := referenceOf second | return some "the promoted key has no importer"
  -- as `Module.promote` replaces a module's records: it removes its pack, then packs the service's records
  let promote : IO Unit := do
    IO.FS.removeFile pack
    UsagePack.write pack (some second) (some "the .usage of input 1".toUTF8) (some "the .resolved of input 1".toUTF8)
  let importArts : NameMap ImportArtifacts := ({} : NameMap ImportArtifacts).insert m (.ofArrays #[#[olean]])
  let ctx ← mkBuildContext ws {} (← mkJobQueue)
  let action := probe c m importArts pack second ref promoted promote
  let run : BaseIO (Lake.EResult Lake.Log.Pos JobState Unit) := action.run.run'.run ctx |>.run {}
  match ← run with
  | .ok _ s => return if s.log.entries.isEmpty then none else some (logText s.log)
  | .error _ s => return some (logText s.log)

/-- A minimal workspace in `dir`, loaded as Lake loads a workspace's root (`loadWorkspaceRoot`), in service mode if
`service` (no service is reached: nothing here runs an action). -/
def loadProbeWorkspace (dir : FilePath) (service : Bool) : IO Workspace := do
  IO.FS.createDirAll dir
  IO.FS.writeFile (dir / "lakefile.toml") "name = \"probe\"\n"
  let (elan?, lean?, lake?) ← findInstall?
  let some lean := lean? | throw <| IO.userError "failed: no Lean installation found"
  let some lake := lake? | throw <| IO.userError "failed: no Lake installation found"
  let env ← match ← (Lake.Env.compute lake lean elan?).toBaseIO with
    | .ok env => pure env
    | .error e => throw <| IO.userError s!"failed: {e}"
  let remoteExec? : Option RemoteExecConfig := if service then some { endpoint := "grpc://probe:1" } else none
  let some ws ← (loadWorkspaceRoot { lakeEnv := { env with remoteExec? }, wsDir := dir }).toBaseIO
    | throw <| IO.userError "failed: the probe workspace did not load"
  return ws

public def main : IO UInt32 := do
  let root := (← IO.currentDir) / "promoted"
  let service ← loadProbeWorkspace (root / "ws-service") true
  let offline ← loadProbeWorkspace (root / "ws-local") false
  let mut failed := 0
  for c in cases do
    match ← runCase (if c.service then service else offline) root c with
    | none =>
      IO.println s!"promoted: case {c.name}: held bindings give {if c.givesBody then "their body" else "no body"}"
    | some why =>
      IO.eprintln s!"failed: case {c.name}: {why}"
      failed := failed + 1
  unless failed == 0 do return 1
  IO.println "ok"
  return 0
