/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lean.Util.ModuleUsage.Index
public import Lean.Data.PersistentHashMap
public import Lean.Data.PersistentHashSet

/-!
# The build's index rows (C2 `index`, S5a)

What Lake's `index` answerer reads, built once per build from the `index` rows of every record view the build has
indexed (`Memo.indexClosure`): per (extension, table) one discrimination tree of every row, each value naming the
record view it came from (its slot), and per (extension, name) the rows that name a name. A decision sees only its
closure's slots (`Lake.Usage.IndexAnswerer`).
-/

open Lean Lean.ModuleUsage Lean.Meta Lean.Meta.DiscrTree

namespace Lake.Usage

/-- One row in the build's trees: the record view it came from (`slot`), its place there (`seq`), its digests. Two
rows are never equal, so building a tree never merges them; the closure's own merge (`insertVal`) is the answerer's. -/
public structure IndexVal where
  slot : Nat
  seq : Nat
  digest : Digest
  eq : Digest
  deriving Inhabited

public instance : BEq IndexVal := ⟨fun a b => a.slot == b.slot && a.seq == b.seq⟩

/-- The build's index rows. -/
public structure IndexStore where
  /-- Each indexed record view (`<sha256>:<view tag>`) with its slot. -/
  slots : PersistentHashMap String Nat := {}
  /-- The slot the next record view gets. -/
  nextSlot : Nat := 0
  /-- Per (extension, table), every trie row. -/
  trees : PersistentHashMap (Name × UInt64) (DiscrTree IndexVal) := {}
  /-- Per (extension, name), the rows that name the name (their family's names, not their key paths), each with its
  slot. -/
  byName : PersistentHashMap (Name × Name) (Array (Nat × IndexRow)) := {}
  /-- Per (extension, symbol), the grind theorem rows whose first symbol it is, each with its slot. -/
  bySymbol : PersistentHashMap (Name × Name) (Array (Nat × IndexRow)) := {}
  /-- The (slot, extension) pairs with a row no question can be answered through (an opaque row, or one that does not
  decode), with why. -/
  opaqueRows : PersistentHashMap (Nat × Name) String := {}
  deriving Inhabited

/-- Whether rows of kind `k` sit in a trie: simp theorems, simprocs, instances. -/
public def IndexRowKind.isTrie (k : UInt8) : Bool :=
  k == IndexRowKind.simpThm || k == IndexRowKind.simproc || k == IndexRowKind.inst

/-- Whether rows of kind `k` are grind theorems, filed under their first symbol. -/
public def IndexRowKind.isGrindTheorem (k : UInt8) : Bool :=
  k == IndexRowKind.grindEMatch || k == IndexRowKind.grindInj

/-- A trie row's table, key path and the names after the path. -/
public def rowTriePath? (r : IndexRow) : Except String (UInt64 × Array Key × Array Name) := do
  let some table := r.words[0]? | throw "a trie row holds no table"
  let (keys, _, ni) ← decodeIndexPath r.words r.names 1 0
  return (table, keys, r.names.extract ni r.names.size)

/-- Adds the rows of the record view `key` (its `index` rows of one view) to `s`, once per view: each trie row to its
tree, each row under the names it names (a grind theorem under its origin only), each grind theorem under its first
symbol. A row that does not decode makes its extension unanswerable through the view, as an opaque row does. -/
public def IndexStore.add (s : IndexStore) (key : String) (rows : Array IndexRow) : IndexStore := Id.run do
  if s.slots.contains key then return s
  let slot := s.nextSlot
  let mut s := { s with slots := s.slots.insert key slot, nextSlot := slot + 1 }
  for r in rows do
    if r.kind == IndexRowKind.opaqueEntry then
      s := { s with opaqueRows := s.opaqueRows.insert (slot, r.ext) s!"an entry of {r.ext} that no key word can hold" }
      continue
    let mut named := r.names
    if IndexRowKind.isTrie r.kind then
      match rowTriePath? r with
      | .ok (table, keys, names) =>
        if keys.isEmpty then
          s := { s with opaqueRows := s.opaqueRows.insert (slot, r.ext) s!"a row of {r.ext} with no key path" }
          continue
        let t := ((s.trees.find? (r.ext, table)).getD {}).insertKeyValue keys
          ({ slot, seq := r.seq, digest := r.digest, eq := r.eq } : IndexVal)
        s := { s with trees := s.trees.insert (r.ext, table) t }
        named := names
      | .error e =>
        s := { s with opaqueRows := s.opaqueRows.insert (slot, r.ext) s!"a row of {r.ext} does not decode: {e}" }
        continue
    if IndexRowKind.isGrindTheorem r.kind then named := named.extract 0 1
    for n in named.toList.eraseDups do
      let rs := ((s.byName.find? (r.ext, n)).getD #[]).push (slot, r)
      s := { s with byName := s.byName.insert (r.ext, n) rs }
    if IndexRowKind.isGrindTheorem r.kind then
      if let some sym := r.names[1]? then
        let rs := ((s.bySymbol.find? (r.ext, sym)).getD #[]).push (slot, r)
        s := { s with bySymbol := s.bySymbol.insert (r.ext, sym) rs }
  return s

end Lake.Usage
