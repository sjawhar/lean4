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
A check's binding of an importee (`importUsage?`) gives the body of the record it was bound to, or no body if that
record changed after the binding, and never another record's body (LINUX-2683: a binding of a `.usekey` keeps the
key's path and digest in place of its bytes). In each of 20 cases (the record is a standalone `.usekey`, a `.usekey` in
a `.usepack`, a module-system `.usage`, or a module-system `.usage` in a `.usepack`; it is replaced by a valid record of
other body values, removed, or, for a key, left alone; the binding is made with `kept` or without), one `JobM` action
in a production build context outside service mode binds `A` once, replaces or removes the record with synchronous IO,
checks that the file really changed, and only then reads the held binding's body (`bodyOf`, the one read of a body field
in this file). A module-system `.usage` keeps its parse, so its binding gives the reference, `fromJson?` of the
record's bytes read before the change; so does a key left alone. A key replaced or removed gives no body; with its
first record put back, the same binding reads it again and gives the reference. Nothing may be logged: removing the
record gives no error and no read warning.
-/
open Lean Lake System ModuleUsage

/-- The body fields of a binding (`UsageImport`), as this test reads them (`bodyOf`). -/
structure Body where
  own : NameMap ModuleUsage.Digest
  provides : Array Name × Array Name
  indirect : Array Name
  specKeys : Array (ModuleUsage.Digest × Name)
  providedIds : Thunk (Array (ModuleUsage.Digest × UInt8))
  indirectIds : Thunk (Array ModuleUsage.Digest)
  kernelLows : Thunk (Array UInt32)

/-- The body of the binding `imp` as `UsageImport.body` gives it, if it gives one: the only read of a body field of a
binding in this file. -/
def bodyOf (imp : UsageImport) : JobM (Option Body) := do
  let some body ← imp.body | return none
  return some {
    own := body.own, provides := body.provides, indirect := body.indirect, specKeys := body.specKeys
    providedIds := body.providedIds, indirectIds := body.indirectIds, kernelLows := body.kernelLows
  }

/-- Whether `a` and `b` hold the same body, their tables forced. -/
def sameBody (a b : Body) : Bool :=
  a.own.toList == b.own.toList && a.provides == b.provides && a.indirect == b.indirect &&
    a.specKeys == b.specKeys && a.providedIds.get == b.providedIds.get &&
    a.indirectIds.get == b.indirectIds.get && a.kernelLows.get == b.kernelLows.get

/-- Whether `xs` and `ys` are both nonempty and different. -/
def differ {α : Type} [BEq α] (xs ys : Array α) : Bool :=
  !xs.isEmpty && !ys.isEmpty && xs != ys

/-- Whether `a` and `b` have distinct nonempty `own`, `provides` arrays, `indirect` and `specKeys`. -/
def distinctBodies (a b : Body) : Bool :=
  differ a.own.toList.toArray b.own.toList.toArray && differ a.provides.1 b.provides.1 &&
    differ a.provides.2 b.provides.2 && differ a.indirect b.indirect && differ a.specKeys b.specKeys

/-- Whether `a` and `b` have the same head, the fields of a binding that are not its body. -/
def sameHead (a b : UsageImport) : Bool :=
  a.moduleDigest == b.moduleDigest && a.closure == b.closure && a.importedClosures == b.importedClosures &&
    a.providesDigest == b.providesDigest

/-- A digest for the fixtures. -/
def dg (a b : Nat) : ModuleUsage.Digest := ⟨a.toUInt64, b.toUInt64⟩

/-- The fields of `A`'s importer (`UsageSidecar.importerJson`'s layout): the same head for every `v`, and a body of
`v`'s own names and digests, with every list nonempty. -/
def importerFields (v : Nat) : List (String × Json) :=
  let n (s : String) (i : Nat) : Name := Name.mkStr2 "A" s!"{s}{v}_{i}"
  let names (ns : Array Name) : Json := .arr (ns.map nameToJson)
  let own := (Array.range 3).map (n "own")
  [("closure", toJson (dg 0 1)),
   ("importedClosures", .arr #[.arr #[nameToJson `B, toJson (dg 0 2)]]),
   ("indirect", names #[n "ind" 0, n "ind" 1]),
   ("moduleDigest", toJson (dg 0 3)),
   ("own", .arr ((Array.range 3).map fun i => .arr #[nameToJson (n "own" i), toJson (dg (v + 1) i)])),
   ("provides", .arr #[names own, names #[n "exp" 0, n "exp" 1]]),
   ("providesDigest", toJson (dg 0 4)),
   ("specKeys", .arr #[.arr #[toJson (dg (v + 1) 9), nameToJson (n "spec" 0)]])]

/-- A valid `.usekey` of `A` (`Module.writeUsekey`'s layout) that records `olean` as the digest of `A`'s `.olean`, with
`importerFields v`. -/
def keyJson (olean : ModuleUsage.Digest) (v : Nat) : Json :=
  Json.mkObj [("version", toJson usekeyVersion), ("usage", toJson (dg 5 v)), ("local", toJson "0000000000000000"),
    ("olean", toJson olean), ("modsys", toJson (dg 6 0)), ("closure", toJson (dg 7 0)), ("extra", .arr #[]),
    ("importer", Json.mkObj (importerFields v))]

/-- A valid module-system `.usage` of `A` as its importers read it (`FromJson UsageImport`), with
`importerFields v`. -/
def usageJson (v : Nat) : Json :=
  Json.mkObj (("version", toJson ModuleUsage.usageVersion) :: importerFields v)

/-- The reference: `fromJson?` of the importer in the record `bytes`, a key's `importer` or a module-system `.usage`. -/
def referenceOf (modsys : Bool) (bytes : ByteArray) : Except String UsageImport := do
  let some text := String.fromUTF8? bytes | throw "not UTF-8"
  let j ← Json.parse text
  let imp ← if modsys then pure j else j.getObjVal? "importer"
  fromJson? imp

/-- Whether the production parse of the record `bytes` (`parseUsageSidecar.parse`) gives a record, and for a key one
that records `olean` as the `.olean`'s digest, so that a read of the record would take it. -/
def parsesAsRecord (modsys : Bool) (olean : ModuleUsage.Digest) (bytes : ByteArray) : Bool :=
  if modsys then
    match parseUsageSidecar.parse UsageImport ModuleUsage.usageVersion bytes with
    | .ok (some _) => true
    | _ => false
  else
    match parseUsageSidecar.parse UsekeySidecar usekeyVersion bytes with
    | .ok (some key) => key.olean == olean
    | _ => false

/-- What happens to the record after the binding. -/
inductive Change
  | replace
  | remove
  | untouched
  deriving BEq

/-- A case of the table: where the record is, what happens to it after the binding, and the binding's kind. -/
structure CaseSpec where
  packed : Bool
  modsys : Bool
  change : Change
  kept : Bool

def CaseSpec.name (c : CaseSpec) : String :=
  let source := if c.packed then "packed" else "standalone"
  let record := if c.modsys then "modsys" else "key"
  let change := match c.change with
    | .replace => "replace"
    | .remove => "remove"
    | .untouched => "untouched"
  let kind := if c.kept then "kept" else "plain"
  s!"{source}_{record}_{change}_{kind}"

/-- Whether the binding of case `c` gives the body it bound after the change: a module-system file's binding keeps its
parse, and a key's binding reads the key again. -/
def CaseSpec.givesBody (c : CaseSpec) : Bool :=
  c.modsys || c.change == .untouched

/-- The 20 cases, in the table's order. -/
def cases : Array CaseSpec := Id.run do
  let mut out := #[]
  for modsys in [false, true] do
    for packed in [false, true] do
      let changes :=
        if modsys then [Change.replace, Change.remove] else [Change.replace, Change.remove, Change.untouched]
      for change in changes do
        for kept in [false, true] do
          out := out.push { packed, modsys, change, kept }
  return out

def logText (log : Lake.Log) : String :=
  "; ".intercalate (log.entries.map (·.toString) |>.toList)

/-- Fails the probe with `msg` unless `ok`. -/
def expect (ok : Bool) (msg : String) : JobM Unit :=
  unless ok do error s!"failed: {msg}"

/-- Fails the probe if it logged anything. -/
def expectNoLog (msg : String) : JobM Unit := do
  let log ← getLog
  unless log.entries.isEmpty do error s!"failed: {msg}: {logText log}"

/--
The case's one action. `ref` and `other` are `fromJson?` of the record and of its replacement; the record's file is
`sidecar` (in its pack if `c.packed`), `first` its bytes, and `mutate` replaces it by `second` or removes it, and
`restore` writes `first` back.
-/
def probe (c : CaseSpec) (sidecar olean : FilePath) (importArts : NameMap ImportArtifacts) (first second : ByteArray)
    (ref other : UsageImport) (mutate restore : IO Unit) : JobM Unit := do
  let some refBody ← bodyOf ref | error "failed: the record's reference has no body"
  let some otherBody ← bodyOf other | error "failed: the replacement's reference has no body"
  expect (distinctBodies refBody otherBody)
    "the record and its replacement do not have distinct nonempty body fields"
  let hashes ← ContentHashes.new
  let some (bound, imp) ← importUsage? hashes importArts `A (kept := c.kept) | error "failed: A was not bound"
  expect (bound == olean) s!"A was bound to {bound}, not to {olean}"
  expectNoLog "the binding logged"
  mutate
  -- the record's file really changed, is gone or holds the first record, and a packed record has no standalone file to
  -- fall back on
  let pack := UsagePack.packOf sidecar
  if c.packed then expect (!(← sidecar.pathExists)) "a packed record has a standalone file beside its pack"
  let now ← UsagePack.readSidecarBytes? sidecar
  match c.change with
  | .replace => expect (now.map (·.data) == some second.data) "the record was not replaced"
  | .remove => expect (now.isNone && !(← sidecar.pathExists) && !(← pack.pathExists)) "the record was not removed"
  | .untouched => expect (now.map (·.data) == some first.data) "the record changed"
  -- the first read of the held binding's body, its tables forced only now
  let body? ← bodyOf imp
  expect (sameHead imp ref) "the binding's head is not the record's"
  if c.givesBody then
    let some body := body? | error "failed: the held binding gives no body"
    expect (sameBody body refBody) "the held binding's body is not the one read before the change"
  else
    expect body?.isNone "the held binding gives a body of a record that changed after the binding"
    -- a read that gave no body kept nothing: with the first record back, the binding reads it again
    restore
    let some body ← bodyOf imp | error "failed: the held binding gives no body of its record put back"
    expect (sameBody body refBody)
      "the held binding's body of its record put back is not the one read before the change"
  expectNoLog "the change or the read of the held body logged"

/-- Runs the case `c` in its own directory under `root` and its own build context of `ws`: `none` if it passes, else
why it fails. -/
def runCase (ws : Workspace) (root : FilePath) (c : CaseSpec) : IO (Option String) := do
  let dir := root / c.name
  IO.FS.createDirAll dir
  -- `A`'s `.olean`, unchanged throughout; a key records `fileDigest` of it, the digest a read compares
  let olean := dir / "A.olean"
  let oleanBytes := s!"the .olean of A in {c.name}".toUTF8
  IO.FS.writeBinFile olean oleanBytes
  let oleanDigest := fileDigestOfBytes oleanBytes
  unless (← fileDigest olean) == oleanDigest do return some "fileDigestOfBytes is not the .olean's file digest"
  let record (v : Nat) : ByteArray := (if c.modsys then usageJson v else keyJson oleanDigest v).compress.toUTF8
  let first := record 0
  let second := record 1
  unless parsesAsRecord c.modsys oleanDigest first && parsesAsRecord c.modsys oleanDigest second do
    return some "a fixture record is not one that a read of A would take"
  let sidecar := dir / (if c.modsys then "A.usage" else "A.usekey")
  let pack := UsagePack.packOf sidecar
  let put (bytes : ByteArray) : IO Unit :=
    if c.packed then
      if c.modsys then UsagePack.write pack none (some bytes) none else UsagePack.write pack (some bytes) none none
    else do
      let tmp := dir / "A.replacement"
      IO.FS.writeBinFile tmp bytes
      IO.FS.rename tmp sidecar
  put first
  -- a module-system file's artifacts name its `.olean.server`, which selects the `.usage` reader
  let mut arts := #[olean]
  if c.modsys then
    let server := dir / "A.olean.server"
    IO.FS.writeFile server "the .olean.server of A\n"
    arts := arts.push server
  let importArts : NameMap ImportArtifacts := ({} : NameMap ImportArtifacts).insert `A (.ofArrays #[arts])
  let some bytes ← UsagePack.readSidecarBytes? sidecar | return some "the record does not read back"
  let .ok ref := referenceOf c.modsys bytes | return some "the record has no importer"
  let .ok other := referenceOf c.modsys second | return some "the replacement has no importer"
  let mutate : IO Unit := match c.change with
    | .replace => put second
    | .remove => IO.FS.removeFile (if c.packed then pack else sidecar)
    | .untouched => pure ()
  let ctx ← mkBuildContext ws {} (← mkJobQueue)
  let action := probe c sidecar olean importArts first second ref other mutate (put first)
  let run : BaseIO (Lake.EResult Lake.Log.Pos JobState Unit) := action.run.run'.run ctx |>.run {}
  match ← run with
  | .ok _ s => return if s.log.entries.isEmpty then none else some (logText s.log)
  | .error _ s => return some (logText s.log)

/-- A minimal workspace in `dir`, loaded as Lake loads a workspace's root (`loadWorkspaceRoot`), outside service mode,
where no promotion rewrites a record. -/
def loadProbeWorkspace (dir : FilePath) : IO Workspace := do
  IO.FS.createDirAll dir
  IO.FS.writeFile (dir / "lakefile.toml") "name = \"probe\"\n"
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
  let root := (← IO.currentDir) / "samebinding"
  let ws ← loadProbeWorkspace (root / "ws")
  let mut failed := 0
  for c in cases do
    match ← runCase ws root c with
    | none => IO.println s!"samebinding: case {c.name}: the held binding gives the body of the record it bound or none"
    | some why =>
      IO.eprintln s!"failed: case {c.name}: {why}"
      failed := failed + 1
  unless failed == 0 do return 1
  IO.println "ok"
  return 0
