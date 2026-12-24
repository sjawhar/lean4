/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lake.Build.Usage.Closure
public import Lake.Build.Usage.Store
import Lean.Meta.Tactic.Simp.Simproc
import Lean.Meta.Tactic.Grind.Extension

/-!
# `index` answers (C1 row 8, S5a)

Lake answers an `index` question by the read the compile made, rerun over the closure's rows: a retrieval
(`Lean.Meta.DiscrTree.retrieveMatch` and its siblings, the one implementation the compile's writer also runs) over the
build's tree of every row (`IndexStore`), seeing only the closure's rows, ordered as the import inserted them and merged
as `insertVal` merges them; a probe sees the toolchain's builtin roots too; a name's facts are the family's own import
fold over the closure's rows that can change them, read by the family's own accessor. No coverage rule: an entry
counts exactly when the read returns it.
-/

open Lean Lean.ModuleUsage Lean.Meta Lean.Meta.DiscrTree System

namespace Lake.Usage

/-- What one decision's `index` answers read: a snapshot of the build's rows, each closure slot (record view) with its
module's place in import order and its module, the extensions an opaque row of the closure leaves unanswerable, and
the toolchain's builtin roots. -/
public structure IndexAnswerer where
  store : IndexStore
  slotPos : Std.HashMap Nat Nat
  slotModule : Std.HashMap Nat Name
  opaqueExts : Std.HashMap Name String
  roots : Except String BuiltinRoots
  /-- Per tree node, by address, whether a closure row is below it (`visibleIn`). The snapshot `store` holds every
  node, so no address is reused while the answerer lives. -/
  visibleMemo : IO.Ref (Std.HashMap USize Bool)

/-- Whether a row of a slot `slotOk` accepts is below `t`. -/
public partial def anyRowIn (slotOk : Nat → Bool) : Trie IndexVal → Bool
  | .chain _ c => anyRowIn slotOk c
  | .node vs cs => vs.any (slotOk ·.slot) || cs.any (anyRowIn slotOk ·.2)

unsafe def visibleInImpl (memo : IO.Ref (Std.HashMap USize Bool)) (slotOk : Nat → Bool)
    (t : Trie IndexVal) : Bool :=
  unsafeBaseIO do
    let p := ptrAddrUnsafe t
    if let some b := (← memo.get)[p]? then return b
    let b := match t with
      | .chain _ c => visibleInImpl memo slotOk c
      | .node vs cs => vs.any (slotOk ·.slot) || cs.any (visibleInImpl memo slotOk ·.2)
    memo.modify (·.insert p b)
    return b

/-- `anyRowIn`, memoized per node: a walk asks it of each child it might enter, and a decision's walks share nodes. -/
@[implemented_by visibleInImpl]
public def visibleIn (_memo : IO.Ref (Std.HashMap USize Bool)) (slotOk : Nat → Bool) (t : Trie IndexVal) : Bool :=
  anyRowIn slotOk t

/-- The rows of one node as the closure's import left them: the closure's rows only, in import order (module, then
place in it), each merged into an earlier one with the same eq digest as `insertVal` merges them (the first's place,
the last's row). A row whose eq digest is unvouched leaves the merge undecided: the node gives the unvouched marker. -/
public def IndexAnswerer.vals (a : IndexAnswerer) (vs : Array IndexVal) : Array IndexVal :=
  let rs := vs.filterMap fun v => (a.slotPos[v.slot]?).map (·, v)
  let rs := rs.qsort fun x y => x.1 < y.1 || (x.1 == y.1 && x.2.seq < y.2.seq)
  if rs.any (·.2.eq == unvouchedDigest) then #[{ slot := 0, seq := 0, digest := unvouchedDigest, eq := .absent }] else
  rs.foldl (init := #[]) fun acc (_, v) => insertValBy (fun x y => x.eq != .absent && x.eq == y.eq) acc v

/-- How the decision's walks see the build's trees. -/
public def IndexAnswerer.view (a : IndexAnswerer) : TrieView IndexVal IndexVal where
  visible := visibleIn a.visibleMemo a.slotPos.contains
  vals := a.vals

/-- The closure's rows of extension `ext` that name `n`, each with its place in import order (module, then place in
it) as one number. -/
public def IndexAnswerer.named (a : IndexAnswerer) (ext n : Name) : Array (Nat × IndexRow) :=
  ((a.store.byName.find? (ext, n)).getD #[]).filterMap fun (slot, r) =>
    (a.slotPos[slot]?).map fun i => (i * 0x100000000 + r.seq, r)

/-- The closure's grind theorem rows of extension `ext` filed under symbol `sym` in table `table` (`0` E-matching, `1`
injectivity), in import order. -/
public def IndexAnswerer.underSymbol (a : IndexAnswerer) (ext sym : Name) (table : UInt64) : Array IndexRow :=
  let kind := if table == 0 then IndexRowKind.grindEMatch else IndexRowKind.grindInj
  let rows := ((a.store.bySymbol.find? (ext, sym)).getD #[]).filterMap fun (slot, r) =>
    if r.kind != kind then none else (a.slotPos[slot]?).map fun i => (i * 0x100000000 + r.seq, r)
  (rows.qsort (·.1 < ·.1)).map (·.2)

/-- The facts of name `n` in extension `ext` (mode `name`): the family's import fold over the closure's rows that can
change them, read by the family's accessor; absent when the closure has no row naming `n`, as a family's empty state
holds no fact. -/
def IndexAnswerer.nameFacts (a : IndexAnswerer) (ext n : Name) : Except String Digest := do
  let some (_, r) := (a.named ext n)[0]? | return .absent
  let k := r.kind
  if k == IndexRowKind.simpThm || k == IndexRowKind.simpToUnfold || k == IndexRowKind.simpToUnfoldThms then
    let rows ← SimpTheorems.indexFactRows (a.named ext) n
    return (← SimpTheorems.ofIndexRows rows).indexNameFacts n
  if k == IndexRowKind.simproc then
    let rows := (a.named ext n).qsort (·.1 < ·.1) |>.map (·.2)
    return (← Simp.Simprocs.ofIndexRows rows).indexNameFacts n
  if k == IndexRowKind.grindEMatch || k == IndexRowKind.grindInj || k == IndexRowKind.grindCases ||
      k == IndexRowKind.grindExt || k == IndexRowKind.grindFunCC then
    let rows := (a.named ext n).qsort (·.1 < ·.1) |>.map (·.2)
    return (← Grind.IndexState.ofRows rows).nameFacts n
  throw s!"no name facts are answered for {ext}'s rows of kind {k}"

/-- The answer to an `index` question with the module of the first value it returned, or why it cannot be answered. -/
public def IndexAnswerer.compute (a : IndexAnswerer) (q : Question) : Except String (Digest × Option Name) := do
  let ask ← IndexAsk.ofQuestion? q
  if let some why := a.opaqueExts[ask.ext]? then throw why
  let tree := (a.store.trees.find? (ask.ext, ask.table)).getD {}
  let first (vs : Array IndexVal) : Option Name := vs[0]? >>= fun v => a.slotModule[v.slot]?
  -- MUTANT (s5a-mutant-first-only, never merged): only the first value a retrieval returns counts
  let ofVals (vs : Array IndexVal) : Digest × Option Name :=
    (Answer.indexValues ((vs.extract 0 1).map (·.digest)), first vs)
  match ask.mode with
  | .match =>
    match retrieveMatch a.view tree ask.keys with
    | .ok vs => return ofVals vs
    | .error r => throw s!"index: {r.text}"
  | .unify =>
    match retrieveUnify a.view tree ask.keys with
    | .ok vs => return ofVals vs
    | .error r => throw s!"index: {r.text}"
  | .probe =>
    let roots ← a.roots
    return (Answer.ofBool (roots.has ask.ext ask.table ask.key || retrieveProbe a.view tree ask.key), none)
  | .bucket => return ofVals (retrieveBucket a.view tree ask.key)
  | .name => return (← a.nameFacts ask.ext ask.name, none)
  | .symbol => return ((← Grind.IndexState.ofRows (a.underSymbol ask.ext ask.name ask.table)).symbolFacts ask.table
      ask.name, none)

/-- The decision's `index` answerer over the closure `c`, from the build's rows as `store` holds them after the
closure was indexed. -/
public def IndexAnswerer.ofClosure (c : Closure) (store : IndexStore) (roots : Except String BuiltinRoots) :
    BaseIO IndexAnswerer := do
  let mut slotPos : Std.HashMap Nat Nat := {}
  let mut slotModule : Std.HashMap Nat Name := {}
  for h : i in [0:c.modules.size] do
    let cm := c.modules[i]
    if let some slot := store.slots.find? s!"{cm.loaded.sha256.hex}:{cm.loadedView.tag}" then
      slotPos := slotPos.insert slot i
      slotModule := slotModule.insert slot cm.name
  let opaqueExts : Std.HashMap Name String := store.opaqueRows.foldl (init := {}) fun m (slot, ext) why =>
    if slotPos.contains slot && !m.contains ext then m.insert ext why else m
  return { store, slotPos, slotModule, opaqueExts, roots, visibleMemo := ← IO.mkRef {} }

/-- The toolchain's builtin roots (`lib/lean/usage-builtin-roots.json` under the toolchain root), read once per build. A
missing or unreadable file, or another format version, is an error every probe answer then reports. -/
public def Memo.builtinRootsAt (m : Memo) (root : FilePath) : IO (Except String BuiltinRoots) := do
  if let some (r, roots) := (← m.builtinRoots.get) then
    if r == root.toString then return roots
  let path := root / "lib" / "lean" / "usage-builtin-roots.json"
  let roots ← try
      match Json.parse (← IO.FS.readFile path) with
      | .ok j => pure (BuiltinRoots.ofJson? j |>.mapError (s!"{path}: " ++ ·))
      | .error e => pure (.error s!"{path}: {e}")
    catch e => pure (.error s!"{path}: {e}")
  m.builtinRoots.set (some (root.toString, roots))
  return roots

/-- Adds the `index` rows of `cm`'s loaded view to the build's rows, once per record view. -/
public def Memo.indexIndexRows (m : Memo) (cm : ClosureModule) : BaseIO Unit := do
  let key := s!"{cm.loaded.sha256.hex}:{cm.loadedView.tag}"
  let rows := cm.loaded.contrib.index.filter (·.view == cm.loadedView)
  m.indexLock.atomically (m := BaseIO) do
    m.indexRows.modify (·.add key rows)

end Lake.Usage
