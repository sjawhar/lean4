import Lean.Util.ModuleUsage.Basic
open Lean ModuleUsage

/-!
The parts of a `readTrees` digest (`Lean.ModuleUsage.treeReadParts`, LINUX-4034), which name the provider module and
the part of a read-tree verdict. Over 2,000 random closures of one to five modules, each with random entries of one
trie, and random query sets: the digest `treeReadParts` gives is `treeSelectionDigest`'s, which Lake's keep path
computes alone; its parts round-trip through the record's hex form (`treePartsHex`); and when one module gains, loses
or changes an entry and the digest changes, the first module whose part changed (`treePartsFirstChange`) is never
another module: of the selection's parts when the selected entries' digest changed, else of the visited nodes'. The
hex form also round-trips positions whose gaps need skip words.
-/

/-- A linear congruential generator: the next state and a number below `n`. -/
def rand (s : UInt64) (n : Nat) : UInt64 × Nat :=
  let s := s * 6364136223846793005 + 1442695040888963407
  (s, ((s >>> 33).toNat % n))

/-- A code of symbol `sym` and arity `a`, as `usageCode` writes one (the arity in the low byte). -/
def code (sym a : Nat) : UInt64 := (sym.toUInt64 <<< 8) ||| a.toUInt64

/-- A random term in preorder, below depth `d`: a star, or a code of arity 0 to 2. -/
partial def term (s : UInt64) (d : Nat) : UInt64 × Array UInt64 := Id.run do
  let (s, r) := rand s 8
  if r == 0 then return (s, #[treeStar])
  let (s, sym) := rand s 3
  let (s, a) := rand s (if d == 0 then 1 else 3)
  let mut s := s
  let mut out := #[code (sym + 1) a]
  for _ in [0:a] do
    let (s', t) := term s (d - 1)
    s := s'
    out := out ++ t
  return (s, out)

/-- A random key path: a root of bucket `b` with one argument, now and then ended `treeUnknown` in a query. -/
def path (s : UInt64) (b : UInt64) (query : Bool) : UInt64 × Array UInt64 := Id.run do
  let (s, t) := term s 2
  let out := #[b ||| 1] ++ t
  let (s, r) := rand s 6
  if query && r == 0 && out.size > 2 then return (s, out.set! 2 treeUnknown)
  return (s, out)

/-- A closure of modules `M0`, `M1`, ... with entries `ms` of trie `0` of extension `x`. -/
def closure (ms : Array (Array TreeEntry)) : Array (Name × ImportReadDigests) :=
  ms.zipIdx.map fun (es, i) =>
    (Name.mkSimple s!"M{i}", { extMods := #[(`x, default)], extTrees := #[{ ext := `x, kind := .strict, entries := es }] })

#eval show IO Unit from do
  let buckets : Array UInt64 := #[code 7 0 &&& ~~~0xff, code 8 0 &&& ~~~0xff]
  let mut s : UInt64 := 4034
  let mut mismatches := 0
  let mut roundTrips := 0
  let mut another := 0
  let mut unnamed := 0
  let mut changed := 0
  let mut visited := 0
  for _ in [0:2000] do
    let (s', nm) := rand s 5
    s := s'
    let mut mods : Array (Array TreeEntry) := #[]
    for _ in [0:nm + 1] do
      let (s', ne) := rand s 6
      s := s'
      let mut es : Array TreeEntry := #[]
      for _ in [0:ne] do
        let (s', bi) := rand s 2
        let (s', p) := path s' buckets[bi]! false
        let (s', d) := rand s' 1000
        s := s'
        es := es.push { bucket := p[0]!, path := p, names := #[], digest := ⟨0, d.toUInt64⟩ }
      mods := mods.push es
    let mut strict : Array (Array UInt64) := #[]
    let mut unify : Array (Array UInt64) := #[]
    let (s', nq) := rand s 4
    s := s'
    for _ in [0:nq + 1] do
      let (s', bi) := rand s 2
      let (s', q) := path s' buckets[bi]! true
      let (s', u) := rand s' 2
      s := s'
      if u == 0 then strict := strict.push q else unify := unify.push q
    let set : TreeQuerySet := { ext := `x, trie := 0, strict, unify }
    let idx : TreeQueryIndex := { tries := ({} : Std.HashMap UInt64 TrieQueryIndex).insert 0 (TrieQueryIndex.ofSet set) }
    let p := treeReadParts idx `x .strict 0 (closure mods) #[]
    unless p.selection == treeSelectionDigest idx `x .strict 0 (closure mods) #[] do mismatches := mismatches + 1
    unless treePartsOfHex (treePartsHex p.selParts) == some p.selParts &&
        treePartsOfHex (treePartsHex p.visitParts) == some p.visitParts do
      roundTrips := roundTrips + 1
    -- one module changes: an entry added, one removed, or one's digest changed
    let (s', m) := rand s mods.size
    let (s', how) := rand s' 3
    s := s'
    let mut es := mods[m]!
    if how == 0 || es.isEmpty then
      let (s', bi) := rand s 2
      let (s', np) := path s' buckets[bi]! false
      s := s'
      es := es.push { bucket := np[0]!, path := np, names := #[], digest := ⟨1, 0⟩ }
    else if how == 1 then
      let (s', k) := rand s es.size
      s := s'
      es := es.extract 0 k ++ es.extract (k + 1) es.size
    else
      let (s', k) := rand s es.size
      s := s'
      es := es.modify k fun e => { e with digest := ⟨2, e.digest.lo⟩ }
    let q := treeReadParts idx `x .strict 0 (closure (mods.set! m es)) #[]
    if q.selection != p.selection then
      changed := changed + 1
      let sel := q.selected != p.selected
      unless sel do visited := visited + 1
      let first := if sel then treePartsFirstChange p.selParts q.selParts
        else treePartsFirstChange p.visitParts q.visitParts
      match first with
      | some f => unless f == m do another := another + 1
      | none => unnamed := unnamed + 1
  IO.println s!"digest mismatches: {mismatches}"
  IO.println s!"round-trip failures: {roundTrips}"
  IO.println s!"changes naming another module: {another}"
  IO.println s!"changes naming no module, at most one in 20: {decide (unnamed * 20 ≤ changed)}"
  IO.println s!"changed digests, at least 200: {decide (changed ≥ 200)}"
  IO.println s!"of them in the visited nodes, at least 20: {decide (visited ≥ 20)}"
  let far : Array (Nat × UInt64) := #[(0, 1), (65534, 2), (65535 + 65534, 3), (300000, 4), (300001, 5)]
  IO.println s!"far positions round-trip: {treePartsOfHex (treePartsHex far) == some far}"
