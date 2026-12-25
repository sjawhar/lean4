/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lake.Build.Usage.Answer
import Lake.Build.Usage.ToolchainIndex

/-!
# Delta answering (C5 step 6)

An entry records the closure its self-check answered (`ClosureRecord`): the answering code's identity, the closure's
shape (everything an answer may read of the closure besides its records' items) and each closure module's record
SHA-256, in import order. It records it only when the self-check passed, no answer its trace recorded is the unvouched
marker, and no question names an ambiguous declarer: then every recorded answer is the one this answering code gives
over that closure.

A later decision whose closure has the same answering code and the same shape differs from it only in some records.
For each changed module it reads the old record from the store by its recorded SHA-256 and compares the two, key by key
and view by view (`changedKeys`). A question none of whose keys (`reads`) changed has the answer it had when the entry was
written, which is the recorded one, and names no ambiguous declarer; every other question is answered in full. The
delta does not apply, and every question is answered in full, under another answering code or shape, or when an old
record is missing or does not decode as that module's record (`planDelta`).
-/

open Lean Lean.ModuleUsage System

namespace Lake.Usage

/-- The answering code's identity: the digest of every executable file mapped into this process, Lean's code and
Lake's (`mappedCodeDigest`), so any change to how an answer, an item, a key or a record's codec is made gives another
identity; `none` when this process has none (a mapping no file at its path is). Read once per build. -/
public def answererIdentity (store : Store) : IO (Option String) := do
  if let some a ← store.memo.answerer.get then return a
  let a := match ← (mappedCodeDigest (store.root / "tci")).toBaseIO with
    | .ok (.ok d) => some d
    | _ => none
  store.memo.answerer.set (some a)
  return a

/-- The shape of closure `c` for a compile of build githash `githash`, with the closure's `outside` digest `outside?`:
everything an answer may read of the closure besides its records' items, as one SHA-256. The githash
(`toolchainInfo`), the `outside` digest (which every answer mixes), whether the compile runs in the server, and per
closure module in import order its name, its effective import (`Closure.entries`, which the kinds answered from the
closure read), its origin, its record's header kind (which chooses its views, C1 R6), its loaded and IR views and
whether its initializers run (its `inits` key). -/
public def closureShape (c : Closure) (githash : String) (outside? : Option Digest) : String :=
  let rows := c.modules.toList.map fun cm =>
    s!"{cm.name}\t{(repr cm.entry).pretty}\t{(toJson cm.origin).compress}\t{cm.loaded.contrib.isModule}\t\
      {cm.loadedView.tag}\t{cm.irView.tag}\t{cm.initRuntime c.inServer}\n"
  let head := s!"githash {githash}\noutside {outside?.elim "none" (·.hex)}\ninServer {c.inServer}\n"
  (sha256Bytes (head ++ String.join rows).toUTF8).hex

/-- The closure record of closure `c` (`ClosureRecord`), or `none` when this process has no answering identity. -/
public def closureRecord? (store : Store) (c : Closure) (githash : String) (outside? : Option Digest) :
    IO (Option ClosureRecord) := do
  let some answerer ← answererIdentity store | return none
  return some {
    answerer, shape := closureShape c githash outside?, records := c.modules.map fun cm => (cm.name, cm.loaded.sha256) }

/-- The items of record `c` in view `v` for an import that is exported or not (`isExported`), by key as the index holds
them, each with its digest and, for a `const` or `resolve` item, the kinds byte the record lists its name under in `v`. -/
def itemsByKey (c : Contrib) (v : View) (isExported : Bool) : Std.HashMap Question (Array (Digest × UInt8)) :=
  let kinds : Std.HashMap Name UInt8 := c.consts.foldl (init := {}) fun s r =>
    if r.view == v then s.insert r.name r.kinds else s
  (c.items v isExported).foldl (init := {}) fun m (q, d) =>
    let k := if q.kind == .const || q.kind == .resolve then (q.names[0]? >>= kinds.get?).getD 0 else 0
    m.insert q (((m.get? q).getD #[]).push (d, k))

/-- The keys under which closure module `cm` (index names `k`) gives another item with record `new` than it gave with
record `old`: in every view a selector can choose for it (its loaded view, its public view when its import is
exported, its IR view, as `Memo.indexClosure` indexes it), each as the index names it, the item's question and the
view's key; and its composite `inits` item. An item on one side only counts, and so does another kinds byte. -/
def changedKeys (old new : Contrib) (cm : ClosureModule) (k : ModuleKeys) (inServer : Bool) :
    Std.HashSet (Question × String) := Id.run do
  let mut out : Std.HashSet (Question × String) := {}
  let mut views : Array View := #[cm.loadedView]
  if let some v := cm.viewFor .publicConst then unless views.contains v do views := views.push v
  unless views.contains cm.irView do views := views.push cm.irView
  for v in views do
    let o := itemsByKey old v cm.isExported
    let n := itemsByKey new v cm.isExported
    let vk := k.view v
    for (q, xs) in o do
      unless n.get? q == some xs do out := out.insert (q, vk)
    for (q, _) in n do
      unless o.contains q do out := out.insert (q, vk)
  let initRuntime := cm.initRuntime inServer
  unless old.initsItem? cm.loadedView cm.irView initRuntime == new.initsItem? cm.loadedView cm.irView initRuntime do
    out := out.insert (({kind := .inits} : Question).itemKey, k.inits)
  return out

/-- A decision's delta against one entry's closure record (`planDelta`): the closure, its modules' index names, and
each changed module's position with the keys it changed (`changedKeys`). -/
public structure DeltaPlan where
  closure : Closure
  keys : Array ModuleKeys
  changed : Array (Nat × Std.HashSet (Question × String))

/-- Whether the answer to `q` can differ from the one the entry recorded: it reads every record and some module
changed, or one key it reads (`reads`) is one a changed module changed, in the view `q`'s selector chooses for that
module. -/
public def DeltaPlan.affects (p : DeltaPlan) (q : Question) : Bool :=
  match reads q with
  | .everything => !p.changed.isEmpty
  | .closure => false
  | r => r.keys.any fun h => p.changed.any fun (i, set) =>
    match p.closure.modules[i]?, p.keys[i]? with
    | some cm, some k => (k.keyFor cm h).any fun vk => set.contains (h.itemKey, vk)
    | _, _ => true

/-- The delta of closure `c` (a compile of build githash `githash`, with `outside` digest `outside?`) against the
closure record `rec` an entry holds, or `none` when it does not apply and every question is answered in full: another
answering identity, another shape (`closureShape`), or a changed module whose old record the store does not hold, or
holds bytes that do not decode as that module's record. -/
public def planDelta (store : Store) (rec : ClosureRecord) (c : Closure) (githash : String)
    (outside? : Option Digest) : IO (Option DeltaPlan) := do
  let some answerer ← answererIdentity store | return none
  unless rec.answerer == answerer && rec.shape == closureShape c githash outside? do return none
  unless rec.records.size == c.modules.size do return none
  let keys := c.modules.map (ModuleKeys.of · c.inServer)
  let mut changed := #[]
  for h : i in [0:c.modules.size] do
    let cm := c.modules[i]
    let some (m, sha) := rec.records[i]? | return none
    unless m == cm.name do return none
    if sha == cm.loaded.sha256 then continue
    let .ok bytes ← store.readBlob sha | return none
    let .ok old := Contrib.decode? bytes | return none
    unless old.module == cm.name do return none
    let some k := keys[i]? | return none
    changed := changed.push (i, changedKeys old cm.loaded.contrib cm k c.inServer)
  return some {closure := c, keys, changed}

/-- Whether `LAKE_USAGE_DELTA_CHECK` asks every decision to compare the delta with full answering (`1`). -/
public def deltaCheckOn : BaseIO Bool := return (← IO.getEnv "LAKE_USAGE_DELTA_CHECK") == some "1"

end Lake.Usage
