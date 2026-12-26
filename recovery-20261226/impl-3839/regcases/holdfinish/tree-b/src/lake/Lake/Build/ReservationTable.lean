/-
Copyright (c) 2026 Lean FRO. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Authors: Sami Jawhar
-/
module

prelude
public import Init.Data.Hashable
public import Init.System.IO
public import Std.Data.HashMap.Basic
public import Std.Data.HashSet.Basic
public import Std.Data.TreeMap.Basic
public import Std.Data.TreeSet.Basic
public import Lean.Data.PersistentHashMap
public import Lean.Data.PersistentArray
import Std.Data.DHashMap.Internal.Index

/-!
# Build-store reservations

The runtime calls each transition under one lock. It keeps the lock-free fetch edges, task tokens,
live counts and join counter itself, and supplies readers for their current lifetimes.

* `reserve` distinguishes a stored job, a new creation and an existing reservation.
* `join` checks the owner's new key edge and the proposed join before recording the join.
* `checkFetch` checks a fetch edge consed while the join counter was positive.
* `checkJoins` checks what a hold, an inner job or a published job made count.
* `complete` and `fail` release a reservation without ending its started work.
* `hold` and `unlink` record and remove the links of a token's holds on tasks.
* `finishRecord`, `keepEdges` and `revive` end a record's life, keep its tasks' edges and restart it.
* `endJoin`, `suspendDormant` and `resumeJoins` keep the join counter an upper bound.

A key edge reaches its key's live work. A record also reaches its created job's token closure and
the tasks that its tokens hold. A snapshot reaches its returned job's token closure and those
records' creation edges, not unrelated tasks. A held task counts from each living holder's record
and key. Found cycles recheck edge, hold, job, snapshot and join lifetimes. Public-entry fallback
joins outlive their owner but close no cycle through a snapshot. Opaque snapshot values need only a
stable per-edge identity and their task ids, not equality instances.

A check searches once from what changed, over more edges than a cycle uses, for the joins whose
closing keys, joined record or joining task it reaches. It then searches from each such join, oldest
first, and verifies a join that reaches what changed with that join's own search.
-/

namespace Lake.ReservationTable

/-- A retry gets a new record, separate from work that the failed creation started. -/
public abbrev RecId := Nat

/-- A recordless request keeps this identity until its own join returns. -/
public abbrev JoinId := Nat

/-- A snapshot bypasses `guardCycle`, so it names the returned job rather than a key. -/
public inductive Target (κ : Type u) (σ : Type v) where
  | key (k : κ)
  | snapshot (snap : σ)
  deriving BEq, Hashable, Repr

/--
An ended record remains available because a later lease can make it live again. `job` is the
created job's token as `.task` ids; `links` pairs each holding token with a `.task` id it holds.
-/
public structure WorkRecord (κ : Type u) where
  key : κ
  parent? : Option RecId := none
  finished : Bool := false
  job : List Nat := []
  links : List (Nat × Nat) := []
  /-- The record's present life; `reviveM` starts the next. -/
  life : Nat := 0
  /-- The life of `parent?` that reserved the record: the stack edge from the parent's key counts only in it. -/
  parentLife : Nat := 0
  deriving BEq, Hashable, Repr

/--
A join scoped to a task names that task's token, whose holders make the join count from their keys.
Joins that outlive their owner (held or fallback) stay after the owner's finish.
-/
public structure Join (κ : Type u) where
  stack : List κ
  target : RecId
  owner? : Option RecId
  scope? : Option Nat := none
  outlivesOwner : Bool := false
  counted : Bool := true
  ownerEnded : Bool := false
  /--
  The record and the life that made each stack key's edge after the joined key, from the owner outward: such an edge
  counts only in that life of that record. Empty for a join whose stack keys count by key.
  -/
  stackLives : List (RecId × Nat) := []
  deriving BEq, Hashable, Repr

/-- A dormant task join can count again after a first hold, so it is skipped but not debited. -/
public inductive JoinLife where
  | live
  | fallback
  | dormant
  | ended
  deriving BEq, Repr, Inhabited

/-- A task token as the runtime sees it now; `live` means not done or held by a living token. -/
public structure TokenView where
  record : RecId
  live : Bool
  inputs : List Nat := []
  inner : List Nat := []
  deriving BEq, Repr, Inhabited

/--
The `Std.HashMap` operations that the table's maps on keys use, over a `Lean.PHashMap`. The runtime
keeps the table in a mutex, whose value Lean marks as shared between threads and never updates in
place: a `Std.HashMap` update there copies every bucket, where a `Lean.PHashMap` update copies one path.
-/
public structure PersistentMap (κ : Type u) (β : Type v) [BEq κ] [Hashable κ] where
  trie : Lean.PersistentHashMap κ β

namespace PersistentMap

variable {κ : Type u} {β : Type v} {γ : Type w} [BEq κ] [Hashable κ]

public instance : EmptyCollection (PersistentMap κ β) := ⟨⟨.empty⟩⟩

public def getD (m : PersistentMap κ β) (k : κ) (fallback : β) : β :=
  m.trie.findD k fallback

public def insert (m : PersistentMap κ β) (k : κ) (v : β) : PersistentMap κ β :=
  ⟨m.trie.insert k v⟩

public def erase (m : PersistentMap κ β) (k : κ) : PersistentMap κ β :=
  ⟨m.trie.erase k⟩

public def fold (f : γ → κ → β → γ) (init : γ) (m : PersistentMap κ β) : γ :=
  m.trie.foldl f init

public def size (m : PersistentMap κ β) : Nat :=
  m.fold (fun n _ _ => n + 1) 0

public def toArray (m : PersistentMap κ β) : Array (κ × β) :=
  m.trie.toArray

public instance : GetElem? (PersistentMap κ β) κ β (fun m k => (m.trie.find? k).isSome) where
  getElem m k h := (m.trie.find? k).get h
  getElem? m k := m.trie.find? k

end PersistentMap

/--
Values by the ids of a counter, such as records'. The ids are dense, so an insert is an array push: in
the runtime's shared state a `Lean.PersistentArray` push copies a short tail, where a `Std.TreeMap`
insert copies a path of nodes.
-/
public structure IdMap (β : Type v) where
  slots : Lean.PersistentArray (Option β) := {}

namespace IdMap

variable {β : Type v}

public def get? (m : IdMap β) (i : Nat) : Option β :=
  if i < m.slots.size then m.slots.get! i else none

def padTo (slots : Lean.PersistentArray (Option β)) : Nat → Lean.PersistentArray (Option β)
  | 0 => slots
  | n + 1 => padTo (slots.push none) n

/-- Sets the value of `i`; ids below it that were never inserted read as absent. -/
public def insert (m : IdMap β) (i : Nat) (v : β) : IdMap β :=
  if i < m.slots.size then ⟨m.slots.set i (some v)⟩
  else ⟨(padTo m.slots (i - m.slots.size)).push (some v)⟩

/-- The entries in increasing id order. -/
public def toList (m : IdMap β) : List (Nat × β) :=
  let step (acc : List (Nat × β) × Nat) (v? : Option β) :=
    (match v? with | some v => (acc.2, v) :: acc.1 | none => acc.1, acc.2 + 1)
  (m.slots.foldl step ([], 0)).1.reverse

public instance : GetElem? (IdMap β) Nat β (fun m i => (m.get? i).isSome) where
  getElem m i h := (m.get? i).get h
  getElem? m i := m.get? i

end IdMap

/-- `refs` with `n` more cells, each holding `v`. -/
def pushRefs {γ : Type} (v : γ) (refs : Array (IO.Ref γ)) : Nat → BaseIO (Array (IO.Ref γ))
  | 0 => return refs
  | n + 1 => do pushRefs v (refs.push (← IO.mkRef v)) n

/--
Values by key in buckets that are cells. A value shared between threads is copied on every update, so
in the runtime's shared state an insert adds to one bucket's cell, where a map would copy itself; only
a rehash, once the entries pass the buckets, makes a new array. The bucket count is a power of two.
-/
public structure BucketMap (α : Type) (β : Type) where
  buckets : Array (IO.Ref (List (α × β)))
  nonempty : 0 < buckets.size
  size : IO.Ref Nat

namespace BucketMap

variable {α β : Type} [BEq α] [Hashable α]

/-- `count` empty buckets, or one when `count` is zero. -/
def emptyBuckets (count : Nat) : BaseIO {a : Array (IO.Ref (List (α × β))) // 0 < a.size} := do
  let a ← pushRefs [] (.emptyWithCapacity count) (count - 1)
  let last ← IO.mkRef []
  return ⟨a.push last, by rw [Array.size_push]; exact Nat.zero_lt_succ _⟩

public def empty (count : Nat) : BaseIO (BucketMap α β) := do
  let ⟨buckets, nonempty⟩ ← emptyBuckets count
  return {buckets, nonempty, size := ← IO.mkRef 0}

def bucket (m : BucketMap α β) (k : α) : IO.Ref (List (α × β)) :=
  let i := Std.DHashMap.Internal.mkIdx m.buckets.size m.nonempty (hash k)
  m.buckets.uget i.1 i.2

public def find? (m : BucketMap α β) (k : α) : BaseIO (Option β) :=
  return (← (m.bucket k).get).lookup k

/--
Adds `k`, which must be missing. When the entries then pass the buckets, returns a map with twice the
buckets, which the caller puts in place of `m`.
-/
public def insert (m : BucketMap α β) (k : α) (v : β) : BaseIO (Option (BucketMap α β)) := do
  let size ← m.size.modifyGet fun n => (n + 1, n + 1)
  if size ≤ m.buckets.size then
    (m.bucket k).modify ((k, v) :: ·)
    return none
  let ⟨buckets, nonempty⟩ ← emptyBuckets (2 * m.buckets.size)
  let grown := {m with buckets, nonempty}
  for b in m.buckets do
    for (k', v') in ← b.get do (grown.bucket k').modify ((k', v') :: ·)
  (grown.bucket k).modify ((k, v) :: ·)
  return some grown

public def toList (m : BucketMap α β) : BaseIO (List (α × β)) :=
  m.buckets.foldlM (init := []) fun acc b => return (← b.get) ++ acc

end BucketMap

/--
Values by the ids of a counter, such as records', in chunks of cells that are made whole, for the same
reason as `BucketMap`: a value goes into its id's cell, and only an id past the last chunk makes a new
array.
-/
public structure RefChunks (β : Type) where
  chunkSize : Nat
  chunks : Array (Array (IO.Ref (Option β))) := #[]

namespace RefChunks

variable {β : Type}

def cell? (c : RefChunks β) (i : Nat) : Option (IO.Ref (Option β)) := do
  (← c.chunks[i / c.chunkSize]?)[i % c.chunkSize]?

public def get? (c : RefChunks β) (i : Nat) : BaseIO (Option β) := do
  let some cell := c.cell? i | return none
  cell.get

/--
Sets the value of `i`. When `i` is past the last chunk, returns the chunks up to `i`'s, which the
caller puts in place of `c`.
-/
public def set (c : RefChunks β) (i : Nat) (v : β) : BaseIO (Option (RefChunks β)) := do
  if let some cell := c.cell? i then
    cell.set (some v)
    return none
  let mut chunks := c.chunks
  for _ in List.replicate (i / c.chunkSize + 1 - c.chunks.size) () do
    chunks := chunks.push (← pushRefs none (.emptyWithCapacity c.chunkSize) c.chunkSize)
  let grown := {c with chunks}
  if let some cell := grown.cell? i then cell.set (some v)
  return some grown

/-- The entries in increasing id order. -/
public def toList (c : RefChunks β) : BaseIO (List (Nat × β)) := do
  let mut out := #[]
  let mut i := 0
  for chunk in c.chunks do
    for cell in chunk do
      if let some v ← cell.get then out := out.push (i, v)
      i := i + 1
  return out.toList

end RefChunks

/-- Orders the links on one held task by holder, then by the holder's record. -/
public def linkCmp (a b : Nat × RecId) : Ordering :=
  (compare a.1 b.1).then (compare a.2 b.2)

/--
The links on one held `.task` id: newest first, the order in which a search visits them, and as a
set, so that a hold records each link once.
-/
public structure Holders where
  links : List (Nat × RecId) := []
  members : Std.TreeSet (Nat × RecId) linkCmp := {}

/--
The joins by what a check's first search reaches: the keys on each join's stack, with the owner's key
of a join that outlives its owner without a task, whose fallback closes at that key; its joined
record; its joining task; and its owner. `untasked` are the joins with no task, whose lives a check
ends when they end. `through` is the first id not listed, since a table can gain joins without
`join`. An id stays listed after its join ends, except in `untasked`; readers skip it.
-/
public structure JoinIndex (κ : Type u) [BEq κ] [Hashable κ] where
  through : Nat := 0
  byKey : PersistentMap κ (Std.TreeSet JoinId) := {}
  byTarget : Std.TreeMap RecId (Std.TreeSet JoinId) := {}
  byScope : Std.TreeMap Nat (Std.TreeSet JoinId) := {}
  byOwner : Std.TreeMap RecId (Std.TreeSet JoinId) := {}
  untasked : Std.TreeSet JoinId := {}

/--
`kept` holds each task token's edges from finished lives: a done token can be held later, and its
edges then count again from the holder's key. `keptLinks` likewise holds, by holding token, the
`.task` ids that a token holds outside its record's present life: those of a finished life, and
those of a hold made while the life's work had ended, until the holder's entry moves them into the
life it joins (`reviveLinksM`). `holders` maps a held `.task` id to its holding tokens and their
records. A link stays after its holder ends, because a later hold of the holder makes it count again;
the readers say which tokens count. A check visits `joins` in the order of their ids, oldest first.
`keyHolders` holds, by the key of the holder's record, every token that has held a task, for a
check's first search; a held join counts from that key only through a link of the record's present
life (`holdCounts`).
-/
public structure Table (κ : Type u) (σ : Type v) [BEq κ] [Hashable κ] where
  reservations : PersistentMap κ RecId := {}
  records : Std.TreeMap RecId (WorkRecord κ) := {}
  live : PersistentMap κ (List RecId) := {}
  joins : Std.TreeMap JoinId (Join κ) := {}
  kept : Std.TreeMap Nat (List (Target κ σ)) := {}
  keptLinks : Std.TreeMap Nat (List Nat) := {}
  holders : Std.TreeMap Nat Holders := {}
  nextRecord : Nat := 1
  nextJoin : Nat := 0
  index : JoinIndex κ := {}
  keyHolders : PersistentMap κ (Std.TreeSet Nat) := {}

/--
The runtime subtracts `endedJoins` from its lock-free counter. It also ends the runtime life of each
record in `finished`, because a search can end a life before that record's own finish runs.
-/
public structure Update (κ : Type u) (σ : Type v) [BEq κ] [Hashable κ] (α : Type w) where
  table : Table κ σ
  value : α
  endedJoins : Nat := 0
  finished : List RecId := []

/-- Only the request that receives `reserved` runs the creation. -/
public inductive ReserveResult where
  | stored
  | reserved (record : RecId)
  | mustJoin (record : RecId)
  deriving BEq, Repr, Inhabited

/-- A transition's results besides the table, which the store instance holds. -/
public structure Outcome (α : Type) where
  value : α
  endedJoins : Nat := 0
  finished : List RecId := []
  /-- The edges, as source and token, of the cycles that a hold's check found and left to their edges' checks. -/
  left : List (RecId × Option Nat) := []

/--
The table's state, field by field: one read and one write per field. `none` is a missing entry. A
record is never removed, and its key and parent never change. An instance holds no rule of a
transition: it only reads and writes, branching at most on whether a row is present.
-/
public class TableStore (κ : outParam Type) (σ : outParam Type) [BEq κ] [Hashable κ] (m : Type → Type) where
  nextRecord : m RecId
  setNextRecord : RecId → m Unit
  nextJoin : m JoinId
  setNextJoin : JoinId → m Unit
  joins : m (Std.TreeMap JoinId (Join κ))
  setJoins : Std.TreeMap JoinId (Join κ) → m Unit
  index : m (JoinIndex κ)
  setIndex : JoinIndex κ → m Unit
  reservation? : κ → m (Option RecId)
  setReservation : κ → Option RecId → m Unit
  live? : κ → m (Option (List RecId))
  setLive : κ → Option (List RecId) → m Unit
  keyHolders? : κ → m (Option (Std.TreeSet Nat))
  setKeyHolders : κ → Option (Std.TreeSet Nat) → m Unit
  record? : RecId → m (Option (WorkRecord κ))
  finished? : RecId → m (Option Bool)
  key? : RecId → m (Option κ)
  /-- A missing record's job is `[]`. -/
  job : RecId → m (List Nat)
  /-- A missing record's links are `[]`. -/
  links : RecId → m (List (Nat × Nat))
  /-- Only for an id that `record?` reports missing. -/
  addRecord : RecId → WorkRecord κ → m Unit
  /-- The three record writes do nothing on a missing record. -/
  setFinished : RecId → Bool → m Unit
  setJob : RecId → List Nat → m Unit
  setLinks : RecId → List (Nat × Nat) → m Unit
  setLife : RecId → Nat → m Unit
  kept? : Nat → m (Option (List (Target κ σ)))
  setKept : Nat → Option (List (Target κ σ)) → m Unit
  keptLinks? : Nat → m (Option (List Nat))
  setKeptLinks : Nat → Option (List Nat) → m Unit
  holders? : Nat → m (Option Holders)
  setHolders : Nat → Option Holders → m Unit

variable {κ : Type} [BEq κ] [Hashable κ]
variable {σ : Type}

public instance : Inhabited (Table κ σ) := ⟨{}⟩

/-- The model's store: today's `Table`, each write an `insert` (`erase` for `none`). -/
public instance [Monad m] : TableStore κ σ (StateT (Table κ σ) m) where
  nextRecord := do return (← get).nextRecord
  setNextRecord r := modify fun t => {t with nextRecord := r}
  nextJoin := do return (← get).nextJoin
  setNextJoin j := modify fun t => {t with nextJoin := j}
  joins := do return (← get).joins
  setJoins js := modify fun t => {t with joins := js}
  index := do return (← get).index
  setIndex i := modify fun t => {t with index := i}
  reservation? k := do return (← get).reservations[k]?
  setReservation k v := modify fun t => {t with reservations := match v with
    | some r => t.reservations.insert k r
    | none => t.reservations.erase k}
  live? k := do return (← get).live[k]?
  setLive k v := modify fun t => {t with live := match v with
    | some rs => t.live.insert k rs
    | none => t.live.erase k}
  keyHolders? k := do return (← get).keyHolders[k]?
  setKeyHolders k v := modify fun t => {t with keyHolders := match v with
    | some hs => t.keyHolders.insert k hs
    | none => t.keyHolders.erase k}
  record? r := do return (← get).records[r]?
  finished? r := do return (← get).records[r]?.map (·.finished)
  key? r := do return (← get).records[r]?.map (·.key)
  job r := do return ((← get).records[r]?.map (·.job)).getD []
  links r := do return ((← get).records[r]?.map (·.links)).getD []
  addRecord r record := modify fun t => {t with records := t.records.insert r record}
  setFinished r b := modify fun t => {t with records := t.records.modify r ({· with finished := b})}
  setJob r js := modify fun t => {t with records := t.records.modify r ({· with job := js})}
  setLinks r ls := modify fun t => {t with records := t.records.modify r ({· with links := ls})}
  setLife r l := modify fun t => {t with records := t.records.modify r ({· with life := l})}
  kept? id := do return (← get).kept[id]?
  setKept id v := modify fun t => {t with kept := match v with
    | some ts => t.kept.insert id ts
    | none => t.kept.erase id}
  keptLinks? id := do return (← get).keptLinks[id]?
  setKeptLinks id v := modify fun t => {t with keptLinks := match v with
    | some ids => t.keptLinks.insert id ids
    | none => t.keptLinks.erase id}
  holders? id := do return (← get).holders[id]?
  setHolders id v := modify fun t => {t with holders := match v with
    | some hs => t.holders.insert id hs
    | none => t.holders.erase id}

/--
A key's cells. `counts` is the runtime's reservations made and joins accepted for the key
(`reservationCounts`); it is not part of `Table`, and no transition reads it.
-/
public structure KeyCells where
  reservation : IO.Ref (Option RecId)
  live : IO.Ref (Option (List RecId))
  keyHolders : IO.Ref (Option (Std.TreeSet Nat))
  counts : IO.Ref (Nat × Nat)

public def KeyCells.new : BaseIO KeyCells := return {
  reservation := ← IO.mkRef none, live := ← IO.mkRef none, keyHolders := ← IO.mkRef none,
  counts := ← IO.mkRef (0, 0)}

variable {ω : Type}

/--
A record's cells; its key, parent and parent's life never change. `work` is the runtime's work of the
record, which no transition reads, kept here so that a reserve adds the record in one place.
-/
public structure RecordCells (κ : Type) (ω : Type) where
  key : κ
  parent? : Option RecId
  parentLife : Nat
  finished : IO.Ref Bool
  job : IO.Ref (List Nat)
  links : IO.Ref (List (Nat × Nat))
  life : IO.Ref Nat
  work : IO.Ref (Option ω)

public def RecordCells.new (record : WorkRecord κ) : BaseIO (RecordCells κ ω) := return {
  key := record.key, parent? := record.parent?, parentLife := record.parentLife,
  finished := ← IO.mkRef record.finished, job := ← IO.mkRef record.job, links := ← IO.mkRef record.links,
  life := ← IO.mkRef record.life, work := ← IO.mkRef none}

public def RecordCells.read (c : RecordCells κ ω) : BaseIO (WorkRecord κ) := return {
  key := c.key, parent? := c.parent?, finished := ← c.finished.get, job := ← c.job.get,
  links := ← c.links.get, life := ← c.life.get, parentLife := c.parentLife}

/-- A `.task` token's cells. -/
public structure TokenCells (κ : Type) (σ : Type) where
  kept : IO.Ref (Option (List (Target κ σ)))
  keptLinks : IO.Ref (Option (List Nat))
  holders : IO.Ref (Option Holders)

public def TokenCells.new : BaseIO (TokenCells κ σ) := return {
  kept := ← IO.mkRef none, keptLinks := ← IO.mkRef none, holders := ← IO.mkRef none}

/--
The runtime's table. Each key, record and `.task` token has its own cells, found through maps whose
entries are cells too, so that a write under the runtime's lock sets cells and leaves the table object
as it was, and the runtime does not put it back into its shared state. Only a rehash of `keys` or
`tokens`, a new chunk of `records`, and a join's `joins`, `index` and `nextJoin` make a new object. A
map gains an entry only when a key, record or token first gets a value, and never loses one; a cell
holding `none` is a missing entry of `Table`. `ω` is the runtime's work of a record.
-/
public structure CellTable (κ : Type) (σ : Type) (ω : Type) [BEq κ] [Hashable κ] where
  keys : BucketMap κ KeyCells
  records : RefChunks (RecordCells κ ω)
  tokens : BucketMap Nat (TokenCells κ σ)
  joins : Std.TreeMap JoinId (Join κ) := {}
  index : JoinIndex κ := {}
  nextRecord : IO.Ref RecId
  nextJoin : JoinId := 0

namespace CellTable

/-- An empty table with `buckets`, a power of two, for keys and for tokens, and `chunk` records per chunk. -/
public def empty (buckets : Nat := 1024) (chunk : Nat := 4096) : BaseIO (CellTable κ σ ω) := return {
  keys := ← BucketMap.empty buckets, records := {chunkSize := chunk}, tokens := ← BucketMap.empty buckets,
  nextRecord := ← IO.mkRef 1}

/-- The key's cells, made and added at the key's first value. -/
public def keyCells (k : κ) : StateT (CellTable κ σ ω) BaseIO KeyCells := do
  let c ← get
  if let some cells ← c.keys.find? k then return cells
  let cells ← KeyCells.new
  if let some keys ← c.keys.insert k cells then set {c with keys}
  return cells

public def tokenCells (id : Nat) : StateT (CellTable κ σ ω) BaseIO (TokenCells κ σ) := do
  let c ← get
  if let some cells ← c.tokens.find? id then return cells
  let cells ← TokenCells.new
  if let some tokens ← c.tokens.insert id cells then set {c with tokens}
  return cells

/-- The runtime's work of the record `r`. -/
public def work? (c : CellTable κ σ ω) (r : RecId) : BaseIO (Option ω) := do
  let some cells ← c.records.get? r | return none
  cells.work.get

/-- Sets the runtime's work of the record `r`, which the table has. -/
public def setWork (c : CellTable κ σ ω) (r : RecId) (w : ω) : BaseIO Unit := do
  if let some cells ← c.records.get? r then cells.work.set (some w)

end CellTable

/-- The runtime's store: each write sets one cell, adding a key's, record's or token's cells at its first value. -/
public instance : TableStore κ σ (StateT (CellTable κ σ ω) BaseIO) where
  nextRecord := do (← get).nextRecord.get
  setNextRecord r := do (← get).nextRecord.set r
  nextJoin := do return (← get).nextJoin
  setNextJoin j := modify fun c => {c with nextJoin := j}
  joins := do return (← get).joins
  setJoins js := modify fun c => {c with joins := js}
  index := do return (← get).index
  setIndex i := modify fun c => {c with index := i}
  reservation? k := do
    let some cells ← (← get).keys.find? k | return none
    cells.reservation.get
  setReservation k v := do
    match v with
    | some _ => (← CellTable.keyCells k).reservation.set v
    | none => if let some cells ← (← get).keys.find? k then cells.reservation.set none
  live? k := do
    let some cells ← (← get).keys.find? k | return none
    cells.live.get
  setLive k v := do
    match v with
    | some _ => (← CellTable.keyCells k).live.set v
    | none => if let some cells ← (← get).keys.find? k then cells.live.set none
  keyHolders? k := do
    let some cells ← (← get).keys.find? k | return none
    cells.keyHolders.get
  setKeyHolders k v := do
    match v with
    | some _ => (← CellTable.keyCells k).keyHolders.set v
    | none => if let some cells ← (← get).keys.find? k then cells.keyHolders.set none
  record? r := do
    let some cells ← (← get).records.get? r | return none
    some <$> cells.read
  finished? r := do
    let some cells ← (← get).records.get? r | return none
    some <$> cells.finished.get
  key? r := do return (← (← get).records.get? r).map (·.key)
  job r := do
    let some cells ← (← get).records.get? r | return []
    cells.job.get
  links r := do
    let some cells ← (← get).records.get? r | return []
    cells.links.get
  addRecord r record := do
    let c ← get
    if let some records ← c.records.set r (← RecordCells.new record) then set {c with records}
  setFinished r b := do
    if let some cells ← (← get).records.get? r then cells.finished.set b
  setJob r js := do
    if let some cells ← (← get).records.get? r then cells.job.set js
  setLinks r ls := do
    if let some cells ← (← get).records.get? r then cells.links.set ls
  setLife r l := do
    if let some cells ← (← get).records.get? r then cells.life.set l
  kept? id := do
    let some cells ← (← get).tokens.find? id | return none
    cells.kept.get
  setKept id v := do
    match v with
    | some _ => (← CellTable.tokenCells id).kept.set v
    | none => if let some cells ← (← get).tokens.find? id then cells.kept.set none
  keptLinks? id := do
    let some cells ← (← get).tokens.find? id | return none
    cells.keptLinks.get
  setKeptLinks id v := do
    match v with
    | some _ => (← CellTable.tokenCells id).keptLinks.set v
    | none => if let some cells ← (← get).tokens.find? id then cells.keptLinks.set none
  holders? id := do
    let some cells ← (← get).tokens.find? id | return none
    cells.holders.get
  setHolders id v := do
    match v with
    | some _ => (← CellTable.tokenCells id).holders.set v
    | none => if let some cells ← (← get).tokens.find? id then cells.holders.set none

namespace CellTable

/--
Fresh cells holding `t`, with `buckets` and `chunk` as `empty` takes them; nothing is shared with `t` or
with another `CellTable`.
-/
public def ofTable (t : Table κ σ) (buckets chunk : Nat) : BaseIO (CellTable κ σ ω) := do
  let fill : StateT (CellTable κ σ ω) BaseIO Unit := do
    for (k, r) in t.reservations.toArray do TableStore.setReservation k (some r)
    for (k, rs) in t.live.toArray do TableStore.setLive k (some rs)
    for (k, hs) in t.keyHolders.toArray do TableStore.setKeyHolders k (some hs)
    for (r, record) in t.records do TableStore.addRecord r record
    for (id, ts) in t.kept do TableStore.setKept id (some ts)
    for (id, ids) in t.keptLinks do TableStore.setKeptLinks id (some ids)
    for (id, hs) in t.holders do TableStore.setHolders id (some hs)
  let ((), c) ← fill.run (← empty buckets chunk)
  c.nextRecord.set t.nextRecord
  return {c with joins := t.joins, index := t.index, nextJoin := t.nextJoin}

/-- The state as a `Table`: an entry for each cell holding `some`, and every record. -/
public def toTable (c : CellTable κ σ ω) : BaseIO (Table κ σ) := do
  let mut t : Table κ σ := {
    joins := c.joins, index := c.index, nextRecord := ← c.nextRecord.get, nextJoin := c.nextJoin}
  for (k, cells) in ← c.keys.toList do
    if let some r ← cells.reservation.get then t := {t with reservations := t.reservations.insert k r}
    if let some rs ← cells.live.get then t := {t with live := t.live.insert k rs}
    if let some hs ← cells.keyHolders.get then t := {t with keyHolders := t.keyHolders.insert k hs}
  for (r, cells) in ← c.records.toList do
    t := {t with records := t.records.insert r (← cells.read)}
  for (id, cells) in ← c.tokens.toList do
    if let some ts ← cells.kept.get then t := {t with kept := t.kept.insert id ts}
    if let some ids ← cells.keptLinks.get then t := {t with keptLinks := t.keptLinks.insert id ids}
    if let some hs ← cells.holders.get then t := {t with holders := t.holders.insert id hs}
  return t

end CellTable

/-- What the runtime does under the same lock after a hold: raise the counter, then maybe search. -/
public structure HoldResult where
  resumed : Nat
  check : Bool
  deriving BEq, Repr, Inhabited

/--
What a hold, an inner job or a published job made count, so that a check looks only for cycles
through it. `tokens` became reachable: held, revived, or published as a job or an inner job; the
records in `records` have tasks whose own edges and links count again; `joins` count again. With
`holds`, new holds make the held joins count from the keys of the tasks above them.
-/
public structure Fresh where
  tokens : List Nat := []
  records : List RecId := []
  holds : Bool := false
  joins : List JoinId := []
  /--
  A hold's or an inner job's own links, as (holder, held) pairs: the links that it made. Such a check, and a move's
  (`moved`), reports a cycle only when one of its steps counts only through its own change (`links`, `moved` and
  `revived`), and leaves any other to the check of the edge that closes it. Empty for every other check, which reports
  each cycle that it finds.
  -/
  links : List (Nat × Nat) := []
  /--
  A move's own links: the holder's kept links that its entry brought into its record's present life. Without the move
  they are kept links again, which lead on from the holder's token node but do not count.
  -/
  moved : List (Nat × Nat) := []
  /-- The tasks that count only through `links`: those at and below the held ones that did not count before. -/
  revived : List Nat := []
  /--
  The tasks of `revived` whose edges count without `links`: through their record's creation while it runs, or its job
  while the job runs and holds them.
  -/
  liveEdges : List Nat := []

section Transitions
variable {n : Type → Type} [Monad n] [TableStore κ σ n]

def activeM (r : RecId) : n Bool :=
  return (← TableStore.finished? r).any (!·)

/-- Lists a join under the keys, record, task and owner that a check's first search can reach. -/
def indexJoinM (id : JoinId) (j : Join κ) : n Unit := do
  let add (m : Std.TreeMap Nat (Std.TreeSet JoinId)) (a : Nat) := m.insert a ((m.getD a {}).insert id)
  let ownerKey? ← match j.owner? with
    | some r => TableStore.key? r
    | none => pure none
  let fallbackKey? := if j.outlivesOwner && j.scope?.isNone then ownerKey? else none
  let index ← TableStore.index
  let byKey := (fallbackKey?.toList ++ j.stack).foldl (init := index.byKey) fun byKey k =>
    byKey.insert k ((byKey.getD k {}).insert id)
  TableStore.setIndex {index with
    through := max index.through (id + 1)
    byKey := byKey
    byTarget := add index.byTarget j.target
    byScope := (j.scope?.map (add index.byScope)).getD index.byScope
    byOwner := (j.owner?.map (add index.byOwner)).getD index.byOwner
    untasked := if j.scope?.isNone then index.untasked.insert id else index.untasked}

/-- Lists the joins that the table gained without `join`, as a decoded table's. -/
def indexedM : n Unit := do
  let start := (← TableStore.index).through
  let next ← TableStore.nextJoin
  if next ≤ start then return
  let joins ← TableStore.joins
  for i in List.range (next - start) do
    if let some j := joins[start + i]? then indexJoinM (start + i) j
  let index ← TableStore.index
  TableStore.setIndex {index with through := max index.through next}

/-- The store is read under the same lock, so a stale snapshot cannot cause a second creation. -/
public def reserveM (key : κ) (inStore : Bool) (parent? : Option RecId) : n (Outcome ReserveResult) := do
  if inStore then return {value := .stored}
  if let some r ← TableStore.reservation? key then return {value := .mustJoin r}
  let r ← TableStore.nextRecord
  TableStore.setNextRecord (r + 1)
  let parentLife ← match parent? with
    | some p => do
      let record? ← TableStore.record? p
      pure ((record?.map (·.life)).getD 0)
    | none => pure 0
  TableStore.addRecord r {key := key, parent? := parent?, parentLife := parentLife}
  TableStore.setLive key (some (r :: ((← TableStore.live? key).getD [])))
  TableStore.setReservation key (some r)
  return {value := .reserved r}

def releaseM (key : κ) (r : RecId) : n Unit := do
  if (← TableStore.reservation? key) == some r then TableStore.setReservation key none

/--
The store insert precedes this release, so no request can miss both job and reservation. The
record keeps the job's token so that a search reaches the work behind a returned job.
-/
public def completeM (key : κ) (r : RecId) (job : List Nat := []) : n Unit := do
  if (← TableStore.key? r).isSome then TableStore.setJob r job
  releaseM key r

/--
Failure permits a new attempt but does not disconnect work that this creation started. It ends every
join of the record, held or kept by the fallback too, in this step: each joiner then gets the failure and
awaits nothing more from it, and a check before the failure is published must not count those joins.
-/
public def failM (key : κ) (r : RecId) : n (Outcome Unit) := do
  releaseM key r
  indexedM
  let index ← TableStore.index
  let mut joins ← TableStore.joins
  let mut untasked := index.untasked
  let mut ended := 0
  for id in index.byTarget.getD r {} do
    let some j := joins[id]? | continue
    joins := joins.erase id
    untasked := untasked.erase id
    if j.counted then ended := ended + 1
  TableStore.setJoins joins
  TableStore.setIndex {index with untasked}
  return {value := (), endedJoins := ended}

/-- Only the first finish of a life debits exact-scope joins; joins that can outlive it stay marked. -/
public def finishRecordM (r : RecId) : n (Outcome Unit) := do
  indexedM
  let some record ← TableStore.record? r | return {value := ()}
  if record.finished then return {value := ()}
  let index ← TableStore.index
  let mut joins ← TableStore.joins
  let mut untasked := index.untasked
  let mut ended := 0
  for id in index.byOwner.getD r {} do
    let some j := joins[id]? | continue
    if j.outlivesOwner then
      joins := joins.insert id {j with ownerEnded := true}
    else
      joins := joins.erase id
      untasked := untasked.erase id
      if j.counted then ended := ended + 1
  -- `hold` records each link once, in a live record's links or in `keptLinks`, never in both.
  for (holder, held) in record.links do
    TableStore.setKeptLinks holder (some (held :: ((← TableStore.keptLinks? holder).getD [])))
  TableStore.setFinished r true
  TableStore.setLinks r []
  TableStore.setLive record.key (some (((← TableStore.live? record.key).getD []).filter (· != r)))
  TableStore.setJoins joins
  TableStore.setIndex {index with untasked}
  return {value := (), endedJoins := ended, finished := [r]}

/--
Called after every finish of `r`, with that life's edges that carry a task token: the record's next
life starts with none of them, but a later hold of a token makes its edges count again.
-/
public def keepEdgesM (_r : RecId) (edges : List (Nat × Target κ σ)) : n Unit := do
  for (token, target) in edges do
    TableStore.setKept token (some (target :: ((← TableStore.kept? token).getD [])))

/-- A dormant join whose owner life ended leaves the counter until a first hold resumes it. -/
public def suspendDormantM (joinLife : JoinId → n JoinLife) (r : RecId) : n (Outcome Unit) := do
  indexedM
  let index ← TableStore.index
  let mut joins ← TableStore.joins
  let mut ended := 0
  for id in index.byOwner.getD r {} do
    let some j := joins[id]? | continue
    if j.counted && j.ownerEnded then
      if (← joinLife id) == .dormant then
        joins := joins.insert id {j with counted := false}
        ended := ended + 1
  TableStore.setJoins joins
  return {value := (), endedJoins := ended}

/-- The runtime raises the counter by the returned count before checking the resumed joins. -/
public def resumeJoinsM (ids : List JoinId) : n (Outcome Nat) := do
  let mut joins ← TableStore.joins
  let mut resumed := 0
  for id in ids do
    if let some j := joins[id]? then
      if !j.counted then
        joins := joins.insert id {j with counted := true}
        resumed := resumed + 1
  TableStore.setJoins joins
  return {value := resumed}

/--
A hold makes the held tasks' joins and edges count from the holder's key. The runtime raises the
counter by `resumed` and then searches when `check` is set: a holder of another record, or revived
joins, can make a key count that did not count before. A holder whose record has finished, or whose
caller found that record's work ended (`keep`), keeps its links in `keptLinks` until its entry moves
them into the life it joins (`reviveLinksM`).
-/
public def holdM (holder : Nat) (holderRecord : RecId) (held : List (Nat × RecId))
    (revived : List JoinId) (keep := false) : n (Outcome HoldResult) := do
  let link := (holder, holderRecord)
  let mut fresh : List Nat := []
  for (id, _) in held do
    let up := (← TableStore.holders? id).getD {}
    unless up.members.contains link do
      TableStore.setHolders id (some {links := link :: up.links, members := up.members.insert link})
      fresh := id :: fresh
  unless fresh.isEmpty do
    if let some record ← TableStore.record? holderRecord then
      if record.finished || keep then
        TableStore.setKeptLinks holder (some (fresh ++ ((← TableStore.keptLinks? holder).getD [])))
      else
        TableStore.setLinks holderRecord (fresh.map (holder, ·) ++ record.links)
      let keyed := (← TableStore.keyHolders? record.key).getD {}
      unless keyed.contains holder do
        TableStore.setKeyHolders record.key (some (keyed.insert holder))
  let u ← resumeJoinsM revived
  return {value := {resumed := u.value, check := !revived.isEmpty || held.any (·.2 != holderRecord)}}

/--
Removes the holder's links to `held`, which then stop counting from the holder's key. The runtime
keeps the links of a holder that ended and removes only a rejected hold's.
-/
public def unlinkM (holder : Nat) (held : List Nat) : n Unit := do
  for id in held do
    let up := (← TableStore.holders? id).getD {}
    let mine := up.links.filter (·.1 == holder)
    for (_, r) in mine do
      if (← TableStore.key? r).isSome then
        TableStore.setLinks r ((← TableStore.links r).filter (· != (holder, id)))
    let rest : Holders := {
      links := up.links.filter (·.1 != holder)
      members := mine.foldl (init := up.members) fun members link => members.erase link}
    TableStore.setHolders id (if rest.links.isEmpty then none else some rest)
    let ids := ((← TableStore.keptLinks? holder).getD []).filter (· != id)
    TableStore.setKeptLinks holder (if ids.isEmpty then none else some ids)

/-- A queued raw task can enter through `toFn` after its captured record's previous life ended. -/
public def reviveM (r : RecId) : n Unit := do
  let some record ← TableStore.record? r | return
  if record.finished then
    TableStore.setFinished r false
    TableStore.setLife r (record.life + 1)
    TableStore.setLive record.key (some (r :: ((← TableStore.live? record.key).getD [])))

/--
At the holder's entry into `r`'s present life, its links kept from the hold or from an ended life become links of that
life; links that others kept stay.
-/
public def reviveLinksM (holder : Nat) (r : RecId) : n Unit := do
  let ids := (← TableStore.keptLinks? holder).getD []
  if ids.isEmpty then return
  TableStore.setLinks r (ids.map (holder, ·) ++ (← TableStore.links r))
  TableStore.setKeptLinks holder none

/-- A root join has no record whose finish could end it; uncounted rows have no counter share. -/
public def endJoinM (id : JoinId) : n (Outcome Unit) := do
  let joins ← TableStore.joins
  let some j := joins[id]? | return {value := ()}
  TableStore.setJoins (joins.erase id)
  let index ← TableStore.index
  TableStore.setIndex {index with untasked := index.untasked.erase id}
  return {value := (), endedJoins := if j.counted then 1 else 0}

end Transitions

def Outcome.toUpdate (o : Outcome α) (table : Table κ σ) : Update κ σ α :=
  {table, value := o.value, endedJoins := o.endedJoins, finished := o.finished}

/-- Runs a transition on a `Table`, through the model's store. -/
def runPure (x : StateT (Table κ σ) Id (Outcome α)) (table : Table κ σ) : Update κ σ α :=
  let (o, t) := Id.run (x.run table)
  o.toUpdate t

def execPure (x : StateT (Table κ σ) Id Unit) (table : Table κ σ) : Table κ σ :=
  (Id.run (x.run table)).2

public def reserve (table : Table κ σ) (key : κ) (inStore : Bool) (parent? : Option RecId) :
    Update κ σ ReserveResult :=
  runPure (reserveM key inStore parent?) table

public def complete (table : Table κ σ) (key : κ) (r : RecId) (job : List Nat := []) : Table κ σ :=
  execPure (completeM key r job) table

public def fail (table : Table κ σ) (key : κ) (r : RecId) : Update κ σ Unit :=
  runPure (failM key r) table

public def finishRecord (table : Table κ σ) (r : RecId) : Update κ σ Unit :=
  runPure (finishRecordM r) table

public def keepEdges (table : Table κ σ) (r : RecId) (edges : List (Nat × Target κ σ)) : Table κ σ :=
  execPure (keepEdgesM r edges) table

public def suspendDormant [Monad m] (joinLife : JoinId → m JoinLife) (table : Table κ σ)
    (r : RecId) : m (Update κ σ Unit) := do
  let (o, t) ← (suspendDormantM (n := StateT (Table κ σ) m) (fun id => StateT.lift (joinLife id)) r).run table
  return o.toUpdate t

public def resumeJoins (table : Table κ σ) (ids : List JoinId) : Update κ σ Nat :=
  runPure (resumeJoinsM ids) table

public def hold (table : Table κ σ) (holder : Nat) (holderRecord : RecId) (held : List (Nat × RecId))
    (revived : List JoinId) : Update κ σ HoldResult :=
  runPure (holdM holder holderRecord held revived) table

public def unlink (table : Table κ σ) (holder : Nat) (held : List Nat) : Table κ σ :=
  execPure (unlinkM holder held) table

public def revive (table : Table κ σ) (r : RecId) : Table κ σ :=
  execPure (reviveM r) table

public def endJoin (table : Table κ σ) (id : JoinId) : Update κ σ Unit :=
  runPure (endJoinM id) table

/--
The runtime's readers, and the table's fields through the store. A check reads each record's edges
and each token once, because its searches meet them many times; a found cycle's recheck reads them
again, because lock-free work changes them.
-/
structure Readers (m : Type → Type) (κ σ : Type) [BEq κ] [Hashable κ] where
  edges : RecId → m (List (Target κ σ × Option Nat))
  ended : RecId → m Bool
  jobEnded : RecId → m Bool
  snapEnded : σ → m Bool
  snapId : σ → Nat
  snapTokens : σ → List Nat
  joinLife : JoinId → m JoinLife
  token : Nat → m (Option TokenView)
  /-- The runtime's current edges and tokens, for a recheck. -/
  edgesNow : RecId → m (List (Target κ σ × Option Nat))
  tokenNow : Nat → m (Option TokenView)
  /-- Drops what the check has read, once a recheck saw it change. -/
  forget : m Unit
  active : RecId → m Bool
  key? : RecId → m (Option κ)
  job : RecId → m (List Nat)
  links : RecId → m (List (Nat × Nat))
  live : κ → m (List RecId)
  keyHolders : κ → m (Std.TreeSet Nat)
  holders : Nat → m Holders
  kept : Nat → m (List (Target κ σ))
  keptLinks : Nat → m (List Nat)
  life : RecId → m Nat
  joins : m (Std.TreeMap JoinId (Join κ))
  index : m (JoinIndex κ)
  finishRecord : RecId → m (Outcome Unit)
  endJoin : JoinId → m (Outcome Unit)
  indexed : m Unit
  /-- Holder keys count through their record's present life; off, by key in any life (a control's mutation). -/
  holdersByLife : Bool

/--
The readers without what a check's own change made count (`Fresh.links`, `Fresh.moved`, `Fresh.revived`): a hold's or
inner job's links neither count nor lead to the held tasks, and an inner job that they published is not in its
holder's closure; a move's links are kept links again; and a task that counts only through the links is not live and
has no edge, unless its record's work keeps its edges counting (`Fresh.liveEdges`).
-/
def Readers.without [Monad m] (R : Readers m κ σ) (f : Fresh) : Readers m κ σ := {R with
  edges := fun r => do
    return (← R.edges r).filter fun (_, token?) =>
      !token?.any fun t => f.revived.contains t && !f.liveEdges.contains t
  links := fun r => do return (← R.links r).filter fun link => !f.links.contains link && !f.moved.contains link
  keptLinks := fun token => do
    let kept := (← R.keptLinks token).filter fun held => !f.links.contains (token, held)
    return kept ++ f.moved.filterMap fun (holder, held) => if holder == token then some held else none
  token := fun id => do
    if f.revived.contains id then return none
    return (← R.token id).map fun view => {view with inner := view.inner.filter fun t => !f.links.contains (id, t)}}

/-- What one check has read of the runtime's edges and tokens. -/
structure Reads (κ σ : Type) where
  edges : Std.HashMap RecId (List (Target κ σ × Option Nat)) := {}
  tokens : Std.HashMap Nat (Option TokenView) := {}

def checkReaders {n : Type → Type} [Monad n] [TableStore κ σ n]
    (readEdges : RecId → n (List (Target κ σ × Option Nat)))
    (ended jobEnded : RecId → n Bool) (snapEnded : σ → n Bool) (snapId : σ → Nat)
    (snapTokens : σ → List Nat) (joinLife : JoinId → n JoinLife) (readToken : Nat → n (Option TokenView))
    (holdersByLife := true) : Readers (StateT (Reads κ σ) n) κ σ where
  holdersByLife := holdersByLife
  edges r := do
    if let some es := (← get).edges[r]? then return es
    let es ← StateT.lift (readEdges r)
    modify fun reads => {reads with edges := reads.edges.insert r es}
    return es
  ended r := StateT.lift (ended r)
  jobEnded r := StateT.lift (jobEnded r)
  snapEnded s := StateT.lift (snapEnded s)
  snapId := snapId
  snapTokens := snapTokens
  joinLife id := StateT.lift (joinLife id)
  token id := do
    if let some view := (← get).tokens[id]? then return view
    let view ← StateT.lift (readToken id)
    modify fun reads => {reads with tokens := reads.tokens.insert id view}
    return view
  edgesNow r := StateT.lift (readEdges r)
  tokenNow id := StateT.lift (readToken id)
  forget := set ({} : Reads κ σ)
  active r := StateT.lift (activeM r)
  key? r := StateT.lift (TableStore.key? r)
  job r := StateT.lift (TableStore.job r)
  links r := StateT.lift (TableStore.links r)
  live k := StateT.lift do return (← TableStore.live? k).getD []
  keyHolders k := StateT.lift do return (← TableStore.keyHolders? k).getD {}
  holders id := StateT.lift do return (← TableStore.holders? id).getD {}
  kept id := StateT.lift do return (← TableStore.kept? id).getD []
  keptLinks id := StateT.lift do return (← TableStore.keptLinks? id).getD []
  life r := StateT.lift do return ((← TableStore.record? r).map (·.life)).getD 0
  joins := StateT.lift TableStore.joins
  index := StateT.lift TableStore.index
  finishRecord r := StateT.lift (finishRecordM r)
  endJoin id := StateT.lift (endJoinM id)
  indexed := StateT.lift indexedM

def liveToken [Monad m] (R : Readers m κ σ) (id : Nat) : m (Option TokenView) := do
  match ← R.token id with
  | some view => return if view.live then some view else none
  | none => return none

/-- Living tokens reached from `roots` through inputs and resolved inners, roots included. -/
partial def closure [Monad m] (R : Readers m κ σ) (todo : List Nat) (seen : Std.HashSet Nat)
    (out : Array (Nat × TokenView)) : m (Array (Nat × TokenView)) := do
  match todo with
  | [] => return out
  | id :: rest =>
    if seen.contains id then return ← closure R rest seen out
    let seen := seen.insert id
    match ← liveToken R id with
    | none => closure R rest seen out
    | some view => closure R (view.inputs ++ view.inner ++ rest) seen (out.push (id, view))

/--
A record counts while its present life is unfinished and work of that life runs, as `jobEnded` reads it, whatever
its shares: the one test for a join's stack and holder keys, the search's record visits and `retireEnded`.
-/
def recordCounts [Monad m] (R : Readers m κ σ) (r : RecId) : m Bool := do
  return (← R.active r) && !(← R.jobEnded r)

/-- Whether `holder`'s link to `held` in `record` counts: a link of the record's present life, while it counts. -/
def holdCounts [Monad m] (R : Readers m κ σ) (holder held : Nat) (record : RecId) : m Bool := do
  return !R.holdersByLife || (← R.links record).contains (holder, held) && (← recordCounts R record)

/--
Records of the living holders above the tokens in `todo`, transitively, through the up links, each through a link
that counts (`holdCounts`), since `finishRecordM` keeps an ended life's links apart.
-/
partial def holderChain [Monad m] (R : Readers m κ σ) (todo : List Nat)
    (seen : Std.HashSet Nat) (out : Array RecId) : m (Array RecId) := do
  match todo with
  | [] => return out
  | id :: rest =>
    if seen.contains id then return ← holderChain R rest seen out
    let mut next := rest
    let mut out := out
    for (holder, record) in (← R.holders id).links do
      if (← liveToken R holder).isSome then
        next := holder :: next
        if ← holdCounts R holder id record then out := out.push record
    holderChain R next (seen.insert id) out

/--
Whether `key` counts as a stack key of `j`: through the record and life in `stackLives` that made its edge, while that
record is in that life and counts, so a later life or another attempt of the key does not bring the edge back. A join
without stamps counts a key of its stack while one of the key's records counts.
-/
def stackKeyCounts [Monad m] (R : Readers m κ σ) (j : Join κ) (key : κ) : m Bool := do
  if j.stackLives.isEmpty then return j.stack.contains key && (← (← R.live key).anyM (recordCounts R))
  ((j.stack.drop 1).zip j.stackLives |>.filter (·.1 == key)).anyM fun (_, r, life) => do
    return (← R.life r) == life && (← recordCounts R r)

/--
The joined key always counts, and a fallback keeps the owner's key. Holder keys count as `holderChain` gives them, and
other stack keys as `stackKeyCounts` does.
-/
def joinStack [Monad m] (R : Readers m κ σ) (j : Join κ) (fallback : Bool) :
    m (List κ × List κ) := do
  let some joinedKey ← R.key? j.target | return ([], [])
  let holders ← match j.scope? with
    | none => pure #[]
    | some scope => holderChain R [scope] {} #[]
  let ownerKey? ← match fallback, j.owner? with
    | true, some r => R.key? r
    | _, _ => pure none
  let pinned := (joinedKey :: ownerKey?.toList).eraseDups
  let holderKeys ← holders.toList.filterMapM R.key?
  let mut rest : Array κ := #[]
  let mut seen : Std.HashSet κ := {}
  for key in holderKeys do
    if seen.contains key || pinned.contains key then continue
    if !R.holdersByLife then
      unless ← (← R.live key).anyM (recordCounts R) do continue
    rest := rest.push key
    seen := seen.insert key
  for key in j.stack do
    if seen.contains key || pinned.contains key then continue
    unless ← stackKeyCounts R j key do continue
    rest := rest.push key
    seen := seen.insert key
  return (pinned ++ rest.toList, pinned)

def closingRecords [Monad m] (R : Readers m κ σ) (pinned : List κ) (key : κ) : m (List RecId) :=
  if pinned.contains key then pure [] else R.live key

/--
A record node follows the record's current edges, its created job's token closure and the tasks
that its tokens hold. A token node follows only that token's edges and holds and, for a snapshot or
job closure, its record's creation edges.
-/
structure Node where
  record : RecId
  token? : Option Nat := none
  creation : Bool := false
  deriving BEq, Hashable

inductive Witness (κ σ : Type) where
  | edge (source : RecId) (token? : Option Nat) (target : Target κ σ)
  | kept (token : Nat) (target : Target κ σ)
  | job (record : RecId) (token : Nat)
  | hold (holder : Nat) (held : Nat)

def Witness.target? : Witness κ σ → Option (Target κ σ)
  | .edge _ _ target | .kept _ target => some target
  | .job .. | .hold .. => none

def Witness.isHold : Witness κ σ → Bool
  | .hold .. => true
  | _ => false

def Witness.edgeSource? : Witness κ σ → Option (RecId × Option Nat)
  | .edge source token? _ => some (source, token?)
  | _ => none

/-- The edge that a non-root join's owner made into the joined key from the joining work. -/
structure OwnEdge (κ : Type) where
  joined : κ
  owner : RecId
  scope? : Option Nat

def OwnEdge.closes (own : OwnEdge κ) (witness : Witness κ σ) (k : κ) : Bool :=
  match witness with
  | .edge source token? _ => k == own.joined && source == own.owner && token? == own.scope?
  | .kept token _ => k == own.joined && own.scope? == some token
  | .job .. | .hold .. => false

/-- `goal?` is the node where a search met its goal, whose other edges a check can still read. -/
structure Found (κ σ : Type) where
  path : List RecId
  /-- The node of each record in `path`: a record node, or a token node that a closure reached. -/
  nodes : List Node := []
  edges : List (Witness κ σ)
  closing? : Option κ := none
  goal? : Option Node := none
  /-- With a checked edge, the number of `path`'s records before that edge's target. -/
  checked? : Option Nat := none

/-- Searches must report a finished life even when its own finish map has not run yet. -/
structure Progress where
  debit : Nat := 0
  finished : List RecId := []
  left : List (RecId × Option Nat) := []
  deriving Inhabited

def Progress.apply (p : Progress) (u : Outcome α) : Progress :=
  {p with debit := p.debit + u.endedJoins, finished := u.finished ++ p.finished}

def sameTarget (snapId : σ → Nat) : Target κ σ → Target κ σ → Bool
  | .key a, .key b => a == b
  | .snapshot a, .snapshot b => snapId a == snapId b
  | _, _ => false

def nodeEdges [Monad m] (R : Readers m κ σ) (node : Node) :
    m (List (Witness κ σ × Target κ σ)) := do
  let current ← R.edges node.record
  match node.token? with
  | none => return current.map fun (target, token?) => (.edge node.record token? target, target)
  | some token =>
    let kept : List (Witness κ σ × Target κ σ) ← if (← liveToken R token).isSome then
        (fun ts => ts.map fun target => (.kept token target, target)) <$> R.kept token
      else pure []
    let creationLive ← if node.creation then R.active node.record else pure false
    let own := current.filterMap fun (target, token?) =>
      if token? == some token || (creationLive && token?.isNone) then
        some (.edge node.record token? target, target)
      else none
    return kept ++ own

/-- Holds that the node's record lists, or only the node's own token's holds, kept ones included. -/
def nodeLinks [Monad m] (R : Readers m κ σ) (node : Node) : m (List (Nat × Nat)) := do
  let links ← R.links node.record
  match node.token? with
  | none => return links
  | some token => return links.filter (·.1 == token) ++ (← R.keptLinks token).map (token, ·)

/-- A held node is attributed to its holder, so its record's key is not on the cycle. -/
def unwind (parents : Std.HashMap Node (Node × Witness κ σ)) :
    Nat → Node → List Node → List (Witness κ σ) → List Node × List (Witness κ σ)
  | 0, node, nodes, edges => (node :: nodes, edges)
  | fuel + 1, node, nodes, edges =>
    match parents[node]? with
    | some (parent, edge) =>
      let nodes := if edge.isHold then nodes else node :: nodes
      unwind parents fuel parent nodes (edge :: edges)
    | none => (node :: nodes, edges)

abbrev Frontier := Array Node × Std.HashMap Node (Node × Witness κ σ) × Std.HashSet Node

def enqueue (state : Frontier (κ := κ) (σ := σ)) (from_ next : Node) (witness : Witness κ σ) :
    Frontier (κ := κ) (σ := σ) :=
  let (queue, parents, seen) := state
  if seen.contains next then state
  else (queue.push next, parents.insert next (from_, witness), seen.insert next)

/--
`closure` for a search that has reached the creation token nodes `reached`: such a node came from a
closure with every living token below it, so the walk does not go below it again.
-/
partial def closureFrom [Monad m] (R : Readers m κ σ) (reached : Std.HashSet Node) (todo : List Nat)
    (seen : Std.HashSet Nat) (out : Array (Nat × TokenView)) : m (Array (Nat × TokenView)) := do
  match todo with
  | [] => return out
  | id :: rest =>
    if seen.contains id then return ← closureFrom R reached rest seen out
    let seen := seen.insert id
    match ← liveToken R id with
    | none => closureFrom R reached rest seen out
    | some view =>
      if reached.contains {record := view.record, token? := some id, creation := true} then
        closureFrom R reached rest seen out
      else
        closureFrom R reached (view.inputs ++ view.inner ++ rest) seen (out.push (id, view))

def allowedTarget (allowSnapshots : Bool) : Target κ σ → Bool
  | .key _ => true
  | .snapshot _ => allowSnapshots

/--
Enqueues what `node` leads to, in a search's order, or returns the first of its edges that closes the
search's cycle.
-/
def expand [Monad m] (R : Readers m κ σ) (blocked : Std.HashSet Nat)
    (stack : List κ) (own? : Option (OwnEdge κ)) (allowSnapshots : Bool) (node : Node)
    (es : List (Witness κ σ × Target κ σ)) (state : Frontier (κ := κ) (σ := σ)) :
    m (Except (Witness κ σ × κ) (Frontier (κ := κ) (σ := σ))) := do
  let mut state := state
  for (witness, target) in es do
    match target with
    | .key k =>
      if stack.contains k || own?.any (·.closes witness k) then return .error (witness, k)
      for r in ← R.live k do
        if ← recordCounts R r then state := enqueue state node {record := r} witness
    | .snapshot snapshot =>
      if allowSnapshots && !blocked.contains (R.snapId snapshot) then
        unless ← R.snapEnded snapshot do
          for (token, view) in ← closureFrom R state.2.2 (R.snapTokens snapshot) {} #[] do
            state := enqueue state node {record := view.record, token? := some token, creation := true} witness
  if node.token?.isNone then
    let job ← R.job node.record
    for (token, view) in ← closureFrom R state.2.2 job {} #[] do
      state := enqueue state node {record := view.record, token? := some token, creation := true}
        (.job node.record token)
  for (holder, held) in ← nodeLinks R node do
    if (← liveToken R holder).isSome then
      if let some view ← liveToken R held then
        state := enqueue state node {record := view.record, token? := some held} (.hold holder held)
  return .ok state

partial def search [Monad m] (R : Readers m κ σ)
    (blocked : Std.HashSet Nat) (stack : List κ) (own? : Option (OwnEdge κ))
    (allowSnapshots : Bool) (goal? : Option (RecId × Target κ σ)) (queue : Array Node) (i : Nat)
    (parents : Std.HashMap Node (Node × Witness κ σ)) (seen : Std.HashSet Node) :
    m (Option (Found κ σ)) := do
  let some node := queue[i]? | return none
  let es ← nodeEdges R node
  if let some (source, goal) := goal? then
    if source == node.record then
      for (witness, target) in es do
        if allowedTarget allowSnapshots target && sameTarget R.snapId target goal then
          let (nodes, witnesses) := unwind parents seen.size node [] [witness]
          return some {path := nodes.map (·.record), nodes, edges := witnesses, goal? := some node}
  match ← expand R blocked stack own? allowSnapshots node es (queue, parents, seen) with
  | .error (witness, k) =>
    let (nodes, witnesses) := unwind parents seen.size node [] [witness]
    return some {path := nodes.map (·.record), nodes, edges := witnesses, closing? := some k}
  | .ok (queue, parents, seen) => search R blocked stack own? allowSnapshots goal? queue (i + 1) parents seen

def findFrom [Monad m] (R : Readers m κ σ)
    (blocked : Std.HashSet Nat) (stack : List κ) (own? : Option (OwnEdge κ))
    (allowSnapshots : Bool) (goal? : Option (RecId × Target κ σ)) (starts : List Node) :
    m (Option (Found κ σ)) := do
  let mut queue : Array Node := #[]
  let mut seen : Std.HashSet Node := {}
  for node in starts do
    if seen.contains node then continue
    if node.token?.isSome || (← recordCounts R node.record) then
      queue := queue.push node
      seen := seen.insert node
  search R blocked stack own? allowSnapshots goal? queue 0 {} seen

/--
Whether a search from `queue` meets `goal`, skipping the nodes in `seen`: nodes that an earlier
search with the same goal expanded without meeting it. A search that meets nothing returns every
node it expanded, for the next. With `viaHolders`, an edge into a key with live work also leads to
every token that has held a task for one of that key's records: a new hold makes a held join count
from the keys of the tasks above it, which a record's links need not lead down from.
-/
partial def reaches [Monad m] (R : Readers m κ σ) (blocked : Std.HashSet Nat)
    (allowSnapshots viaHolders : Bool) (goal : Node → List (Witness κ σ × Target κ σ) → Bool)
    (queue : Array Node) (i : Nat) (seen : Std.HashSet Node) : m (Bool × Std.HashSet Node) := do
  let some node := queue[i]? | return (false, seen)
  let es ← nodeEdges R node
  if goal node es then return (true, seen)
  match ← expand R blocked [] none allowSnapshots node es (queue, {}, seen) with
  | .error _ => return (true, seen)
  | .ok state =>
    let mut state := state
    if viaHolders then
      for (witness, target) in es do
        if let .key k := target then
          if ← (← R.live k).anyM (recordCounts R) then
            for holder in ← R.keyHolders k do
              if let some view ← liveToken R holder then
                state := enqueue state node {record := view.record, token? := some holder} witness
    let (queue, _, seen) := state
    reaches R blocked allowSnapshots viaHolders goal queue (i + 1) seen

/-- A node of a check's first search, where a token stands for every search node of that token. -/
inductive Reach (κ : Type) where
  | key (k : κ)
  | record (r : RecId)
  | token (t : Nat)

/-- What a check's first search reached: the keys that its edges reach, its records and its tokens. -/
structure Reached (κ : Type) [BEq κ] [Hashable κ] where
  keys : Std.HashSet κ := {}
  records : Std.HashSet RecId := {}
  tokens : Std.HashSet Nat := {}

def reachTarget [Monad m] (R : Readers m κ σ) (blocked : Std.HashSet Nat) (todo : List (Reach κ)) :
    Target κ σ → m (List (Reach κ))
  | .key k => pure (Reach.key k :: todo)
  | .snapshot snapshot => do
    if blocked.contains (R.snapId snapshot) || (← R.snapEnded snapshot) then return todo
    return (R.snapTokens snapshot).map Reach.token ++ todo

/--
Everything that `todo` reaches over more edges than a search follows: a token also reaches its
record's creation edges and its inputs and inner job, a snapshot counts for every join, and a key
with live work also reaches every token that has held a task for one of its records. So the joins it
reaches include each join that a search can close a cycle through from `todo`.
-/
partial def reach [Monad m] (R : Readers m κ σ) (blocked : Std.HashSet Nat)
    (todo : List (Reach κ)) (out : Reached κ) : m (Reached κ) := do
  match todo with
  | [] => return out
  | .key k :: rest =>
    if out.keys.contains k then return ← reach R blocked rest out
    let records ← (← R.live k).filterM (recordCounts R)
    let holders ← if records.isEmpty then pure [] else (·.toList) <$> R.keyHolders k
    reach R blocked (records.map Reach.record ++ holders.map Reach.token ++ rest)
      {out with keys := out.keys.insert k}
  | .record r :: rest =>
    if out.records.contains r then return ← reach R blocked rest out
    unless ← recordCounts R r do return ← reach R blocked rest out
    let mut next := rest
    for (target, _) in ← R.edges r do
      next ← reachTarget R blocked next target
    for token in ← R.job r do
      next := Reach.token token :: next
    for (holder, held) in ← nodeLinks R {record := r} do
      if (← liveToken R holder).isSome then next := Reach.token held :: next
    reach R blocked next {out with records := out.records.insert r}
  | .token t :: rest =>
    if out.tokens.contains t then return ← reach R blocked rest out
    let out := {out with tokens := out.tokens.insert t}
    let some view ← liveToken R t | return ← reach R blocked rest out
    let creation ← R.active view.record
    let mut next := (view.inputs ++ view.inner).map Reach.token ++ rest
    for (target, token?) in ← R.edges view.record do
      if token? == some t || (creation && token?.isNone) then next ← reachTarget R blocked next target
    for target in ← R.kept t do
      next ← reachTarget R blocked next target
    for (_, held) in ← nodeLinks R {record := view.record, token? := some t} do
      next := Reach.token held :: next
    reach R blocked next out

/-- The joins whose stack keys, joined record or joining task a check's first search reached. -/
def reachedJoins [Monad m] (R : Readers m κ σ) (reached : Reached κ) : m (Std.TreeSet JoinId) := do
  let index ← R.index
  let add (ids more : Std.TreeSet JoinId) := more.foldl (·.insert ·) ids
  let ids := reached.keys.fold (fun ids k => add ids (index.byKey.getD k {})) ({} : Std.TreeSet JoinId)
  let ids := reached.records.fold (fun ids r => add ids (index.byTarget.getD r {})) ids
  return reached.tokens.fold (fun ids t => add ids (index.byScope.getD t {})) ids

/--
Whether a cycle through a new join's links can close: its joined record's first search reaches a key
on its stack, its joined key, or its joining task. A holder key's edge leads the first search to that
key's holder tokens and down their live holds to the joining task, without the holder walk.
-/
def mayClose [Monad m] (R : Readers m κ σ) (blocked : Std.HashSet Nat) (j : Join κ) : m Bool := do
  let reached ← reach R blocked [Reach.record j.target] {}
  let joined? ← R.key? j.target
  return j.stack.any reached.keys.contains || joined?.any reached.keys.contains ||
    j.scope?.any reached.tokens.contains

def retireEnded [Monad m] (R : Readers m κ σ) (p : Progress) (records : List RecId) :
    m (Progress × Bool) := do
  let mut p := p
  let mut retired := false
  for r in records do
    if ← R.active r then
      if ← R.jobEnded r then
        if ← R.ended r then
          p := p.apply (← R.finishRecord r)
          retired := true
  return (p, retired)

/--
Ends the joins without a task whose lives ended. A task join leaves the counter when its task stops
counting, through `suspendDormant`, which runs at its owner's finish and whenever a release or a
rejected hold leaves a task with joins dead.
-/
def pruneJoins [Monad m] (R : Readers m κ σ) (p : Progress) : m Progress := do
  R.indexed
  let mut p := p
  for id in (← R.index).untasked do
    let some j := (← R.joins)[id]? | continue
    let life ← R.joinLife id
    let ended ← match life with
      | .ended => pure true
      | .fallback => (!·) <$> R.active j.target
      | _ => pure false
    if ended then p := p.apply (← R.endJoin id)
  return p

def witnessPresent [Monad m] (R : Readers m κ σ) : Witness κ σ → m Bool
  | .edge source token? target => do
    return (← R.edges source).any fun (t, k?) => k? == token? && sameTarget R.snapId t target
  | .kept token target => do
    if (← liveToken R token).isNone then return false
    return (← R.kept token).any (sameTarget R.snapId · target)
  | .job record token => do
    return (← closure R (← R.job record) {} #[]).any (·.1 == token)
  | .hold holder held => do
    let holderLive := (← liveToken R holder).isSome
    let heldLive := (← liveToken R held).isSome
    return holderLive && heldLive && (← R.holders held).links.any (·.1 == holder)

def revalidate [Monad m] (R : Readers m κ σ) (blocked : Std.HashSet Nat)
    (witnesses : List (Witness κ σ)) : m (Std.HashSet Nat × Bool) := do
  let now := {R with edges := R.edgesNow, token := R.tokenNow}
  for witness in witnesses do
    unless ← witnessPresent now witness do
      R.forget
      return (blocked, false)
  let mut blocked := blocked
  let mut valid := true
  for witness in witnesses do
    if let some (.snapshot snapshot) := witness.target? then
      let id := R.snapId snapshot
      unless blocked.contains id do
        if ← R.snapEnded snapshot then
          blocked := blocked.insert id
          valid := false
  return (blocked, valid)

def usesSnapshot (found : Found κ σ) : Bool :=
  found.edges.any fun edge => match edge.target? with
    | some (.snapshot _) => true
    | _ => false

/--
A non-root join's cycle must pass one of its links: an edge into a stack key other than the joined
key, or the owner's own edge from the joining work into the joined key, which a snapshot, a returned
job or a hold can reach without passing the owner's key. A root join has no link, and a cycle through
it closes at its joined key.
-/
def closers [Monad m] (R : Readers m κ σ) (j : Join κ) (stack : List κ) :
    m (List κ × Option (OwnEdge κ)) := do
  let some owner := j.owner? | return (stack, none)
  let some joinedKey ← R.key? j.target | return (stack, none)
  return (stack.filter (· != joinedKey), some {joined := joinedKey, owner, scope? := j.scope?})

/--
`kept` is the walk so far, newest first, with no key twice: a repeated key cuts it back to that key's
first visit, and the first return to `start` closes the cycle, so no cut removes `start`'s first edge.
-/
def eraseLoops (start : κ) : List κ → List κ → List κ
  | kept, [] => kept.reverse
  | kept, k :: rest =>
    if k == start then kept.reverse
    else if kept.contains k then eraseLoops start (kept.dropWhile (· != k)) rest
    else eraseLoops start (k :: kept) rest

/-- The keys from `token`'s record down the tasks it holds, as `holdChain` recorded them. -/
partial def keysDown [Monad m] (R : Readers m κ σ) (below : Std.HashMap Nat (Nat × RecId))
    (token : Nat) : m (List κ) := do
  let some (held, record) := below[token]? | return []
  return (← R.key? record).toList ++ (← keysDown R below held)

/--
The keys of the holds from the nearest living holder whose key is `closing` down to the joining task
that `queue` starts with: each holder's key, then the key of the task that it holds. The search is
breadth-first over the holders' links that count, so the chain is the shortest one and the same on
every run.
-/
partial def holdChain [Monad m] (R : Readers m κ σ) (closing : κ) (queue : Array Nat) (i : Nat)
    (below : Std.HashMap Nat (Nat × RecId)) : m (List κ) := do
  let some held := queue[i]? | return []
  let mut queue := queue
  let mut below := below
  for (holder, record) in (← R.holders held).links do
    if queue.contains holder || (← liveToken R holder).isNone then continue
    unless ← holdCounts R holder held record do continue
    below := below.insert holder (held, record)
    queue := queue.push holder
    if (← R.key? record) == some closing then return ← keysDown R below holder
  holdChain R closing queue (i + 1) below

/--
A non-root join's cycle passes the owner's work: through a stack link, through a holder key whose
chain of holds ends at the joining task, or through the owner's own edge into the joined key; so the
owner's key is on it while its edge counts (`stackKeyCounts`) or a fallback pins it. A cycle that
closes at a key of the caller's stack names the stack inward from there; one that closes at a holder
key names the holds that count from that holder down to the joining task. Each chain keeps only the
keys in `stack`. A key can be in `stack` as a holder key while its stack edge does not count, so a
caller is a stack key whose own edge counts. The found walk can pass a key twice. Its loops are erased
in time order from the source of the checked edge, or of the join's first link or own edge when no
edge is checked, so the name is a simple cycle through what the check checked. A name starts at the
joined key when the cycle passes it, since a root join's cycle closes there.
-/
def cycleKeys [Monad m] (R : Readers m κ σ) (j : Join κ) (stack : List κ) (found : Found κ σ)
    (closing : κ) (fallback := false) : m (List κ) := do
  let split := found.checked?.getD found.path.length
  let before ← (found.path.take split).filterMapM R.key?
  let forward := before ++ (← (found.path.drop split).filterMapM R.key?)
  let ownerKey? ← match j.owner? with
    | some r => R.key? r
    | none => pure none
  let joined? ← R.key? j.target
  let pinnedOwner := fun k => fallback && ownerKey? == some k
  let callers ← (j.stack.filter fun k => joined? != some k && stack.contains k).eraseDups.filterM fun k => do
    return pinnedOwner k || (← stackKeyCounts R j k)
  let held ← if joined? == some closing || callers.contains closing then pure []
    else match j.scope? with
      | some scope => holdChain R closing #[scope] 0 {}
      | none => pure []
  let links := if joined? == some closing then []
    else if callers.contains closing then closing :: (callers.takeWhile (· != closing)).reverse
    else match held.filter stack.contains with
      | [] => [closing]
      | chain => chain
  let ownerOn ← match ownerKey? with
    | some k => do
      let counts ← stackKeyCounts R j k
      pure (stack.contains k && (pinnedOwner k || counts))
    | none => pure false
  let own := (if ownerOn then ownerKey? else none).filter fun k => !forward.contains k && !links.contains k
  let walk := forward ++ links ++ own.toList
  let start := if found.checked?.isSome then before.length - 1
    else if links.isEmpty then forward.length - 1 else forward.length
  let rotated := walk.drop start ++ walk.take start
  let some first := rotated.head? | return []
  let cycle := eraseLoops first [first] rotated.tail
  let named := match joined?.bind (fun k => cycle.findIdx? (· == k)) with
    | some i => cycle.drop i ++ cycle.take i
    | none => cycle
  return named ++ named.head?.toList

partial def joinLoop [Monad m] (R : Readers m κ σ) (j : Join κ)
    (p : Progress) (blocked : Std.HashSet Nat) : m (Progress × Option (List κ)) := do
  let p ← pruneJoins R p
  if !(← mayClose R blocked j) then return (p, none)
  let (stack, pinned) ← joinStack R j false
  let (closeAt, own?) ← closers R j stack
  let some found ← findFrom R blocked closeAt own? true none [{record := j.target}]
    | return (p, none)
  let some closing := found.closing? | return (p, none)
  let (retiredProgress, retired) ← retireEnded R p (found.path ++ (← closingRecords R pinned closing))
  if retired then return ← joinLoop R j retiredProgress blocked
  let (blocked, valid) ← revalidate R blocked found.edges
  if !valid then return ← joinLoop R j p blocked
  return (p, some (← cycleKeys R j stack found closing))

def closingFrom [Monad m] (R : Readers m κ σ)
    (blocked : Std.HashSet Nat) (stack : List κ) (own? : Option (OwnEdge κ))
    (allowSnapshots : Bool) : Target κ σ → m (Option (Found κ σ))
  | .key k => do
    if stack.contains k then
      return some {path := [], edges := [], closing? := some k}
    findFrom R blocked stack own? allowSnapshots none ((← R.live k).map fun r => {record := r})
  | .snapshot snapshot => do
    if !allowSnapshots || blocked.contains (R.snapId snapshot) || (← R.snapEnded snapshot) then return none
    let starts := (← closure R (R.snapTokens snapshot) {} #[]).toList.map fun (token, view) =>
      {record := view.record, token? := some token, creation := true}
    findFrom R blocked stack own? true none starts

def findCycle [Monad m] (R : Readers m κ σ)
    (blocked : Std.HashSet Nat) (j : Join κ) (stack : List κ) (life : JoinLife)
    (newEdge? : Option (RecId × Target κ σ)) : m (Option (Found κ σ)) := do
  let (stack, own?) ← closers R j stack
  let allowSnapshots := life == .live
  match newEdge? with
  | none => findFrom R blocked stack own? allowSnapshots none [{record := j.target}]
  | some (source, target) =>
    let some toSource ← findFrom R blocked [] none allowSnapshots (some (source, target)) [{record := j.target}]
      | return none
    -- A new edge that is the join's own edge into the joined key is the join's link: it closes here.
    if let (.key k, some own, some node) := (target, own?, toSource.goal?) then
      let es ← nodeEdges R node
      if let some (witness, _) := es.find? fun (witness, t) => sameTarget R.snapId t target && own.closes witness k then
        return some {toSource with
          edges := toSource.edges.dropLast ++ [witness], closing? := some k,
          checked? := some toSource.path.length}
    let some tail ← closingFrom R blocked stack own? allowSnapshots target | return none
    return some {
      path := toSource.path ++ tail.path, edges := toSource.edges ++ tail.edges,
      closing? := tail.closing?, checked? := some toSource.path.length}

/-- What a check searches from. -/
inductive Origin (κ σ : Type) where
  /-- A fetch edge, or a joining owner's edge to the joined key. -/
  | edge (source : RecId) (target : Target κ σ)
  | fresh (fresh : Fresh)
  /-- Every counted join, for a check that is not told what changed. -/
  | all

def Origin.newEdge? : Origin κ σ → Option (RecId × Target κ σ)
  | .edge source target => some (source, target)
  | _ => none

/-- A join that the check verifies without first asking whether it reaches what changed. -/
def Origin.forces (origin : Origin κ σ) (id : JoinId) : Bool :=
  match origin with
  | .edge .. => false
  | .fresh f => f.joins.contains id
  | .all => true

/-- The records and tokens that `fresh` names, as sets. -/
def Origin.named : Origin κ σ → Std.HashSet RecId × Std.HashSet Nat
  | .fresh f => (f.records.foldl (·.insert ·) {}, f.tokens.foldl (·.insert ·) {})
  | _ => ({}, {})

def Node.named (node : Node) (records : Std.HashSet RecId) (tokens : Std.HashSet Nat) : Bool :=
  match node.token? with
  | none => records.contains node.record
  | some token => tokens.contains token

/--
Whether a search from a join met what changed: a node with the new edge, or a token or record that
`fresh` names.
-/
def Origin.goal (origin : Origin κ σ) (snapId : σ → Nat) (records : Std.HashSet RecId)
    (tokens : Std.HashSet Nat) (allowSnapshots : Bool) (node : Node)
    (es : List (Witness κ σ × Target κ σ)) : Bool :=
  match origin with
  | .edge source target =>
    node.record == source && es.any fun (_, t) => allowedTarget allowSnapshots t && sameTarget snapId t target
  | .fresh _ => node.named records tokens
  | .all => true

/-- Whether a search from a join also goes from a key to the tokens that held tasks for it. -/
def Origin.viaHolders : Origin κ σ → Bool
  | .fresh f => f.holds
  | _ => false

/--
Whether a walk from `queue` reaches `target` in one step of a cycle's name: by an edge into it, or by a closure to a
token of one of its records, passing only tasks that the nodes' tokens hold, which are attributed to their holders.
-/
partial def stepReaches [Monad m] (R : Readers m κ σ) (blocked : Std.HashSet Nat) (allowSnapshots : Bool)
    (target : κ) (queue : Array Node) (i : Nat) (seen : Std.HashSet Node) : m Bool := do
  let some node := queue[i]? | return false
  let closes (tokens : List Nat) : m Bool := do
    (← closure R tokens {} #[]).anyM fun (_, view) => do return (← R.key? view.record) == some target
  for (_, t) in ← nodeEdges R node do
    match t with
    | .key k => if k == target then return true
    | .snapshot snapshot =>
      if allowSnapshots && !blocked.contains (R.snapId snapshot) && !(← R.snapEnded snapshot) then
        if ← closes (R.snapTokens snapshot) then return true
  if node.token?.isNone then
    if ← closes (← R.job node.record) then return true
  let mut queue := queue
  let mut seen := seen
  for (holder, held) in ← nodeLinks R node do
    if (← liveToken R holder).isSome then
      if let some view ← liveToken R held then
        let next : Node := {record := view.record, token? := some held}
        unless seen.contains next do
          queue := queue.push next
          seen := seen.insert next
  stepReaches R blocked allowSnapshots target queue (i + 1) seen

/-- The keys from which `j` counts through its holders' links (`holderChain`). -/
def chainKeys [Monad m] (R : Readers m κ σ) (j : Join κ) : m (List κ) := do
  let some scope := j.scope? | return []
  (← holderChain R [scope] {} #[]).toList.filterMapM R.key?

/--
The steps down the chains of holds above the tokens in `todo` that count, as `holdChain` walks them: each from the key
of a live holder whose link counts to the key paired with the token that it holds.
-/
partial def holdSteps [Monad m] (R : Readers m κ σ) (todo : List (Nat × κ)) (seen : Std.HashSet Nat)
    (out : List (κ × κ)) : m (List (κ × κ)) := do
  match todo with
  | [] => return out
  | (held, below) :: rest =>
    if seen.contains held then return ← holdSteps R rest seen out
    let mut next := rest
    let mut out := out
    for (holder, record) in (← R.holders held).links do
      if (← liveToken R holder).isNone then continue
      unless ← holdCounts R holder held record do continue
      let some key ← R.key? record | continue
      if key != below then out := (key, below) :: out
      next := (holder, key) :: next
    holdSteps R next (seen.insert held) out

/--
The steps of `j`'s chains that count, as `cycleKeys` names them: inward along the stack keys whose edges count to the
joined key, and down each chain of holds from a holder's key to the joining work's key, which a chain passes while its
own edge counts and else leaves for the joined key.
-/
def chainSteps [Monad m] (R : Readers m κ σ) (j : Join κ) (fallback : Bool) : m (List (κ × κ)) := do
  let some joined ← R.key? j.target | return []
  let ownerKey? ← match j.owner? with
    | some r => R.key? r
    | none => pure none
  let callers ← (j.stack.filter (· != joined)).eraseDups.filterM fun k => do
    return (fallback && ownerKey? == some k) || (← stackKeyCounts R j k)
  let steps := (callers.drop 1).zip callers ++ (callers.head?.map (·, joined)).toList
  let some scope := j.scope? | return steps
  let joining := match ownerKey? with
    | some k => if callers.contains k then k else joined
    | none => joined
  holdSteps R [(scope, joining)] {} steps

/--
Whether a cycle's name is the check's to report: one of its steps counts only through the check's own change, so under
`R`, which is `Readers.without` of that change, it is neither a step of `chain`, the chains of the joins that count
without the change (`chainSteps`), nor a key edge from a record of its first key that counts (`stepReaches`).
-/
def ownName [Monad m] (R : Readers m κ σ) (blocked : Std.HashSet Nat) (allowSnapshots : Bool)
    (chain : List (κ × κ)) (keys : List κ) : m Bool :=
  (keys.zip keys.tail).anyM fun (a, b) => do
    if chain.contains (a, b) then return false
    for r in ← R.live a do
      if ← recordCounts R r then
        let node : Node := {record := r}
        if ← stepReaches R blocked allowSnapshots b #[node] 0 (({} : Std.HashSet Node).insert node) then
          return false
    return true

/--
The name that the check reports for `found` (`cycleKeys` with `j`'s chains in `stack`), when it is the check's to report
(`ownName`). Testing the reported name, not the walk, keeps the check from judging one cycle and reporting another:
the name can pass keys that the walk does not, such as the owner's key on a cycle through its own edge.
-/
def ownCycle [Monad m] (R : Readers m κ σ) (blocked : Std.HashSet Nat) (f : Fresh) (j : Join κ) (stack : List κ)
    (life : JoinLife) (chain : List (κ × κ)) (found : Found κ σ) (closing : κ) : m (Option (List κ)) := do
  let keys ← cycleKeys R j stack found closing (life == .fallback)
  if ← ownName (R.without f) blocked (life == .live) chain keys then return some keys
  return none

/--
A walk from `queue`, as `search` walks with no closing key, to a node that lists one of `links`: each such walk, ending
with the link and with the held task's node in `goal?`, goes to `accept`, and the first that it takes is the result.
-/
partial def searchLink [Monad m] (R : Readers m κ σ) (blocked : Std.HashSet Nat) (allowSnapshots : Bool)
    (links : List (Nat × Nat)) (accept : Found κ σ → m (Option α)) (queue : Array Node) (i : Nat)
    (parents : Std.HashMap Node (Node × Witness κ σ)) (seen : Std.HashSet Node) : m (Option α) := do
  let some node := queue[i]? | return none
  for (holder, held) in ← nodeLinks R node do
    if links.contains (holder, held) && (← liveToken R holder).isSome then
      if let some view ← liveToken R held then
        let (nodes, witnesses) := unwind parents seen.size node [] [.hold holder held]
        let toLink : Found κ σ := {
          path := nodes.map (·.record), nodes, edges := witnesses
          goal? := some {record := view.record, token? := some held}}
        if let some found ← accept toLink then return some found
  let es ← nodeEdges R node
  match ← expand R blocked [] none allowSnapshots node es (queue, parents, seen) with
  | .error _ => return none
  | .ok (queue, parents, seen) => searchLink R blocked allowSnapshots links accept queue (i + 1) parents seen

/--
A cycle of `j` that is the check's own (`ownCycle`) when the first one that the check found is not, with its name: a
walk from the joined record to a node that lists one of the check's links, the link, then a walk from the held task to
a key at which the join closes; else a walk from the joined record that closes at a key from which `j` counts only
through the check's own change. A shorter cycle through another fetch's pending edge can hide the check's own from the
first search, and that fetch's own check reports only its own.
-/
def findOwnCycle [Monad m] (R : Readers m κ σ) (blocked : Std.HashSet Nat) (f : Fresh) (j : Join κ)
    (stack pinned : List κ) (life : JoinLife) (chain : List (κ × κ)) : m (Option (Found κ σ × List κ)) := do
  unless ← recordCounts R j.target do return none
  let (closeAt, own?) ← closers R j stack
  let allowSnapshots := life == .live
  let start : Node := {record := j.target}
  let own (found : Found κ σ) : m (Option (Found κ σ × List κ)) := do
    let some closing := found.closing? | return none
    return (← ownCycle R blocked f j stack life chain found closing).map (found, ·)
  let accept (toLink : Found κ σ) : m (Option (Found κ σ × List κ)) := do
    let some held := toLink.goal? | return none
    let some tail ← findFrom R blocked closeAt own? allowSnapshots none [held] | return none
    -- The held task's record is attributed to its holder, so its key is not on the cycle.
    let found : Found κ σ := {
      path := toLink.path ++ tail.path.drop 1, nodes := toLink.nodes ++ tail.nodes.drop 1
      edges := toLink.edges ++ tail.edges, closing? := tail.closing?}
    own found
  let seen : Std.HashSet Node := ({} : Std.HashSet Node).insert start
  if let some found ← searchLink R blocked allowSnapshots (f.links ++ f.moved) accept #[start] 0 {} seen then
    return some found
  let without ← chainKeys (R.without f) j
  let alone ← (← chainKeys R j).filterM fun k => do
    return closeAt.contains k && !pinned.contains k && !without.contains k && !(← stackKeyCounts R j k)
  if alone.isEmpty then return none
  let some found ← findFrom R blocked alone none allowSnapshots none [start] | return none
  own found

/-- Whether a walk from `queue` over holds whose holder and held task are live meets the token node of `t`. -/
partial def holdsReach [Monad m] (R : Readers m κ σ) (t : Nat) (queue : Array Node) (i : Nat)
    (seen : Std.HashSet Node) : m Bool := do
  let some node := queue[i]? | return false
  if node.token? == some t then return true
  let mut queue := queue
  let mut seen := seen
  for (holder, held) in ← nodeLinks R node do
    if (← liveToken R holder).isSome then
      if let some view ← liveToken R held then
        let next : Node := {record := view.record, token? := some held}
        unless seen.contains next do
          queue := queue.push next
          seen := seen.insert next
  holdsReach R t queue (i + 1) seen

/--
Whether task `t` counts from `key`: it counts through its own record of that key, or a counting record of `key` reaches
it by holds that count.
-/
def countsFrom [Monad m] (R : Readers m κ σ) (key : κ) (t : Nat) : m Bool := do
  if let some view ← liveToken R t then
    if (← R.key? view.record) == some key then return true
  let starts := ((← (← R.live key).filterM (recordCounts R)).map fun r => ({record := r} : Node)).toArray
  holdsReach R t starts 0 (starts.foldl (·.insert ·) {})

/-- The tasks at and below those in `todo`, each once, through the holds that a token's node follows (`nodeLinks`). -/
partial def tasksBelow [Monad m] (R : Readers m κ σ) (todo : List Nat) (seen : Std.HashSet Nat) (out : Array Nat) :
    m (Array Nat) := do
  match todo with
  | [] => return out
  | t :: rest =>
    if seen.contains t then return ← tasksBelow R rest seen out
    let some view ← liveToken R t | return ← tasksBelow R rest (seen.insert t) out
    let held ← nodeLinks R {record := view.record, token? := some t}
    tasksBelow R (held.map (·.2) ++ rest) (seen.insert t) (out.push t)

/--
Whether the check's own links make a join or an edge of started work count from a key that it did not count from
without them (`Readers.without`). The keys that the links add are the holder's and those of the holders above it whose
links count (`holderChain`). An edge of a task at or below a held one gains such a key when that task did not count
from it (`countsFrom`); a join scoped to such a task gains it when no other hold gave it (`chainKeys`) and it is neither
the joined key nor a stack key that counts. A hold that makes nothing count from a new key runs no check, so it is
never refused, although a link that skips keys of a chain can make a step of a name count only through it.
-/
def linksCountNew [Monad m] (R : Readers m κ σ) (f : Fresh) : m Bool := do
  if !f.joins.isEmpty then return true
  let without := R.without f
  let index ← R.index
  let joins ← R.joins
  for (holder, held) in f.links ++ f.moved do
    let some view ← liveToken R holder | continue
    let keys := (← (view.record :: (← holderChain R [holder] {} #[]).toList).filterMapM R.key?).eraseDups
    for task in ← tasksBelow R [held] {} #[] do
      let some taskView ← liveToken R task | continue
      if (← R.edges taskView.record).any (·.2 == some task) || !(← R.kept task).isEmpty then
        for key in keys do
          unless ← countsFrom without key task do return true
      for id in index.byScope.getD task {} do
        let some j := joins[id]? | continue
        unless j.counted do continue
        let some joined ← R.key? j.target | continue
        let before ← chainKeys without j
        for key in ← chainKeys R j do
          if key == joined || before.contains key then continue
          unless ← stackKeyCounts R j key do return true
  return false

/--
For a hold's, an inner job's or a move's check, `found` when it is the check's own (`ownCycle`), else such a cycle of
`j` (`findOwnCycle`), each with the name that the check tested; none when the check's links make nothing count from a
new key (`linksCountNew`). A name's step that is a step of any join that counts without the change is not the check's,
whichever join it checks. A join that the check made count again (`Origin.forces`) counts only through its change, so
each of its cycles is the check's, and its name is not tested.
-/
def holdCycle [Monad m] (R : Readers m κ σ) (blocked : Std.HashSet Nat) (origin : Origin κ σ) (id : JoinId)
    (j : Join κ) (stack pinned : List κ) (life : JoinLife) (found : Found κ σ) :
    m (Except (List (RecId × Option Nat)) (Found κ σ × Option (List κ))) := do
  let .fresh f := origin | return .ok (found, none)
  if (f.links.isEmpty && f.moved.isEmpty) || origin.forces id then return .ok (found, none)
  let some closing := found.closing? | return .ok (found, none)
  unless ← linksCountNew R f do return .error []
  let mut chain : List (κ × κ) := []
  for (other, j') in ← R.joins do
    if !j'.counted || f.joins.contains other then continue
    let life' ← R.joinLife other
    if life' == .dormant || life' == .ended then continue
    chain := chain ++ (← chainSteps (R.without f) j' (life' == .fallback))
  if let some keys ← ownCycle R blocked f j stack life chain found closing then return .ok (found, some keys)
  if let some (found, keys) ← findOwnCycle R blocked f j stack pinned life chain then return .ok (found, some keys)
  return .error (found.edges.filterMap Witness.edgeSource?)

/-- The joins that a check verifies, oldest first. -/
def candidates [Monad m] (R : Readers m κ σ) (blocked : Std.HashSet Nat) :
    Origin κ σ → m (List JoinId)
  | .all => do return (← R.joins).keys
  | .edge _ target => do
    let reached ← reach R blocked (← reachTarget R blocked [] target) {}
    return (← reachedJoins R reached).toList
  | .fresh f => do
    let reached ← reach R blocked (f.tokens.map Reach.token) {}
    return ((← reachedJoins R reached).insertMany f.joins).toList

/--
A restart after ending a join, retiring ended records, blocking ended snapshots or seeing a life or
stack change starts again at the join being checked: such a change adds no cycle through the joins
before it, which the check already found none through. A join's search that meets nothing leaves its
nodes to the later joins' searches, since none of them meets the same goal either.
-/
partial def checkLoop [Monad m] (R : Readers m κ σ) (origin : Origin κ σ)
    (only? : Option (List JoinId)) (p : Progress) (blocked : Std.HashSet Nat) (start : JoinId := 0) :
    m (Progress × Option (List κ)) := do
  let mut p ← pruneJoins R p
  let ids ← candidates R blocked origin
  let ids := ids.filter fun id => start ≤ id && only?.all (·.contains id)
  let (records, tokens) := origin.named
  let mut missed : Std.HashSet Node := {}
  let mut missedFallback : Std.HashSet Node := {}
  for id in ids do
    let some j := (← R.joins)[id]? | continue
    if !j.counted then continue
    let life ← R.joinLife id
    if life == .dormant then continue
    if life == .ended then return ← checkLoop R origin only? (p.apply (← R.endJoin id)) blocked id
    if !origin.forces id then
      let first : Node := {record := j.target}
      let live := life == .live
      let seen := if live then missed else missedFallback
      if seen.contains first then continue
      unless ← recordCounts R j.target do continue
      let (met, seen) ← reaches R blocked live origin.viaHolders
        (origin.goal R.snapId records tokens live) #[first] 0 (seen.insert first)
      if !met then
        if live then missed := seen else missedFallback := seen
        continue
    let (stack, pinned) ← joinStack R j (life == .fallback)
    let some found ← findCycle R blocked j stack life origin.newEdge? | continue
    let held ← holdCycle R blocked origin id j stack pinned life found
    if let .error left := held then
      p := {p with left := p.left ++ left}
      continue
    let .ok (found, tested?) := held | continue
    let some closing := found.closing? | continue
    let (retiredProgress, retired) ← retireEnded R p (found.path ++ (← closingRecords R pinned closing))
    if retired then return ← checkLoop R origin only? retiredProgress blocked id
    let (blocked, valid) ← revalidate R blocked found.edges
    if !valid then return ← checkLoop R origin only? p blocked id
    let currentLife ← R.joinLife id
    if currentLife == .dormant then continue
    if currentLife == .ended then return ← checkLoop R origin only? (p.apply (← R.endJoin id)) blocked id
    if currentLife == .fallback && usesSnapshot found then return ← checkLoop R origin only? p blocked id
    let (currentStack, _) ← joinStack R j (currentLife == .fallback)
    if !currentStack.contains closing then return ← checkLoop R origin only? p blocked id
    let keys ← cycleKeys R j currentStack found closing (currentLife == .fallback)
    -- A hold's check reports only a name whose steps it tested; a stack or life that changed since tests it again.
    if tested?.any (· != keys) then return ← checkLoop R origin only? p blocked id
    return (p, some keys)
  return (p, none)

section Checks
variable {n : Type → Type} [Monad n] [TableStore κ σ n]

/-- The reached source's token filter must admit this edge, including an explicit snapshot target. -/
public def checkFetchM
    (edges : RecId → n (List (Target κ σ × Option Nat))) (ended jobEnded : RecId → n Bool)
    (snapEnded : σ → n Bool) (snapId : σ → Nat) (snapTokens : σ → List Nat)
    (joinLife : JoinId → n JoinLife) (token : Nat → n (Option TokenView))
    (source : RecId) (target : Target κ σ) (holdersByLife := true) : n (Outcome (Option (List κ))) := do
  unless ← activeM source do return {value := none}
  let R := checkReaders edges ended jobEnded snapEnded snapId snapTokens joinLife token holdersByLife
  let (p, cycle?) ← (checkLoop R (.edge source target) none {} {}).run' {}
  return {value := cycle?, endedJoins := p.debit, finished := p.finished, left := p.left}

/--
A hold, a revival, an inner job or a published job can make more work count from a key. With
`fresh?` the check looks for cycles through what it names; without, through every counted join, or
those that `only?` names.
-/
public def checkJoinsM
    (edges : RecId → n (List (Target κ σ × Option Nat))) (ended jobEnded : RecId → n Bool)
    (snapEnded : σ → n Bool) (snapId : σ → Nat) (snapTokens : σ → List Nat)
    (joinLife : JoinId → n JoinLife) (token : Nat → n (Option TokenView))
    (only? : Option (List JoinId) := none) (fresh? : Option Fresh := none) (holdersByLife := true) :
    n (Outcome (Option (List κ))) := do
  let R := checkReaders edges ended jobEnded snapEnded snapId snapTokens joinLife token holdersByLife
  let origin : Origin κ σ := match fresh? with | some f => .fresh f | none => .all
  let (p, cycle?) ← (checkLoop R origin only? {} {}).run' {}
  return {value := cycle?, endedJoins := p.debit, finished := p.finished, left := p.left}

/--
The record and life that made each stack key's edge below the joined key: the owner in its present life, then each
record's parent in the life that reserved that record.
-/
def stackLivesM (owner? : Option RecId) (count : Nat) : n (List (RecId × Nat)) := do
  let some owner := owner? | return []
  let mut out : Array (RecId × Nat) := #[]
  let mut r := owner
  let mut life := ((← TableStore.record? owner).map (·.life)).getD 0
  for _ in List.range count do
    let some record ← TableStore.record? r | break
    out := out.push (r, life)
    let some parent := record.parent? | break
    life := record.parentLife
    r := parent
  return out.toList

/--
A rejection rolls back the caller's pending counter increment as well as any retired joins. The
owner's edge to the joined key is consed before this step, so it is also checked against the other
live joins, as a later fetch is.
-/
public def joinM
    (edges : RecId → n (List (Target κ σ × Option Nat))) (ended jobEnded : RecId → n Bool)
    (snapEnded : σ → n Bool) (snapId : σ → Nat) (snapTokens : σ → List Nat)
    (joinLife : JoinId → n JoinLife) (token : Nat → n (Option TokenView))
    (target : RecId) (stack : List κ) (owner? : Option RecId)
    (scope? : Option Nat := none) (outlivesOwner : Bool := false)
    (stackLives? : Option (List (RecId × Nat)) := none) (holdersByLife := true) :
    n (Outcome (Except (List κ) JoinId)) := do
  let R := checkReaders edges ended jobEnded snapEnded snapId snapTokens joinLife token holdersByLife
  let stackLives ← match stackLives? with
    | some given => pure given
    | none => stackLivesM owner? (stack.length - 1)
  let j : Join κ := {stack, target, owner?, scope?, outlivesOwner, stackLives}
  let (p, cycle?) ← (joinLoop R j {} {}).run' {}
  if let some keys := cycle? then
    return {value := .error keys, endedJoins := p.debit + 1, finished := p.finished}
  let mut p := p
  if let some owner := owner? then
    if let some targetKey ← TableStore.key? target then
      let (c, keys?) ← (checkLoop R (.edge owner (.key targetKey)) none p {}).run' {}
      if let some keys := keys? then
        return {value := .error keys, endedJoins := c.debit + 1, finished := c.finished}
      p := c
  let ownerActive ← match owner? with
    | some owner => activeM owner
    | none => pure true
  if !ownerActive then
    return {value := .ok (← TableStore.nextJoin), endedJoins := p.debit + 1, finished := p.finished}
  indexedM
  let id ← TableStore.nextJoin
  TableStore.setNextJoin (id + 1)
  TableStore.setJoins ((← TableStore.joins).insert id j)
  indexJoinM id j
  return {value := .ok id, endedJoins := p.debit, finished := p.finished}

end Checks

public def checkFetch [Monad m]
    (edges : RecId → m (List (Target κ σ × Option Nat))) (ended jobEnded : RecId → m Bool)
    (snapEnded : σ → m Bool) (snapId : σ → Nat) (snapTokens : σ → List Nat)
    (joinLife : JoinId → m JoinLife) (token : Nat → m (Option TokenView))
    (table : Table κ σ) (source : RecId) (target : Target κ σ) : m (Update κ σ (Option (List κ))) := do
  let (o, t) ← (checkFetchM (n := StateT (Table κ σ) m) (fun r => StateT.lift (edges r))
    (fun r => StateT.lift (ended r)) (fun r => StateT.lift (jobEnded r)) (fun s => StateT.lift (snapEnded s))
    snapId snapTokens (fun id => StateT.lift (joinLife id)) (fun id => StateT.lift (token id))
    source target).run table
  return o.toUpdate t

public def checkJoins [Monad m]
    (edges : RecId → m (List (Target κ σ × Option Nat))) (ended jobEnded : RecId → m Bool)
    (snapEnded : σ → m Bool) (snapId : σ → Nat) (snapTokens : σ → List Nat)
    (joinLife : JoinId → m JoinLife) (token : Nat → m (Option TokenView))
    (table : Table κ σ) (only? : Option (List JoinId) := none) (fresh? : Option Fresh := none) :
    m (Update κ σ (Option (List κ))) := do
  let (o, t) ← (checkJoinsM (n := StateT (Table κ σ) m) (fun r => StateT.lift (edges r))
    (fun r => StateT.lift (ended r)) (fun r => StateT.lift (jobEnded r)) (fun s => StateT.lift (snapEnded s))
    snapId snapTokens (fun id => StateT.lift (joinLife id)) (fun id => StateT.lift (token id))
    only? fresh?).run table
  return o.toUpdate t

public def join [Monad m]
    (edges : RecId → m (List (Target κ σ × Option Nat))) (ended jobEnded : RecId → m Bool)
    (snapEnded : σ → m Bool) (snapId : σ → Nat) (snapTokens : σ → List Nat)
    (joinLife : JoinId → m JoinLife) (token : Nat → m (Option TokenView))
    (table : Table κ σ) (target : RecId) (stack : List κ) (owner? : Option RecId)
    (scope? : Option Nat := none) (outlivesOwner : Bool := false) :
    m (Update κ σ (Except (List κ) JoinId)) := do
  let (o, t) ← (joinM (n := StateT (Table κ σ) m) (fun r => StateT.lift (edges r))
    (fun r => StateT.lift (ended r)) (fun r => StateT.lift (jobEnded r)) (fun s => StateT.lift (snapEnded s))
    snapId snapTokens (fun id => StateT.lift (joinLife id)) (fun id => StateT.lift (token id))
    target stack owner? scope? outlivesOwner).run table
  return o.toUpdate t

end Lake.ReservationTable
