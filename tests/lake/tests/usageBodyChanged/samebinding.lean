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
A check's binding of an importee (`importUsage?`) gives the body of the record it was bound to, whatever happens to that
record's file after the binding (LINUX-2683, row F, form F1: a binding may keep its body as the record's bytes until a
check reads it). In each of 16 cases (the record is a standalone `.usekey`, a `.usekey` in a `.usepack`, a
module-system `.usage`, or a module-system `.usage` in a `.usepack`; it is replaced by a valid record of other body
values, or removed; the binding is made with `kept` or without), one `JobM` action in a production build context binds
`A` once, replaces or removes the record with synchronous IO, checks that the file really changed, and only then reads
the held binding's body (`bodyOf`, the one read of a body field in this file), which must be the reference:
`fromJson?` of the record's bytes read before the change. Nothing may be logged: removing the record gives no error and
no read warning.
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

/-- The body of the binding `imp`, the only read of a body field of a binding in this file: before F1 the fields of
`imp` itself; F1's commit makes this read `UsageImport.body`. -/
def bodyOf (imp : UsageImport) : JobM Body :=
  return {
    own := imp.own, provides := imp.provides, indirect := imp.indirect, specKeys := imp.specKeys
    providedIds := imp.providedIds, indirectIds := imp.indirectIds, kernelLows := imp.kernelLows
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

/-- A case of the table: where the record is, what happens to it after the binding, and the binding's kind. -/
structure CaseSpec where
  packed : Bool
  modsys : Bool
  replace : Bool
  kept : Bool

def CaseSpec.name (c : CaseSpec) : String :=
  let source := if c.packed then "packed" else "standalone"
  let record := if c.modsys then "modsys" else "key"
  let change := if c.replace then "replace" else "remove"
  let kind := if c.kept then "kept" else "plain"
  s!"{source}_{record}_{change}_{kind}"

/-- The 16 cases, in the table's order. -/
def cases : Array CaseSpec := Id.run do
  let mut out := #[]
  for modsys in [false, true] do
    for packed in [false, true] do
      for replace in [true, false] do
        for kept in [false, true] do
          out := out.push { packed, modsys, replace, kept }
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
`sidecar` (in its pack if `c.packed`), and `mutate` replaces it by `second` or removes it.
-/
def probe (c : CaseSpec) (sidecar olean : FilePath) (importArts : NameMap ImportArtifacts) (second : ByteArray)
    (ref other : UsageImport) (mutate : IO Unit) : JobM Unit := do
  let refBody ← bodyOf ref
  expect (distinctBodies refBody (← bodyOf other))
    "the record and its replacement do not have distinct nonempty body fields"
  let hashes ← ContentHashes.new
  let some (bound, imp) ← importUsage? hashes importArts `A (kept := c.kept) | error "failed: A was not bound"
  expect (bound == olean) s!"A was bound to {bound}, not to {olean}"
  expectNoLog "the binding logged"
  mutate
  -- the record's file really changed or is gone, and a packed record has no standalone file to fall back on
  let pack := UsagePack.packOf sidecar
  if c.packed then expect (!(← sidecar.pathExists)) "a packed record has a standalone file beside its pack"
  let now ← UsagePack.readSidecarBytes? sidecar
  if c.replace then
    expect (now.map (·.data) == some second.data) "the record was not replaced"
  else
    expect (now.isNone && !(← sidecar.pathExists) && !(← pack.pathExists)) "the record was not removed"
  -- the first read of the held binding's body, its tables forced only now
  let body ← bodyOf imp
  expect (sameHead imp ref) "the binding's head is not the record's"
  expect (sameBody body refBody) "the held binding's body is not the one read before the change"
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
  if c.packed then
    if c.modsys then UsagePack.write pack none (some first) none else UsagePack.write pack (some first) none none
  else
    IO.FS.writeBinFile sidecar first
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
  let mutate : IO Unit :=
    if c.replace then
      if c.packed then
        if c.modsys then UsagePack.write pack none (some second) none else UsagePack.write pack (some second) none none
      else do
        let tmp := dir / "A.replacement"
        IO.FS.writeBinFile tmp second
        IO.FS.rename tmp sidecar
    else
      IO.FS.removeFile (if c.packed then pack else sidecar)
  let ctx ← mkBuildContext ws {} (← mkJobQueue)
  let action := probe c sidecar olean importArts second ref other mutate
  let run : BaseIO (Lake.EResult Lake.Log.Pos JobState Unit) := action.run.run'.run ctx |>.run {}
  match ← run with
  | .ok _ s => return if s.log.entries.isEmpty then none else some (logText s.log)
  | .error _ s => return some (logText s.log)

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
  let root := (← IO.currentDir) / "samebinding"
  let ws ← loadProbeWorkspace (root / "ws")
  let mut failed := 0
  for c in cases do
    match ← runCase ws root c with
    | none => IO.println s!"samebinding: case {c.name}: the held binding gives the body read before the change"
    | some why =>
      IO.eprintln s!"failed: case {c.name}: {why}"
      failed := failed + 1
  unless failed == 0 do return 1
  IO.println "ok"
  return 0
