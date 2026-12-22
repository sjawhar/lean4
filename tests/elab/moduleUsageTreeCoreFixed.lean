import Lean.Util.ModuleUsage.Basic
open Lean ModuleUsage

/-!
`Lean.ModuleUsage.treeCoreFixed` (LINUX-4034) walks each query once over a trie of the toolchain's entries. It must give
the nodes of the direct definition it replaced, which walks every query along every entry of its bucket
(`treeVisited`, below as `ref`): 3,000 random tries and query sets of both kinds, with stars, unknown and truncated
positions, codes of unknown arity, and entries of another trie, must agree.
-/

/-- One step of `treeVisitedNodes`' prefix hash (a copy of the private `treePrefixMix`). -/
def mix (h k : UInt64) : UInt64 :=
  let h := (h ^^^ k) * 0x100000001b3
  h ^^^ (h >>> 29)

/-- The definition `treeCoreFixed` replaced: every query along every entry of its bucket. -/
def ref (idx : TreeQueryIndex) (trie : UInt64) (entries : Array TreeEntry) : Array UInt64 := Id.run do
  let mut nodes : Std.HashMap UInt64 (Array UInt64 × Bool) := {}
  for e in entries do
    if e.tree != trie || e.bucket == treeNoBucket || e.bucket == treeStar then continue
    for (kind, qs) in idx.queriesFor e do
      for q in qs do
        let n := treeVisited (kind == 1) e.path q
        let mut h : UInt64 := mix 0xcbf29ce484222325 e.tree
        for len in [1:n + 1] do
          h := mix h e.path[len - 1]!
          if len == n && n < e.path.size then break
          let (cs, ends) := nodes.getD h (#[], false)
          nodes := nodes.insert h <| match e.path[len]? with
            | none => (cs, true)
            | some k => (if cs.contains k || cs.size ≥ 2 then cs else cs.push k, ends)
  return (nodes.toArray.filterMap fun (h, (cs, ends)) =>
    if cs.size ≥ 2 || (cs.size ≥ 1 && ends) then some h else none).qsort (· < ·)

/-- A linear congruential generator: the next state and a number below `n`. -/
def rand (s : UInt64) (n : Nat) : UInt64 × Nat :=
  let s := s * 6364136223846793005 + 1442695040888963407
  (s, ((s >>> 33).toNat % n))

/-- A code of symbol `sym` and arity `a`, as `usageCode` writes one (the arity in the low byte). -/
def code (sym a : Nat) : UInt64 := (sym.toUInt64 <<< 8) ||| a.toUInt64

/-- A random term in preorder, below depth `d`: a star (in queries and entries), a code of arity 0 to 2, now and then
one of unknown arity (`0xff`). -/
partial def term (s : UInt64) (d : Nat) (stars : Bool) : UInt64 × Array UInt64 := Id.run do
  let (s, r) := rand s 10
  if stars && r == 0 then return (s, #[treeStar])
  let (s, sym) := rand s 4
  let (s, a) := rand s (if d == 0 then 1 else 3)
  let (s, odd) := rand s 25
  if odd == 0 then return (s, #[code (sym + 1) 0xff])
  let mut s := s
  let mut out := #[code (sym + 1) a]
  for _ in [0:a] do
    let (s', t) := term s (d - 1) stars
    s := s'
    out := out ++ t
  return (s, out)

/-- A random key path: a root of bucket `b` with one or two arguments, now and then cut short and ended `treeTruncated`
(a query also with `treeUnknown` in place of a position). -/
def path (s : UInt64) (b : UInt64) (query : Bool) : UInt64 × Array UInt64 := Id.run do
  let (s, a) := rand s 2
  let mut s := s
  let mut out := #[b ||| (a + 1).toUInt64]
  for _ in [0:a + 1] do
    let (s', t) := term s 2 true
    s := s'
    out := out ++ t
  let (s', r) := rand s 12
  s := s'
  if r == 0 && out.size > 2 then
    let (s', cut) := rand s (out.size - 1)
    s := s'
    out := (out.extract 0 (cut + 1)).push treeTruncated
  else if query && r == 1 && out.size > 2 then
    let (s', pos) := rand s (out.size - 1)
    s := s'
    out := out.set! (pos + 1) treeUnknown
  return (s, out)

#eval show IO Unit from do
  let mut s : UInt64 := 42
  let mut mismatches := 0
  let mut nonEmpty := 0
  for _ in [0:3000] do
    let buckets : Array UInt64 := #[code 7 0 &&& ~~~0xff, code 8 0 &&& ~~~0xff]
    let mut entries : Array TreeEntry := #[]
    let (s', ne) := rand s 40
    s := s'
    for _ in [0:ne + 1] do
      let (s', bi) := rand s 2
      let (s', p) := path s' buckets[bi]! false
      let (s', other) := rand s' 8
      s := s'
      entries := entries.push { bucket := p[0]!, path := p, names := #[], digest := default,
                                tree := if other == 0 then 1 else 0 }
    let mut strict : Array (Array UInt64) := #[]
    let mut unify : Array (Array UInt64) := #[]
    let (s', nq) := rand s 12
    s := s'
    for _ in [0:nq + 1] do
      let (s', bi) := rand s 2
      let (s', q) := path s' buckets[bi]! true
      let (s', u) := rand s' 2
      s := s'
      if u == 0 then strict := strict.push q else unify := unify.push q
    let set : TreeQuerySet := { ext := `x, trie := 0, strict, unify }
    let idx : TreeQueryIndex := { tries := ({} : Std.HashMap UInt64 TrieQueryIndex).insert 0 (TrieQueryIndex.ofSet set) }
    let got := treeCoreFixed idx 0 entries
    let want := ref idx 0 entries
    unless got == want do mismatches := mismatches + 1
    unless want.isEmpty do nonEmpty := nonEmpty + 1
  IO.println s!"mismatches: {mismatches}"
  IO.println s!"cases with fixed nodes, at least 300: {decide (nonEmpty ≥ 300)}"
