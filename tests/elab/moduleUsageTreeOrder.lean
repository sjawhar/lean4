import Lean.Util.ModuleUsage.Basic
open Lean ModuleUsage

/-!
The class of a visited node (`Lean.ModuleUsage.treeVisitedNodes`, LINUX-4034) follows from the closure's entries alone,
never from the order in which the walk meets them. The order could matter only at a node where one entry's key path
ends and another's goes on, which complete key paths have only through a code of unknown arity (`0xff`, 255 arguments
or more), as here: `e1` ends at the node `[R, c1]`, past which `e2` goes on to `c9` (the query's key there). The old
code sorted the closure's entries by bucket alone (`Array.qsort`, which moves entries of one bucket as the rest of the
array dictates) and took the class from the first entry met: `(0, 0)` when that one ends there, whatever follows.
(a) An entry under another queried root that adds no step (`u`, in a second module) changes that order; the digest must
not change. (b) A real new child at the node (`e2` added beside `e1`) must change the digest. (c) The removal control:
the old code (`refOld`, below) gives the closures of (a) different rows.
-/

/-- One step of `treeVisitedNodes`' prefix hash (a copy of the private `treePrefixMix`). -/
def mix (h k : UInt64) : UInt64 :=
  let h := (h ^^^ k) * 0x100000001b3
  h ^^^ (h >>> 29)

/-- `treeVisitedNodes` as it was before the classes followed from content alone (no fixed nodes): the entries sorted
by bucket alone, and a node's class from the first entry met there. -/
def refOld (idx : TreeQueryIndex) (ext : Name) (trie : UInt64) (modules : Array (Name × ImportReadDigests)) :
    Array (UInt8 × Array UInt64 × Array (UInt64 × UInt8 × UInt64)) := Id.run do
  let some t := idx.tries[trie]? | return #[]
  let mut es : Array TreeEntry := #[]
  for (_, d) in modules do
    let some x := d.extTrees.find? (·.ext == ext) | continue
    for e in x.entries do
      if e.tree != trie || e.bucket == treeNoBucket || e.bucket == treeStar then continue
      if t.strictByRoot.contains e.bucket || t.unifyByRoot.contains e.bucket then es := es.push e
  es := es.qsort (·.bucket < ·.bucket)
  let mut rows := #[]
  let mut i := 0
  while h : i < es.size do
    let b := es[i].bucket
    let mut j := i
    while h : j < es.size do
      if es[j].bucket != b then break
      j := j + 1
    for (kind, qs) in #[((0 : UInt8), t.strictByRoot.getD b #[]), (1, t.unifyByRoot.getD b #[])] do
      for q in (qs.qsort treeQueryLt).eraseReps do
        let mut nodes : Std.HashMap UInt64 (Option UInt64 × Bool) := {}
        for k in [i:j] do
          let e := es[k]!
          let n := treeVisited (kind == 1) e.path q
          let mut h : UInt64 := mix 0xcbf29ce484222325 e.tree
          for len in [1:n + 1] do
            h := mix h e.path[len - 1]!
            if len == n && n < e.path.size then break
            let child := e.path[len]?
            nodes := nodes.alter h fun
              | none => some (child, false)
              | some (c, more) => some (c, more || c != child)
        unless nodes.isEmpty do
          let ns := nodes.toArray.map fun (h, (c, more)) =>
            match c, more with
            | none, _ => (h, (0 : UInt8), (0 : UInt64))
            | some _, true => (h, 2, 0)
            | some k, false => (h, 1, k)
          rows := rows.push (kind, q,
            ns.qsort fun a b => a.1 < b.1 || (a.1 == b.1 && (a.2.1 < b.2.1 || (a.2.1 == b.2.1 && a.2.2 < b.2.2))))
    i := j
  return rows.qsort fun (k₁, q₁, _) (k₂, q₂, _) => k₁ < k₂ || (k₁ == k₂ && treeQueryLt q₁ q₂)

/-- A code of symbol `sym` and arity `a`, the arity in the low byte. -/
def code (sym a : Nat) : UInt64 := (sym.toUInt64 <<< 8) ||| a.toUInt64

/-- A root of unknown arity, and the root of another bucket, below it. -/
def rR : UInt64 := code 5 0xff
def rS : UInt64 := code 3 1
def e1 : TreeEntry := { bucket := rR, path := #[rR, code 1 0], names := #[], digest := ⟨0, 1⟩ }
def e2 : TreeEntry := { bucket := rR, path := #[rR, code 1 0, code 9 0, code 7 0], names := #[], digest := ⟨0, 2⟩ }
def u : TreeEntry := { bucket := rS, path := #[rS, code 2 0], names := #[], digest := ⟨0, 3⟩ }
def qset : TreeQuerySet :=
  { ext := `x, trie := 0, «strict» := #[#[rR, code 1 0, code 9 0, code 8 0], #[rS, code 1 0]] }
def idx : TreeQueryIndex := { tries := ({} : Std.HashMap UInt64 TrieQueryIndex).insert 0 (TrieQueryIndex.ofSet qset) }

/-- A closure of modules `M0`, `M1`, ... with entries `ms` of trie `0` of extension `x`. -/
def mods (ms : List (Array TreeEntry)) : Array (Name × ImportReadDigests) :=
  ms.toArray.zipIdx.map fun (es, i) =>
    (Name.mkSimple s!"M{i}", { extTrees := #[{ ext := `x, kind := .strict, entries := es }] })

def rows (ms : List (Array TreeEntry)) := treeVisitedNodes idx `x 0 (mods ms) {}
def dig (ms : List (Array TreeEntry)) := treeSelectionDigest idx `x .strict 0 (mods ms) #[]

#eval show IO Unit from do
  IO.println s!"(c) the old rows differ under the edit elsewhere: {refOld idx `x 0 (mods [#[e1, e2]]) != refOld idx `x 0 (mods [#[e1, e2], #[u]])}"
  IO.println s!"(a) rows equal under the edit elsewhere: {rows [#[e1, e2]] == rows [#[e1, e2], #[u]]}"
  IO.println s!"(a) digest equal under the edit elsewhere: {dig [#[e1, e2]] == dig [#[e1, e2], #[u]]}"
  IO.println s!"rows equal with the entries in the other order: {rows [#[e1, e2]] == rows [#[e2, e1]]}"
  IO.println s!"(b) digest differs for a new child at the node: {dig [#[e1]] != dig [#[e1], #[e2]]}"
  IO.println s!"(b) and with the edit elsewhere present: {dig [#[e1], #[u]] != dig [#[e1], #[u, e2]]}"
