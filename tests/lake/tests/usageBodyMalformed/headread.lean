module
import all Lake.Build.UsageCutoff
import Lean.Util.ModuleUsage.Basic
/-!
The first read of an importee's record (`FromJson UsageImport`) accepts and rejects the same importers as a decoder
that reads the same fields in the same order (`refHead`), and gives the same head of a binding (`moduleDigest`,
`closure`, `importedClosures`, `providesDigest`) or the same error: on the `importer` of every `.usekey`
named on the command line, and on generated importers; on each of those with one field or two fields removed (the
rejection cases of `usageCutoffFacts/usekeyintern.lean`, which compares whole importers), and with one field of the
wrong type. An `own` that is a string is rejected with the error that the build's read warns of.
-/
open Lean Lake ModuleUsage

/-- The fields of a binding that are not its body. -/
structure Head where
  moduleDigest : Digest
  closure : Digest
  importedClosures : Array (Name × Digest)
  providesDigest : Digest
  deriving BEq

def headOf (u : UsageImport) : Head :=
  { moduleDigest := u.moduleDigest, closure := u.closure, importedClosures := u.importedClosures,
    providesDigest := u.providesDigest }

/-- The fields of `FromJson UsageImport`, read in its order, of which it keeps the head. -/
def refHead (j : Json) : Except String Head := do
  discard <| j.getObjValAs? (Array (SidecarName × Digest)) "own"
  discard <| j.getObjValAs? (Array (Digest × SidecarName)) "specKeys"
  discard <| providesOfJson (← j.getObjVal? "provides")
  discard <| namesOfJson (← j.getObjVal? "indirect")
  return {
    moduleDigest := ← j.getObjValAs? Digest "moduleDigest"
    closure := ← j.getObjValAs? Digest "closure"
    importedClosures := (← j.getObjValAs? (Array (SidecarName × Digest)) "importedClosures").map
      fun (n, d) => (n.name, d)
    providesDigest := ← j.getObjValAs? Digest "providesDigest"
  }

def sameResult : Except String UsageImport → Except String Head → Bool
  | .ok a, .ok b => headOf a == b
  | .error e, .error f => e == f
  | _, _ => false

/-- A digest for the generated importers. -/
def dg (a b : Nat) : Digest := ⟨a.toUInt64, b.toUInt64⟩

/-- A generated importer (`UsageSidecar.importerJson`'s layout) with every list filled: names of shared prefixes, with
string and number components. -/
def genFields (seed : Nat) : List (String × Json) :=
  let n (s : String) (i : Nat) : Name :=
    if i % 3 == 0 then .mkNum (Name.mkStr2 s!"G{seed % 4}" s) i else Name.mkStr3 s!"G{seed % 4}" s s!"x{i}ü"
  let names (ns : Array Name) : Json := .arr (ns.map nameToJson)
  let k := seed % 7 + 3
  let own := (Array.range k).map (n "own")
  [("closure", toJson (dg 1 seed)),
   ("importedClosures", .arr ((Array.range (seed % 4)).map fun i => .arr #[nameToJson (n "imp" i), toJson (dg 2 i)])),
   ("indirect", names ((Array.range k).map (n "ind"))),
   ("moduleDigest", toJson (dg 3 seed)),
   ("own", .arr ((Array.range k).map fun i => .arr #[nameToJson (n "own" i), toJson (dg (seed + 6) i)])),
   ("provides", .arr #[names own, names ((Array.range k).map (n "exp"))]),
   ("providesDigest", toJson (dg 4 seed)),
   ("specKeys", .arr ((Array.range k).map fun i => .arr #[toJson (dg 5 i), nameToJson (n "spec" i)]))]

/-- `fields` as an object, and as objects that each lack one or two of them. -/
def withEachRemoved (fields : List (String × Json)) : Array Json := Id.run do
  let mut out := #[Json.mkObj fields]
  for (k, _) in fields do
    out := out.push (Json.mkObj (fields.filter (·.1 != k)))
    for (k', _) in fields do
      if k < k' then
        out := out.push (Json.mkObj (fields.filter fun (f, _) => f != k && f != k'))
  return out

/-- `fields` as objects that each have one of them replaced by a value of the wrong type. -/
def withEachWrong (fields : List (String × Json)) : Array Json := Id.run do
  let mut out := #[]
  for (k, _) in fields do
    for wrong in [Json.str "wrong", Json.num 7] do
      out := out.push (Json.mkObj (fields.map fun (f, v) => if f == k then (f, wrong) else (f, v)))
  return out

def fieldsOf (j : Json) : List (String × Json) :=
  match j with
  | .obj kvs => kvs.toList
  | _ => []

public def main (args : List String) : IO UInt32 := do
  let mut objects : Array (String × List (String × Json)) := #[]
  for f in args do
    let .ok j := Json.parse (← IO.FS.readFile f) | IO.eprintln s!"failed: {f} is not JSON"; return 1
    let .ok imp := j.getObjVal? "importer" | IO.eprintln s!"failed: {f} has no importer"; return 1
    objects := objects.push (f, fieldsOf imp)
  if objects.size < 2 then
    IO.eprintln "failed: fewer than two .usekey given"
    return 1
  for seed in [0:20] do
    objects := objects.push (s!"generated {seed}", genFields seed)
  let mut cases := 0
  let mut accepted := 0
  for (what, fields) in objects do
    for v in withEachRemoved fields ++ withEachWrong fields do
      cases := cases + 1
      let read := fromJson? (α := UsageImport) v
      unless sameResult read (refHead v) do
        IO.eprintln s!"failed: the decoders differ on an object made from {what} (case {cases})"
        return 1
      if read matches .ok _ then accepted := accepted + 1
  -- the error that the build's read of a key whose `own` is a string logs
  let wrongOwn := (genFields 0).map fun (f, v) => if f == "own" then (f, Json.str "wrong") else (f, v)
  match fromJson? (α := UsageImport) (Json.mkObj wrongOwn) with
  | .error "expected JSON array, got '\"wrong\"'" => pure ()
  | .error e =>
    IO.eprintln s!"failed: an own that is a string gives the error {e}"
    return 1
  | .ok _ =>
    IO.eprintln "failed: an own that is a string is accepted"
    return 1
  unless cases > 1000 && accepted > 20 && cases - accepted > 900 do
    IO.eprintln s!"failed: only {cases} cases, of which {accepted} accepted"
    return 1
  IO.println s!"headread: {cases} objects, {accepted} accepted, the rest rejected with the same error"
  IO.println "ok"
  return 0
