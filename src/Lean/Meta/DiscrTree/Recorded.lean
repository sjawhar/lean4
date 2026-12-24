/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module
prelude
public import Lean.Meta.DiscrTree.Main
public section

/-!
# Retrievals over recorded keys

The retrievals of `Lean.Meta.DiscrTree.Main` (`getMatch`, `getUnify`, `getMatchWithExtra`'s root probe and
`getMatchLiberal`), rerun over keys a retrieval recorded instead of keys computed from a term: the usage data's `index`
answer (C1 row 8). The compile's writer runs them over its imported trie and Lake over a tree of the closure's
contribution rows, so both compute an answer by this one implementation. Each walk is the stock walk line for line,
with `getKeyArgs` replaced by a lookup of the recorded keys; a position the walk needs that the recording never keyed
refuses the walk. The stock walks stay as they are: they run in elaboration, where any change to what they allocate
changes heartbeat counts.
-/

namespace Lean.Meta.DiscrTree

/-- A retrieval's recorded keys: per position, its key and the positions of the children `getKeyArgs` returned for it,
in the order it returned them, or `none` where the retrieval never computed the key. Position 0 is the query's root. -/
abbrev RecordedKeys := Array (Option (Key × Array Nat))

/-- How a recorded retrieval sees a trie: the children it may enter (`visible`) and what a node's values give (`vals`).
The compile sees its trie as it is; Lake hides what no closure module holds and orders a node's rows as the import
inserted them. -/
structure TrieView (α β : Type) where
  visible : Trie α → Bool := fun _ => true
  vals : Array α → Array β

/-- Why a recorded retrieval stopped: a position it needed was never keyed, or a unification query's root is `*`,
whose walk folds the root map in an order that depends on every key the map holds. -/
inductive RecordedRefusal where
  | unknown (pos : Nat)
  | rootStar
  deriving Inhabited, BEq, Repr

def RecordedRefusal.text : RecordedRefusal → String
  | .unknown p => s!"the query's key at position {p} was never computed"
  | .rootStar => "a unification query whose root key is *"

namespace Recorded

abbrev Walk := Except RecordedRefusal

def keyAt (q : RecordedKeys) (p : Nat) : Walk (Key × Array Nat) :=
  match q[p]? with
  | some (some r) => .ok r
  | _ => .error (.unknown p)

def children (v : TrieView α β) (c : Trie α) : Array (Key × Trie α) :=
  c.nodeChildren.filter (v.visible ·.2)

def rootChild (v : TrieView α β) (d : DiscrTree α) (k : Key) : Option (Trie α) :=
  (d.root.find? k).filter v.visible

/-- `getStarResult`: the values of the root's `*` child node. -/
def starResult (v : TrieView α β) (d : DiscrTree α) : Array β :=
  (rootChild v d .star).elim #[] (v.vals ·.nodeValues)

def findKey (cs : Array (Key × Trie α)) (k : Key) : Option (Key × Trie α) :=
  cs.binSearch (k, default) (fun a b => a.1 < b.1)

/-- `getMatchLoop` over recorded keys. -/
partial def matchLoop (v : TrieView α β) (q : RecordedKeys) (todo : Array Nat) (c : Trie α) (result : Array β) :
    Walk (Array β) := do
  if todo.isEmpty then return result ++ v.vals c.nodeValues
  let cs := children v c
  if cs.isEmpty then return result
  let p := todo.back!
  let todo := todo.pop
  let (k, args) ← keyAt q p
  let first := cs[0]!
  let result ← if first.1 == .star then matchLoop v q todo first.2 result else pure result
  match k with
  | .star => return result
  | _ =>
    match findKey cs k with
    | none => return result
    | some c => matchLoop v q (todo ++ args) c.2 result

/-- `getUnify`'s `process` over recorded keys. -/
partial def process (v : TrieView α β) (q : RecordedKeys) (skip : Nat) (todo : Array Nat) (c : Trie α)
    (result : Array β) : Walk (Array β) := do
  match skip with
  | skip + 1 =>
    let cs := children v c
    if cs.isEmpty then return result
    cs.foldlM (init := result) fun result ⟨k, c⟩ => process v q (skip + k.arity) todo c result
  | 0 =>
    if todo.isEmpty then return result ++ v.vals c.nodeValues
    let cs := children v c
    if cs.isEmpty then return result
    let p := todo.back!
    let todo := todo.pop
    let (k, args) ← keyAt q p
    match k with
    | .star => cs.foldlM (init := result) fun result ⟨k, c⟩ => process v q k.arity todo c result
    | _ =>
      let first := cs[0]!
      let result ← if first.1 == .star then process v q 0 todo first.2 result else pure result
      match findKey cs k with
      | none => return result
      | some c => process v q 0 (todo ++ args) c.2 result

/-- `getAllValuesForKey`'s walk: every value of a subtree, depth first, a node's values before its children's. -/
partial def allValues (v : TrieView α β) (c : Trie α) (result : Array β) : Array β :=
  let result := result ++ v.vals c.nodeValues
  (children v c).foldl (fun result (_, c) => allValues v c result) result

end Recorded

open Recorded in
/-- `getMatchCore` over recorded keys: the values a strict query with keys `q` retrieves from `d` as `v` sees it. -/
def retrieveMatch (v : TrieView α β) (d : DiscrTree α) (q : RecordedKeys) : Except RecordedRefusal (Array β) := do
  let result := starResult v d
  let (k, args) ← keyAt q 0
  match k with
  | .star => return result
  | _ =>
    match rootChild v d k with
    | none => return result
    | some c => matchLoop v q args c result

open Recorded in
/-- `getUnifyCore` over recorded keys. A query whose root key is `*` is refused (`RecordedRefusal.rootStar`). -/
def retrieveUnify (v : TrieView α β) (d : DiscrTree α) (q : RecordedKeys) : Except RecordedRefusal (Array β) := do
  let (k, args) ← keyAt q 0
  match k with
  | .star => throw .rootStar
  | _ =>
    let result := starResult v d
    match rootChild v d k with
    | none => return result
    | some c => process v q 0 args c result

/-- `getMatchWithExtra`'s root probe (`mayMatchPrefix`): whether the root of `d`, as `v` sees it, has a child `k`. -/
def retrieveProbe (v : TrieView α β) (d : DiscrTree α) (k : Key) : Bool :=
  (Recorded.rootChild v d k).isSome

open Recorded in
/-- `getMatchLiberal`'s read of root key `k`: the values of the root's `*` child node, then every value below the
root's child `k` (none for `k = *`). -/
def retrieveBucket (v : TrieView α β) (d : DiscrTree α) (k : Key) : Array β :=
  let result := starResult v d
  match k with
  | .star => result
  | _ => (rootChild v d k).elim result (allValues v · result)

/-- `insertVal`'s rule for one more value of a node: `v` takes the place of the first value `same` holds with it,
else comes last. The import builds each node's values so; Lake applies it to the rows of a closure. -/
def insertValBy (same : β → β → Bool) (vs : Array β) (v : β) : Array β :=
  match vs.findIdx? (same v) with
  | some i => vs.set! i v
  | none => vs.push v

end Lean.Meta.DiscrTree
