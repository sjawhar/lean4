module
import all Lake.Build.UsageCutoff
import Lean.Util.ModuleUsage.Basic
/-!
`UsageSidecar.parse?`, which reads a `.usage` in the layout `Lean.ModuleUsage.writeUsage` writes without the JSON tree,
gives what `Json.parse` and `FromJson UsageSidecar` give (`parseUsageSidecar.parse`): on the `.usage` files named on the
command line, each of which the layout reader must take; on generated texts in that layout with every field filled; and
on each of those changed: a byte altered, cut short, a space inserted, an escape, a control character, another format
version, and a number with a leading zero. Both readers also take a generated text at the previous format version
(15) as absent.
-/
open Lean Lake ModuleUsage

def sameView (a b : ImporterView) : Bool :=
  a.toOwnReadDigests == b.toOwnReadDigests && a.moduleDigest == b.moduleDigest && a.closure == b.closure &&
    a.imports == b.imports && a.own.toList == b.own.toList && a.providesDigest == b.providesDigest &&
    a.provides == b.provides && a.indirect == b.indirect && a.specKeys == b.specKeys && a.table == b.table &&
    a.sealedReads == b.sealedReads && a.sealedReadsComplete == b.sealedReadsComplete

def flatTuple (r : FlatRow) :=
  (r.module, r.isExported, r.importAll, r.hasData, r.irPhases, r.hasIR, r.imports?, r.table?)

def sameUsage (a b : UsageSidecar) : Bool :=
  a.noskip == b.noskip && a.recorderHeapFailure == b.recorderHeapFailure && a.moduleDigest == b.moduleDigest &&
    a.closure == b.closure && a.digested == b.digested &&
    a.closureParts == b.closureParts && a.importedClosureParts.toList == b.importedClosureParts.toList &&
    a.importedClosures.toList == b.importedClosures.toList && a.importedDigests.toList == b.importedDigests.toList &&
    a.own.toList == b.own.toList && a.used == b.used && a.extra == b.extra && a.resolvedDigest == b.resolvedDigest &&
    a.ownParts.toList == b.ownParts.toList && a.usedParts == b.usedParts && a.usedBodyReads == b.usedBodyReads &&
    a.usedBodyRecorders == b.usedBodyRecorders &&
    a.resolvedAll == b.resolvedAll && a.providesDigest == b.providesDigest && a.provides == b.provides &&
    a.indirect == b.indirect && a.librarySimprocs == b.librarySimprocs && a.specKeys == b.specKeys &&
    a.specLookups == b.specLookups &&
    a.toOwnReadDigests == b.toOwnReadDigests && a.found == b.found && a.foundAll == b.foundAll &&
    a.readDecls == b.readDecls && a.readModules == b.readModules && a.readScopes == b.readScopes &&
    a.readStates == b.readStates && a.readInstances == b.readInstances && a.readHeaders == b.readHeaders &&
    a.sealedReads == b.sealedReads && a.sealedReadsComplete == b.sealedReadsComplete &&
    a.imports == b.imports && a.table == b.table && a.closureFlat.map flatTuple == b.closureFlat.map flatTuple &&
    a.usedE == b.usedE && a.foundE == b.foundE && a.readDeclsE == b.readDeclsE &&
    a.readModulesE == b.readModulesE && a.readHeadersE == b.readHeadersE && a.digestedE == b.digestedE &&
    (match a.exported?, b.exported? with
      | some x, some y => sameView x y
      | none, none => true
      | _, _ => false) &&
    a.readTrees == b.readTrees && a.treeQueries == b.treeQueries && a.uncovered == b.uncovered &&
    a.treeWhole.map (fun (n, c) => (n, c.name)) == b.treeWhole.map (fun (n, c) => (n, c.name)) &&
    a.extraUses == b.extraUses && a.wholeConstructs == b.wholeConstructs

def sameResult : Except String (Option UsageSidecar) → Except String (Option UsageSidecar) → Bool
  | .ok (some a), .ok (some b) => sameUsage a b
  | .ok none, .ok none => true
  | .error e, .error f => e == f
  | _, _ => false

def slow (b : ByteArray) : Except String (Option UsageSidecar) :=
  parseUsageSidecar.parse UsageSidecar usageVersion b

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

/-- A name of one to three components: strings with ASCII, non-ASCII and `»`, numbers, and, if `odd`, a component that
needs an escape. -/
def Gen.name (g : Gen) (odd : Bool) : Name × Gen := Id.run do
  let (k, g) := g.nat 3
  let mut g := g
  let mut n := Name.anonymous
  for i in [0:k + 1] do
    let (c, g') := g.nat 6
    g := g'
    n := match c with
      | 0 => .mkNum n (i * 1000 + c)
      | 1 => .mkStr n s!"«a{i}»"
      | 2 => .mkStr n s!"Lin_{i}ü"
      | 3 => .mkNum n 0
      | _ => .mkStr n s!"M{c}x{i}"
  if odd then n := .mkStr n "q\"uote"
  return (n, g)

def Gen.names (g : Gen) (k : Nat) (odd : Bool := false) : Array Name × Gen := Id.run do
  let mut g := g
  let mut out := #[]
  for i in [0:k] do
    let (n, g') := g.name (odd && i == k / 2)
    g := g'
    out := out.push n
  return (out, g)

def Gen.pairs (g : Gen) (k : Nat) : Array (Name × Digest) × Gen := Id.run do
  let (ns, g) := g.names k
  let mut g := g
  let mut out := #[]
  for n in ns do
    let (d, g') := g.digest
    g := g'
    out := out.push (n, d)
  return (out, g)

/-- A text in the layout `writeUsage` writes, every list with one to four elements (with a component that needs an
escape if `odd`), at format version `version`; with a `module` file's exported view for an even seed. -/
def layout (seed : UInt64) (odd : Bool) (version : Nat) : ByteArray := Id.run do
  let g : Gen := ⟨seed⟩
  let (closure, g) := g.digest
  let (digested, g) := g.pairs 3
  let (extra, g) := g.names 2
  let (ic, g) := g.pairs 2
  let (id, g) := g.pairs 4
  let (indirect, g) := g.names 1 odd
  let (md, g) := g.digest
  let (own, g) := g.pairs 3
  let (k, g) := g.names 2
  let (c, g) := g.names 3
  let (pd, g) := g.digest
  let (rd, g) := g.digest
  let (sk, g) := g.pairs 2
  let (sl, g) := g.pairs 2
  let (um, g) := g.names 2
  let (uc, g) := g.pairs 3
  let (w1, g) := g.digest
  let (w2, _) := g.digest
  let entry : TreeEntry := { bucket := w1.hi, path := #[w1.hi, treeStar, w1.lo], names := #[w2.hi], digest := w2 }
  let trees : Array TreeExport := own.map fun (n, _) => { ext := n, kind := .strict, entries := #[entry, entry] }
  -- one trie's queries; the fields of a structure instance that spans lines start in one column
  let querySet (n : Name) : TreeQuerySet :=
    { ext := n, trie := 1
      «strict» := #[#[w1.hi, treeUnknown, w1.lo], #[w1.hi, treeTruncated]], unify := #[#[treeStar]]
      buckets := #[w2.lo] }
  let queries : TreeQueries := { trees := own.map (querySet ·.1), names := #[w2.hi, w2.lo], symbols := #[w1.lo] }
  let reads : Array TreeRead := own.map fun (n, d) =>
    { ext := n, kind := .strict, trie := 1, whole := d, selection := d, fixed := #[d.hi, d.lo] }
  let uncovered : Array TreeUncovered := own.map fun (n, _) => { rule := "simp", module := n, ext := n, trie := 0 }
  let treeWhole : Array (Name × WholeCause) :=
    own.zipIdx.map fun ((n, _), i) => (n, (WholeCause.all[i % WholeCause.all.size]?).getD .publicGetter)
  let pair (acc : String) (nd : Name × Digest) : String :=
    (digestJsonInto ((nameJsonInto (acc.push '[') nd.1).push ',') nd.2).push ']'
  let two (acc : String) (row : Name × Digest) : String :=
    let (n, d) := row
    let acc := (nameJsonInto ((nameJsonInto (acc.push '[') n).push ',') n).push ','
    (digestJsonInto acc d).push ']'
  let three (acc : String) (row : Name × Digest) : String :=
    let (n, d) := row
    let acc := (nameJsonInto ((nameJsonInto (acc.push '[') n).push ',') n).push ','
    (digestJsonInto ((nameJsonInto acc n).push ',') d).push ']'
  -- a compiler-table record, one of its answers absent
  let table (acc : String) : String :=
    let acc := digestJsonInto (acc ++ "{\"digest\":") pd
    (arrayJsonInto (acc ++ ",\"digests\":") (own.zipIdx) fun acc ((n, d), i) =>
      let acc := (nameJsonInto (acc.push '[') n).push ','
      (if i == 1 then acc ++ "null" else digestJsonInto acc d).push ']').push '}'
  let flat (acc : String) (row : (Name × Digest) × Nat) : String :=
    let ((n, d), i) := row
    let acc := nameJsonInto (acc.push '[') n ++ s!",{i % 2 == 0},{i == 1},true,{i % 3},{i != 2},"
    let acc := (if i == 2 then acc ++ "null" else digestJsonInto acc d).push ','
    (if i == 1 then acc ++ "null" else digestJsonInto acc rd).push ']'
  let mut out := digestJsonInto "{\"closure\":" closure
  out := arrayJsonInto (out ++ ",\"closureFlat\":") digested.zipIdx flat
  out := (arrayJsonInto ((digestJsonInto (out ++ ",\"closureParts\":[") md).push ',') #[closure, md]
    digestJsonInto).push ']'
  out := arrayJsonInto (out ++ ",\"digested\":") digested pair
  out := arrayJsonInto (out ++ ",\"digestedE\":") digested pair
  if seed % 2 == 0 then
    out := digestJsonInto (out ++ ",\"exported\":{\"closure\":") closure
    out := arrayJsonInto (out ++ ",\"extDecls\":") own two
    out := arrayJsonInto (out ++ ",\"extInsts\":") sk pair
    out := arrayJsonInto (out ++ ",\"extMods\":") ic pair
    out := arrayJsonInto (out ++ ",\"extScopes\":") id two
    out := arrayJsonInto (out ++ ",\"extTrees\":") trees treeExportJsonInto
    out := digestJsonInto (out ++ ",\"headerDigest\":") md
    out := out ++ ",\"importedClosures\":[]"
    out := digestJsonInto (out ++ ",\"imports\":") rd
    out := arrayJsonInto (out ++ ",\"indirect\":") indirect nameJsonInto
    out := digestJsonInto (out ++ ",\"moduleDigest\":") md
    out := arrayJsonInto (out ++ ",\"own\":") own pair
    out := arrayJsonInto (out ++ ",\"ownTheorems\":") sk pair
    out := arrayJsonInto ((arrayJsonInto (out ++ ",\"provides\":[") k nameJsonInto).push ',') c nameJsonInto |>.push ']'
    out := digestJsonInto (out ++ ",\"providesDigest\":") pd
    out := arrayJsonInto (out ++ ",\"specKeys\":") sk fun acc (n, d) =>
      (nameJsonInto ((digestJsonInto (acc.push '[') d).push ',') n).push ']'
    out := (table (out ++ ",\"table\":")).push '}'
  out := arrayJsonInto (out ++ ",\"extDecls\":") own two
  out := arrayJsonInto (out ++ ",\"extInsts\":") sk pair
  out := arrayJsonInto (out ++ ",\"extMods\":") ic pair
  out := arrayJsonInto (out ++ ",\"extScopes\":") id two
  out := arrayJsonInto (out ++ ",\"extTrees\":") trees treeExportJsonInto
  out := arrayJsonInto (out ++ ",\"extra\":") (extra.zip #[true, false]) fun acc (n, m) =>
    nameJsonInto (acc.push '[') n ++ (if m then ",true]" else ",false]")
  -- extra uses: a machinery use and a declaration use (LINUX-4034)
  out := arrayJsonInto (out ++ ",\"extraUses\":") (extra.zip #["machinery", "declaration"]) fun acc (n, k) =>
    let acc := (nameJsonInto (acc.push '[') n).push ','
    (nameJsonInto ((acc ++ (Json.str k).compress).push ',') (if k == "machinery" then .anonymous else n)).push ']'
  out := arrayJsonInto (out ++ ",\"found\":") own two
  out := out ++ ",\"foundAll\":"
  out := if seed % 2 == 0 then out ++ "null" else digestJsonInto out md
  out := arrayJsonInto (out ++ ",\"foundE\":") own two
  out := digestJsonInto (out ++ ",\"headerDigest\":") md
  out := arrayJsonInto (out ++ ",\"importedClosureParts\":") ic fun acc (n, d) =>
    (arrayJsonInto ((digestJsonInto ((nameJsonInto (acc.push '[') n).push ',') d).push ',') #[md] digestJsonInto).push ']'
  out := arrayJsonInto (out ++ ",\"importedClosures\":") ic pair
  out := arrayJsonInto (out ++ ",\"importedDigests\":") id pair
  out := digestJsonInto (out ++ ",\"imports\":") rd
  out := arrayJsonInto (out ++ ",\"indirect\":") indirect nameJsonInto
  -- the library simprocs that ran, each with its module (LINUX-4034)
  out := arrayJsonInto (out ++ ",\"librarySimprocs\":") (extra.zip indirect) fun acc (n, m) =>
    (nameJsonInto ((nameJsonInto (acc.push '[') n).push ',') m).push ']'
  out := digestJsonInto (out ++ ",\"moduleDigest\":") md
  out := out ++ ",\"noskip\":" ++ toString (seed % 2 == 0)
  out := arrayJsonInto (out ++ ",\"own\":") own pair
  -- parts parallel to `own`: the first one zero (a compiler-only name, left out of the map)
  out := arrayJsonInto (out ++ ",\"ownParts\":") own.zipIdx fun acc ((_, d), i) =>
    digestJsonInto acc (if i == 0 then ⟨0, 0⟩ else d)
  out := arrayJsonInto (out ++ ",\"ownTheorems\":") sk pair
  out := arrayJsonInto ((arrayJsonInto (out ++ ",\"provides\":[") k nameJsonInto).push ',') c nameJsonInto |>.push ']'
  out := digestJsonInto (out ++ ",\"providesDigest\":") pd
  out := arrayJsonInto (out ++ ",\"readDecls\":") own three
  out := arrayJsonInto (out ++ ",\"readDeclsE\":") own three
  out := arrayJsonInto (out ++ ",\"readHeaders\":") ic pair
  out := arrayJsonInto (out ++ ",\"readHeadersE\":") ic pair
  out := arrayJsonInto (out ++ ",\"readInstances\":") sk pair
  out := arrayJsonInto (out ++ ",\"readModules\":") ic two
  out := arrayJsonInto (out ++ ",\"readModulesE\":") ic two
  out := arrayJsonInto (out ++ ",\"readScopes\":") id two
  out := arrayJsonInto (out ++ ",\"readStates\":") own pair
  out := arrayJsonInto (out ++ ",\"readTrees\":") reads treeReadJsonInto
  out := out ++ ",\"recorderHeapFailure\":" ++
    if seed % 7 == 0 then s!"\"recorder heap not reserved: {seed % 200}\"" else "null"
  out := out ++ ",\"resolvedAll\":" ++ toString (seed % 3 == 0)
  out := digestJsonInto (out ++ ",\"resolvedDigest\":") rd
  out := arrayJsonInto (out ++ ",\"sealedReads\":") indirect nameJsonInto
  out := out ++ ",\"sealedReadsComplete\":" ++ toString (seed % 5 != 0)
  out := arrayJsonInto (out ++ ",\"specKeys\":") sk fun acc (n, d) =>
    (nameJsonInto ((digestJsonInto (acc.push '[') d).push ',') n).push ']'
  out := arrayJsonInto (out ++ ",\"specLookups\":") sl fun acc (_, d) =>
    (digestJsonInto ((digestJsonInto (acc.push '[') d).push ',') d).push ']'
  out := table (out ++ ",\"table\":")
  out := treeQueriesJsonInto (out ++ ",\"treeQueries\":") queries
  out := arrayJsonInto (out ++ ",\"treeWhole\":") treeWhole treeWholeJsonInto
  out := arrayJsonInto (out ++ ",\"uncovered\":") uncovered treeUncoveredJsonInto
  let usedRows := um.zip #[uc, uc.extract 0 1]
  let usedRow (acc : String) (row : Name × Array (Name × Digest)) : String :=
    (arrayJsonInto ((nameJsonInto (acc.push '[') row.1).push ',') row.2 pair).push ']'
  out := arrayJsonInto (out ++ ",\"used\":") usedRows usedRow
  out := arrayJsonInto (out ++ ",\"usedBodyReads\":") (um.zip #[uc.map (·.1), #[]]) fun acc (m, cs) =>
    (arrayJsonInto ((nameJsonInto (acc.push '[') m).push ',') cs nameJsonInto).push ']'
  out := arrayJsonInto (out ++ ",\"usedBodyRecorders\":") (if seed % 2 == 0 then #["kernel"] else #[]) fun acc s =>
    acc ++ (Json.str s).compress
  out := arrayJsonInto (out ++ ",\"usedE\":") usedRows usedRow
  out := arrayJsonInto (out ++ ",\"usedParts\":") (usedRows.map (·.2)) fun acc cs =>
    arrayJsonInto acc cs fun acc (_, d) => digestJsonInto acc d
  out := out ++ ",\"version\":" ++ toString version
  -- the constructs of the whole reads: of the name map (no module) and of a header
  out := (arrayJsonInto (out ++ ",\"wholeConstructs\":") (indirect.map fun n => (n, seed % 2 == 0)) fun acc (n, h) =>
    let acc := (acc.push '[' ++ (Json.str (if h then "header" else "resolved-all")).compress).push ','
    let acc := (if h then nameJsonInto acc n else acc ++ "null").push ','
    (nameJsonInto acc n).push ']').push '}'
  return out.toUTF8

/-- `b` with `bytes` in place of the byte at `i`. -/
def splice (b : ByteArray) (i : Nat) (bytes : ByteArray) : ByteArray :=
  b.extract 0 i ++ bytes ++ b.extract (i + 1) b.size

/-- The first position of `pat` in `b` at or after `from`, if any. -/
def findBytes? (b : ByteArray) (pat : ByteArray) (from_ : Nat := 0) : Option Nat := Id.run do
  for i in [from_:b.size] do
    if (List.range pat.size).all fun k => b[i + k]! == pat[k]! then return some i
  return none

/-- `b` changed as the module docstring lists. A byte is cut short after or doubled with a space at every 29th position,
and altered at every 13th, from an offset that `seed` picks; past 1,160 and 780 bytes the strides grow with the text,
so that a text has at most about 40 and 60 such positions, spread over all of it. Each change is read by both readers,
in time linear in the text, so changes at every 29th byte of a record cost time quadratic in its size: a `.usage` of
this test's builds holds tens of thousands of bytes. -/
def variants (b : ByteArray) (seed : Nat) : Array ByteArray := Id.run do
  let mut vs := #[b.push 32, b.extract 0 (b.size - 1), ByteArray.mk #[32] ++ b]
  let cut := max 29 (b.size / 40)
  let alter := max 13 (b.size / 60)
  for i in [0:b.size] do
    if i % cut == seed % cut then
      vs := vs.push (b.extract 0 i) |>.push (splice b i (ByteArray.mk #[b[i]!, 32]))
    if i % alter == seed % alter then
      vs := vs.push (b.set! i (b[i]! + 1)) |>.push (b.set! i (b[i]! - 1)) |>.push (b.set! i 9)
  -- an escape in the first string of a name, and another format version
  if let some i := findBytes? b "[\"".toUTF8 then
    let c := b[i + 2]!.toNat
    vs := vs.push (splice b (i + 2) ("\\u00" ++ (String.singleton (Nat.digitChar (c / 16))).push (Nat.digitChar (c % 16))).toUTF8)
  if let some i := findBytes? b ",\"version\":".toUTF8 then
    vs := vs.push (b.extract 0 (i + 11) ++ "99}".toUTF8)
  -- a number with a leading zero
  if let some i := findBytes? b ",0]".toUTF8 then
    vs := vs.push (splice b (i + 1) "00".toUTF8)
  return vs

public def main (args : List String) : IO UInt32 := do
  -- `LAYOUT_SLICE` of `LAYOUT_SLICES` (default 1 of 1) takes every `LAYOUT_SLICES`-th generated seed from the
  -- `LAYOUT_SLICE`-th, so that the slices of `facts.sh` share the generated texts, and checks its share of the
  -- 5000 cases; together the slices take every seed and more than 5000 cases
  let slices := ((← IO.getEnv "LAYOUT_SLICES").bind String.toNat?).getD 1
  let slice := ((← IO.getEnv "LAYOUT_SLICE").bind String.toNat?).getD 1
  let mut cases := 0
  let mut texts : Array (String × ByteArray × Bool) := #[]
  for f in args do
    texts := texts.push (f, ← IO.FS.readBinFile f, true)
  for seed in [0:60] do
    if seed % slices == slice - 1 then
      texts := texts.push (s!"generated {seed}", layout (seed.toUInt64 + 1) false usageVersion, true)
      texts := texts.push (s!"generated {seed} with an escape", layout (seed.toUInt64 + 1) true usageVersion, false)
  for (what, b, plain) in texts do
    let fast := UsageLayout.decode? b
    if plain && fast.isNone then
      IO.eprintln s!"failed: the layout reader does not take {what}"
      return 1
    if !plain && fast.isSome then
      IO.eprintln s!"failed: the layout reader takes {what}"
      return 1
    for v in #[b] ++ variants b cases do
      cases := cases + 1
      unless sameResult (UsageSidecar.parse? v) (slow v) do
        IO.eprintln s!"failed: the readers differ on a text made from {what} (case {cases})"
        -- where the variant departs from its text, and what each reader made of it
        let first := (List.range (min b.size v.size)).find? (fun k => b[k]! != v[k]!) |>.getD (min b.size v.size)
        let lo := first - min first 120
        IO.eprintln s!"variant from byte {first} (text {b.size} bytes, variant {v.size}): \
          {String.fromUTF8! (v.extract lo (min v.size (first + 120)))}"
        let fast := match UsageLayout.decode? v with
          | none => "none" | some none => "some none" | some (some _) => "some record"
        let slowS := match slow v with
          | .ok none => "ok none" | .ok (some _) => "ok record" | .error e => s!"error {e}"
        IO.eprintln s!"layout reader: {fast}; JSON reader: {slowS}"
        return 1
  unless cases * slices > 5000 do
    IO.eprintln s!"failed: only {cases} cases"
    return 1
  -- A `.usage` of the previous format version (15, whose records r25.2's Lean writes with the same fields and another
  -- meaning) reads as absent from either reader, while the same text at this version reads as a record
  for seed in [0:8] do
    let cur := layout (seed.toUInt64 + 1) false usageVersion
    let prev := layout (seed.toUInt64 + 1) false 15
    unless (UsageSidecar.parse? cur matches .ok (some _)) && (slow cur matches .ok (some _)) do
      IO.eprintln s!"failed: generated {seed} at version {usageVersion} does not read as a record"
      return 1
    unless (UsageSidecar.parse? prev matches .ok none) && (slow prev matches .ok none) do
      IO.eprintln s!"failed: generated {seed} at version 15 does not read as absent"
      return 1
  IO.println "ok"
  return 0
