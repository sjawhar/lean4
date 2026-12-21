module
import all Lake.Build.UsageCutoff
import all Lake.Build.UsageDecide
import Lean.Util.ModuleUsage.Basic
/-!
`FromJson UsageImport`, which keeps each distinct name and prefix of a parse once (`Lake.intern`), gives what a decoder
that does not share names gives (`refImport`): on the private importer view of every `.usekey` named on the command
line (the first part of the views record `X.usekeyviews` beside `X.usekey`, of the size the key's `views` gives,
`doc/dev/usekey.md`), and on generated importers whose names share prefixes and have number components; and on each of
those with one field or two fields removed, the same error. In what it gives, equal names, and equal prefixes of names,
are one object.
-/
open Lean Lake ModuleUsage

/-- The fields of `FromJson UsageImport`, read in its order, with a name object per component of each name. -/
def refImport (j : Json) : Except String UsageImport := do
  let own ← j.getObjValAs? (Array (SidecarName × Digest)) "own"
  let specKeys ← j.getObjValAs? (Array (Digest × SidecarName)) "specKeys"
  let provides ← providesOfJson (← j.getObjVal? "provides")
  let extDecls ← twoNameDigestRows (← j.getObjVal? "extDecls")
  let extInsts ← nameDigestRows (← j.getObjVal? "extInsts")
  let extMods ← nameDigestRows (← j.getObjVal? "extMods")
  let extScopes ← twoNameDigestRows (← j.getObjVal? "extScopes")
  let extTrees ← treeExportsOfJson (← j.getObjVal? "extTrees")
  let ownTheorems ← nameDigestRows (← j.getObjVal? "ownTheorems")
  let headerDigest ← j.getObjValAs? Digest "headerDigest"
  let indirect ← namesOfJson (← j.getObjVal? "indirect")
  return {
    extDecls, extInsts, extMods, extScopes, extTrees, ownTheorems, headerDigest
    moduleDigest := ← j.getObjValAs? Digest "moduleDigest"
    closure := ← j.getObjValAs? Digest "closure"
    importedClosures := (← j.getObjValAs? (Array (SidecarName × Digest)) "importedClosures").map
      fun (n, d) => (n.name, d)
    own := own.foldl (init := {}) fun m (n, d) => m.insert n.name d
    providesDigest := ← j.getObjValAs? Digest "providesDigest"
    sealedReads := ← namesOfJson (← j.getObjVal? "sealedReads")
    sealedReadsComplete := ← j.getObjValAs? Bool "sealedReadsComplete"
    imports := ← j.getObjValAs? Digest "imports"
    table := ← j.getObjValAs? Digest "table"
    provides
    indirect
    providedIds := .mk fun _ => providedIds provides
    indirectIds := .mk fun _ => indirect.map resolvedId
    kernelLows := .mk fun _ => provides.1.map (·.hash.toUInt32)
    specKeys := specKeys.map fun (d, n) => (d, n.name)
  }

def sameImport (a b : UsageImport) : Bool :=
  a.moduleDigest == b.moduleDigest && a.closure == b.closure && a.importedClosures == b.importedClosures &&
    a.own.toList == b.own.toList && a.providesDigest == b.providesDigest && a.provides == b.provides &&
    a.indirect == b.indirect && a.specKeys == b.specKeys && a.toOwnReadDigests == b.toOwnReadDigests &&
    a.sealedReads == b.sealedReads && a.sealedReadsComplete == b.sealedReadsComplete &&
    a.imports == b.imports && a.table == b.table

def sameResult : Except String UsageImport → Except String UsageImport → Bool
  | .ok a, .ok b => sameImport a b
  | .error e, .error f => e == f
  | _, _ => false

/-- Every name of `u`, and each of its prefixes. -/
def allNames (u : UsageImport) : Array Name := Id.run do
  let top := u.provides.1 ++ u.provides.2 ++ (u.own.toList.map (·.1)).toArray ++ u.indirect ++
    u.specKeys.map (·.2) ++ u.importedClosures.map (·.1) ++
    u.extDecls.flatMap (fun (e, n, _) => #[e, n]) ++ u.extInsts.map (·.1) ++
    u.extMods.map (·.1) ++ u.extScopes.flatMap (fun (e, n, _) => #[e, n]) ++ u.ownTheorems.map (·.1) ++
    u.extTrees.map (·.ext)
  let mut out := #[]
  for n in top do
    let mut m := n
    while !m.isAnonymous do
      out := out.push m
      m := m.getPrefix
  return out

unsafe def sharedUnsafe (ns : Array Name) : Bool := Id.run do
  let mut seen : Std.HashMap Name USize := {}
  for n in ns do
    match seen[n]? with
    | some a => if a != ptrAddrUnsafe n then return false
    | none => seen := seen.insert n (ptrAddrUnsafe n)
  return true

/-- Whether every two equal names of `ns` are one object. -/
@[implemented_by sharedUnsafe] opaque shared (ns : Array Name) : Bool

/-- A linear congruential generator, so that the cases are the same on every run. -/
def next (s : UInt64) : UInt64 := s * 6364136223846793005 + 1442695040888963407

structure Gen where
  s : UInt64

def Gen.nat (g : Gen) (n : Nat) : Nat × Gen :=
  let s := next g.s
  ((s >>> 33).toNat % n, ⟨s⟩)

def Gen.digest (g : Gen) : Digest × Gen :=
  let a := next g.s
  let b := next a
  (⟨a, b⟩, ⟨b⟩)

/-- A name of two to six components from a few prefixes, so that names share prefixes: strings with ASCII, non-ASCII
and `«»`, and numbers. -/
def Gen.name (g : Gen) : Name × Gen := Id.run do
  let (k, g) := g.nat 5
  let mut g := g
  let mut n := Name.anonymous
  for i in [0:k + 2] do
    let (c, g') := g.nat 7
    g := g'
    n := match c with
      | 0 => .mkNum n (i * 10)
      | 1 => .mkStr n s!"«a{i}»"
      | 2 => .mkStr n s!"Lin_{i % 2}ü"
      | 3 => .mkStr n "_private"
      | 4 => .mkStr n s!"mm{i}"
      | _ => .mkStr n s!"M{c}"
  return (n, g)

def Gen.names (g : Gen) (k : Nat) : Array Name × Gen := Id.run do
  let mut g := g
  let mut ns := #[]
  for _ in [0:k] do
    let (n, g') := g.name
    ns := ns.push n
    g := g'
  return (ns, g)

def names (ns : Array Name) : Json := .arr (ns.map nameToJson)

/-- The fields of an importer (`UsageSidecar.importerJson`'s layout) with every list filled. -/
def genFields (seed : Nat) : List (String × Json) := Id.run do
  let g : Gen := ⟨seed.toUInt64 + 1⟩
  let (own, g) := g.names 40
  let (other, g) := g.names 20
  let (mods, g) := g.names 6
  let mut g := g
  let mut ownJ := #[]
  for n in own do
    let (d, g') := g.digest
    g := g'
    ownJ := ownJ.push (Json.arr #[nameToJson n, toJson d])
  let (d1, g1) := g.digest
  let (d2, g2) := g1.digest
  let (d3, g3) := g2.digest
  let (d4, _) := g3.digest
  return [
    ("closure", toJson d1),
    ("extDecls", .arr (own.map fun n => .arr #[nameToJson n, nameToJson n, toJson d1])),
    ("extInsts", .arr (other.map fun n => .arr #[nameToJson n, toJson d2])),
    ("extMods", .arr (mods.map fun n => .arr #[nameToJson n, toJson d3])),
    ("extScopes", .arr (other.map fun n => .arr #[nameToJson n, nameToJson n, toJson d4])),
    ("extTrees", .arr (mods.map fun n => .arr #[nameToJson n, toJson (0 : Nat),
      .arr #[({ bucket := d1.hi, path := #[d1.hi, treeStar], names := #[d2.lo], digest := d3 } : TreeEntry).toJson]])),
    ("headerDigest", toJson d4),
    ("importedClosures", .arr (mods.map fun m => .arr #[nameToJson m, toJson d2])),
    ("imports", toJson d1),
    ("indirect", names (other.extract 0 10)),
    ("moduleDigest", toJson d3),
    ("own", .arr ownJ),
    ("ownTheorems", .arr (other.map fun n => .arr #[nameToJson n, toJson d2])),
    ("provides", .arr #[names (own.extract 0 30 ++ other.extract 10 12), names (own.extract 30 40)]),
    ("providesDigest", toJson d4),
    ("sealedReads", names (other.extract 0 2)),
    ("sealedReadsComplete", toJson (seed % 2 == 0)),
    ("specKeys", .arr ((other.extract 12 20).map fun n => .arr #[toJson d1, nameToJson n])),
    ("table", toJson d2)]

/-- `fields` as an object, and as objects that each lack one or two of them. -/
def withEachRemoved (fields : List (String × Json)) : Array Json := Id.run do
  let mut out := #[Json.mkObj fields]
  for (k, _) in fields do
    out := out.push (Json.mkObj (fields.filter (·.1 != k)))
    for (k', _) in fields do
      if k < k' then
        out := out.push (Json.mkObj (fields.filter fun (f, _) => f != k && f != k'))
  return out

def fieldsOf (j : Json) : List (String × Json) :=
  match j with
  | .obj kvs => kvs.toList
  | _ => []

public def main (args : List String) : IO UInt32 := do
  let mut objects : Array (String × List (String × Json)) := #[]
  for f in args do
    let .ok j := Json.parse (← IO.FS.readFile f) | IO.eprintln s!"failed: {f} is not JSON"; return 1
    let .ok (ref : ViewsRef) := j.getObjValAs? ViewsRef "views" | IO.eprintln s!"failed: {f} names no views"; return 1
    let bytes ← IO.FS.readBinFile (System.FilePath.mk f |>.withExtension "usekeyviews")
    unless bytes.size == ref.importer + ref.importerE?.getD 0 do
      IO.eprintln s!"failed: the views of {f} do not have the sizes it gives"
      return 1
    -- the private view, which the record holds first (a `module` file's exported view follows it)
    let some text := String.fromUTF8? (bytes.extract 0 ref.importer)
      | IO.eprintln s!"failed: the view of {f} is not UTF-8"; return 1
    let .ok imp := Json.parse text | IO.eprintln s!"failed: the view of {f} is not JSON"; return 1
    objects := objects.push (f, fieldsOf imp)
  if objects.isEmpty then
    IO.eprintln "failed: no .usekey given"
    return 1
  for seed in [0:40] do
    objects := objects.push (s!"generated {seed}", genFields seed)
  let mut cases := 0
  let mut sharedNames := 0
  for (what, fields) in objects do
    match fromJson? (α := UsageImport) (Json.mkObj fields) with
    | .ok u =>
      let ns := allNames u
      unless shared ns do
        IO.eprintln s!"failed: equal names of {what} are not one object"
        return 1
      sharedNames := sharedNames + ns.size
    | .error e =>
      IO.eprintln s!"failed: no importer read from {what}: {e}"
      return 1
    for v in withEachRemoved fields do
      cases := cases + 1
      unless sameResult (fromJson? v) (refImport v) do
        IO.eprintln s!"failed: the decoders differ on an object made from {what} (case {cases})"
        return 1
  unless cases > 300 && sharedNames > 1000 do
    IO.eprintln s!"failed: only {cases} cases and {sharedNames} names"
    return 1
  -- An importer view built without the compile's readers past the seal (as a `module` file's `exported` object, which
  -- does not repeat them) names none and is incomplete, so an importer that takes it does not keep; the controls: the
  -- same view with a complete record that names no reader keeps, and one that names a reader does not.
  let bare : ImporterView := {
    toOwnReadDigests := default, moduleDigest := default, closure := default, imports := default, own := {}
    providesDigest := default, provides := (#[], #[]), indirect := #[], specKeys := #[], table := default }
  let reason (v : ImporterView) : Except String (Option String) :=
    return UsageDecide.sealedReadsReason? (some (← fromJson? (α := UsageImport) (v.importerJson {})))
  let sealChecks := [
    (reason bare matches .ok (some _), "an importer view built without its seal fields does not keep its importers"),
    (reason {bare with sealedReadsComplete := true} matches .ok none,
      "an importer view with a complete record that names no reader keeps"),
    (reason {bare with sealedReads := #[`r], sealedReadsComplete := true} matches .ok (some _),
      "an importer view whose record names a reader does not keep")]
  for (ok, what) in sealChecks do
    unless ok do
      IO.eprintln s!"failed: {what}"
      return 1
  IO.println "ok"
  return 0
