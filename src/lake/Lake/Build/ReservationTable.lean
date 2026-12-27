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
* `checkJoins` checks what a hold, a move, an inner job or a published job made count.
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
first, from each step that it checked to a closing key, as a fetch's check searches from its edge, and
names the cycle that the found walk gives at the level of the table's nodes (`Verdict`).
-/

namespace Lake.ReservationTable

/-!
With `LAKE_STORE_COUNTERS` set, the counts of the runtime table's rows. `Lake.StoreCounts` writes them beside
its own; they are here because its module imports this one.
-/
namespace Counts

public builtin_initialize path? : Option String ← IO.getEnv "LAKE_STORE_COUNTERS"

@[inline] public def on : Bool := path?.isSome

/-- The entries that `tokens` gained, and the ns to make and add them. -/
public builtin_initialize tokenEntries : IO.Ref Nat ← IO.mkRef 0
public builtin_initialize tokenEntryNs : IO.Ref Nat ← IO.mkRef 0
/-- The entries of `tokenEntries` that made `tokens` grow, and their part of `tokenEntryNs`. -/
public builtin_initialize tokenGrowths : IO.Ref Nat ← IO.mkRef 0
public builtin_initialize tokenGrowthNs : IO.Ref Nat ← IO.mkRef 0
/-- The writes that leave a token's `holders`, a record's or a token's links, or a token's `jobRecords` not empty. -/
public builtin_initialize holderSets : IO.Ref Nat ← IO.mkRef 0
public builtin_initialize linkSets : IO.Ref Nat ← IO.mkRef 0
public builtin_initialize jobRecordSets : IO.Ref Nat ← IO.mkRef 0

@[inline] public def bump (c : IO.Ref Nat) (n : Nat := 1) : BaseIO Unit := do
  if on then c.modify (· + n)

@[inline] public def now : BaseIO Nat := do
  if on then IO.monoNanosNow else return 0

public def noteTokenEntry (t0 : Nat) (grew : Bool) : BaseIO Unit := do
  if !on then return
  let ns := (← IO.monoNanosNow) - t0
  bump tokenEntries
  bump tokenEntryNs ns
  if grew then
    bump tokenGrowths
    bump tokenGrowthNs ns

end Counts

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
  For each record on the owner's parent chain whose key is on the stack, that key, the record and the life that made
  its edge toward the joined key: such an edge counts only in that life of that record. A stack key without an entry,
  such as a key fetched inline with no record, does not count. Empty for a join whose stack keys count by key.
  -/
  stackLives : List (κ × RecId × Nat) := []
  deriving BEq, Hashable, Repr

/-- A dormant task join can count again after a first hold, so it is skipped but not debited. -/
public inductive JoinLife where
  | live
  | fallback
  | dormant
  | ended
  deriving BEq, Repr, Inhabited

/--
A snapshot edge that names a token: the snapshot's id, and the record and scope token whose work consed the edge, where
a check reads the snapshot while the edge counts.
-/
public structure SnapRef where
  id : Nat
  source : RecId
  token? : Option Nat := none
  deriving BEq, Repr, Inhabited

/--
A task token as the runtime sees it now; `live` means not done or held by a living token. `snapshots` are the snapshot
edges that name it.
-/
public structure TokenView where
  record : RecId
  live : Bool
  inputs : List Nat := []
  inner : List Nat := []
  snapshots : List SnapRef := []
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
life (`holdCounts`). `jobRecords` maps a `.task` id to the records whose `job` lists it, so that rule
1 finds the records above a token without scanning every record's job.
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
  jobRecords : Std.TreeMap Nat (List RecId) := {}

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
  jobRecords? : Nat → m (Option (List RecId))
  setJobRecords : Nat → Option (List RecId) → m Unit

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
  jobRecords? id := do return (← get).jobRecords[id]?
  setJobRecords id v := modify fun t => {t with jobRecords := match v with
    | some rs => t.jobRecords.insert id rs
    | none => t.jobRecords.erase id}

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
  jobRecords : IO.Ref (Option (List RecId))

public def TokenCells.new : BaseIO (TokenCells κ σ) := return {
  kept := ← IO.mkRef none, keptLinks := ← IO.mkRef none, holders := ← IO.mkRef none,
  jobRecords := ← IO.mkRef none}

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
  let t0 ← Counts.now
  let cells ← TokenCells.new
  let tokens? ← c.tokens.insert id cells
  if let some tokens := tokens? then set {c with tokens}
  Counts.noteTokenEntry t0 tokens?.isSome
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
    unless ls.isEmpty do Counts.bump Counts.linkSets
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
    | some _ =>
      Counts.bump Counts.linkSets
      (← CellTable.tokenCells id).keptLinks.set v
    | none => if let some cells ← (← get).tokens.find? id then cells.keptLinks.set none
  holders? id := do
    let some cells ← (← get).tokens.find? id | return none
    cells.holders.get
  setHolders id v := do
    match v with
    | some _ =>
      Counts.bump Counts.holderSets
      (← CellTable.tokenCells id).holders.set v
    | none => if let some cells ← (← get).tokens.find? id then cells.holders.set none
  jobRecords? id := do
    let some cells ← (← get).tokens.find? id | return none
    cells.jobRecords.get
  setJobRecords id v := do
    match v with
    | some _ =>
      Counts.bump Counts.jobRecordSets
      (← CellTable.tokenCells id).jobRecords.set v
    | none => if let some cells ← (← get).tokens.find? id then cells.jobRecords.set none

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
    for (id, rs) in t.jobRecords do TableStore.setJobRecords id (some rs)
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
    if let some rs ← cells.jobRecords.get then t := {t with jobRecords := t.jobRecords.insert id rs}
  return t

end CellTable

/-- What the runtime does under the same lock after a hold: raise the counter by `resumed`, then search. -/
public structure HoldResult where
  resumed : Nat
  deriving BEq, Repr, Inhabited

/--
What a hold, a move, an inner job or a published job changed, from which a check reads what it made count (N):
`Readers.without` undoes the change, and the check compares the table's readers with and without it. `tokens` became
reachable: held, revived, or published as a job or an inner job; `joins` count again.
-/
public structure Fresh where
  tokens : List Nat := []
  joins : List JoinId := []
  /-- A hold's or an inner job's own links, as (holder, held) pairs: the links that it made. -/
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
  /-- A published job: its record, and that record's job before. -/
  job? : Option (RecId × List Nat) := none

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

/-- Sets `r`'s job, keeping `jobRecords`, each listed token's records, in step. -/
public def setJobM (r : RecId) (job : List Nat) : n Unit := do
  let old ← TableStore.job r
  if old == job then return
  for t in old do
    let rs := ((← TableStore.jobRecords? t).getD []).filter (· != r)
    TableStore.setJobRecords t (if rs.isEmpty then none else some rs)
  TableStore.setJob r job
  for t in job do
    let rs := (← TableStore.jobRecords? t).getD []
    unless rs.contains r do TableStore.setJobRecords t (some (r :: rs))

/--
The store insert precedes this release, so no request can miss both job and reservation. The
record keeps the job's token so that a search reaches the work behind a returned job.
-/
public def completeM (key : κ) (r : RecId) (job : List Nat := []) : n Unit := do
  if (← TableStore.key? r).isSome then setJobM r job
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

/--
Only the first finish of a life debits exact-scope joins; joins that can outlive it stay marked. The job's closure is
that life's work, so a later life does not reach it.
-/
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
  setJobM r []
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
counter by `resumed`, and its check of what the hold made count follows. A holder whose record has
finished, or whose caller found that record's work ended (`keep`), keeps its links in `keptLinks`
until its entry moves them into the life it joins (`reviveLinksM`).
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
  return {value := {resumed := u.value}}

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
  /--
  The edges through which a (d) step's pair counts before. A pending edge can be an old cycle's only due check, which
  drops only that edge when it refuses, so a caller whose edges can be pending and whose check reaches the (d) test
  gives only the settled ones; every other caller keeps the default, the edges that `edges` reads.
  -/
  settledEdges : RecId → m (List (Target κ σ × Option Nat))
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
  jobRecords : Nat → m (List RecId)
  joins : m (Std.TreeMap JoinId (Join κ))
  index : m (JoinIndex κ)
  finishRecord : RecId → m (Outcome Unit)
  endJoin : JoinId → m (Outcome Unit)
  indexed : m Unit
  /-- Holder keys count through their record's present life; off, by key in any life (a control's mutation). -/
  holdersByLife : Bool

/--
The readers just before a check's own change (`Fresh`): a hold's or inner job's links neither count nor lead to the held
tasks, nor are up-links of the held tasks, and an inner job that they published is not in its holder's closure; a
move's links are kept links again; a task that counts only through the links is not live and has no edge, unless its
record's work keeps its edges counting (`Fresh.liveEdges`); the joins that the change resumed do not count, and those
scoped to the tasks it revived are dormant; and a published job's record has its job from before.
-/
def Readers.without [Monad m] (R : Readers m κ σ) (f : Fresh) : Readers m κ σ :=
  let before (edges : List (Target κ σ × Option Nat)) := edges.filter fun (_, token?) =>
    !token?.any fun t => f.revived.contains t && !f.liveEdges.contains t
  {R with
  edges := fun r => do return before (← R.edges r)
  settledEdges := fun r => do return before (← R.settledEdges r)
  links := fun r => do return (← R.links r).filter fun link => !f.links.contains link && !f.moved.contains link
  keptLinks := fun token => do
    let kept := (← R.keptLinks token).filter fun held => !f.links.contains (token, held)
    return kept ++ f.moved.filterMap fun (holder, held) => if holder == token then some held else none
  token := fun id => do
    if f.revived.contains id then return none
    return (← R.token id).map fun view => {view with inner := view.inner.filter fun t => !f.links.contains (id, t)}
  holders := fun id => do
    let up ← R.holders id
    let made := up.links.filter fun (holder, _) => f.links.contains (holder, id)
    if made.isEmpty then return up
    return {
      links := up.links.filter fun (holder, _) => !f.links.contains (holder, id)
      members := made.foldl (init := up.members) fun members link => members.erase link}
  joins := do
    return f.joins.foldl (init := ← R.joins) fun joins id =>
      match joins[id]? with
      | some j => joins.insert id {j with counted := false}
      | none => joins
  joinLife := fun id => do
    if let some j := (← R.joins)[id]? then
      if j.scope?.any f.revived.contains then return .dormant
    R.joinLife id
  job := fun r => match f.job? with
    | some (published, before) => if r == published then pure before else R.job r
    | none => R.job r}

/-- What one check has read of the runtime's edges and tokens. -/
structure Reads (κ σ : Type) where
  edges : Std.HashMap RecId (List (Target κ σ × Option Nat)) := {}
  tokens : Std.HashMap Nat (Option TokenView) := {}

def checkReaders {n : Type → Type} [Monad n] [TableStore κ σ n]
    (readEdges : RecId → n (List (Target κ σ × Option Nat)))
    (ended jobEnded : RecId → n Bool) (snapEnded : σ → n Bool) (snapId : σ → Nat)
    (snapTokens : σ → List Nat) (joinLife : JoinId → n JoinLife) (readToken : Nat → n (Option TokenView))
    (holdersByLife := true) (readSettled : RecId → n (List (Target κ σ × Option Nat)) := readEdges) :
    Readers (StateT (Reads κ σ) n) κ σ where
  holdersByLife := holdersByLife
  edges r := do
    if let some es := (← get).edges[r]? then return es
    let es ← StateT.lift (readEdges r)
    modify fun reads => {reads with edges := reads.edges.insert r es}
    return es
  settledEdges r := StateT.lift (readSettled r)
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
  jobRecords id := StateT.lift do return (← TableStore.jobRecords? id).getD []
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
Whether `key` counts as a stack key of `j`: through its own entry in `stackLives`, the record and life that made its edge,
while that record is in that life and counts, so a later life or another attempt of the key does not bring the edge
back. A key with no entry, fetched inline with no record, does not count, so a join without stamps counts no stack key.
A root join's stack edges were made outside every record's work, so they never count.
-/
def stackKeyCounts [Monad m] (R : Readers m κ σ) (j : Join κ) (key : κ) : m Bool := do
  if j.owner?.isNone then return false
  j.stackLives.anyM fun (k, r, life) => do
    if k != key then return false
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
job closure (`creation`), its record's creation edges.
-/
public structure Node where
  record : RecId
  token? : Option Nat := none
  creation : Bool := false
  deriving BEq, Hashable, Repr

/-- A step of the search's graph, from a node. -/
public inductive Witness (κ σ : Type) where
  /-- An edge of `source`'s present life, consed by `token?`'s work (`none`: the record's creation). -/
  | edge (source : RecId) (token? : Option Nat) (target : Target κ σ)
  /-- An edge of `token`'s from an ended life of its record, read at `token`'s node while `token` lives. -/
  | kept (token : Nat) (target : Target κ σ)
  /-- From `record`'s node to the creation node of `token`, in the closure of the record's job. -/
  | job (record : RecId) (token : Nat)
  /-- `holder`'s link to `held`. -/
  | hold (holder : Nat) (held : Nat)
  deriving BEq, Repr

def Witness.target? : Witness κ σ → Option (Target κ σ)
  | .edge _ _ target | .kept _ target => some target
  | .job .. | .hold .. => none

def Witness.isHold : Witness κ σ → Bool
  | .hold .. => true
  | _ => false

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

/--
What erasure compares a judged walk's positions by, so that a position of the join's chain and a node of the walk are
one place exactly when they are one node.
-/
public inductive WalkPlace where
  /--
  A record node in a life: a walk's node in its present life, a stack key or the owner in the life that `chainKey`
  gives, a hold chain's top holder in its present life.
  -/
  | life (record : RecId) (life : Nat)
  /--
  A token node: a walk's, entered by a closure step or a hold step, or a hold chain's inner holder or joining cell.
  -/
  | node (node : Node)
  deriving BEq, Hashable, Repr

/-- The check whose refusal a `Verdict` is. -/
public inductive CheckKind where
  /-- A fetch edge's check (`checkFetchM`). -/
  | fetch
  /-- `joinM`'s scan of the chains of the join that it proposes. -/
  | join
  /-- `joinM`'s check of the owner's own edge into the joined key against the other joins. -/
  | joinOwnEdge
  /-- A hold's, an inner job's or a move's check (`checkJoinsM` with a `Fresh` without `job?`). -/
  | hold
  /-- A published job's check (`checkJoinsM` with `Fresh.job?`). -/
  | publish
  /-- A check of every counted join (`checkJoinsM` without a `Fresh`). -/
  | all
  deriving BEq, Repr

public inductive NameKind where
  /-- The cycle that erasure gives from the checked position, which keeps a counted join's step. -/
  | first
  /-- A cycle that erasure gives from a counted join's step, when the one from the checked position keeps none. -/
  | second
  deriving BEq, Repr

/-- A position of a judged walk's cycle. -/
public structure WalkPos (κ σ : Type) where
  /--
  The search node. A chain position's is the node of the work that waits there: a stack key's record node that
  `chainKey` gives; in a hold chain, the top holder's record node, then each holder cell below it at its token node,
  as a hold step enters it, then the joining cell's token node; after a stack chain or none, the owner's record node.
  -/
  node : Node
  place : WalkPlace
  /--
  The key that the name lists here. `none` at a walk's token node that a hold step entered, which is credited to its
  holder; at a hold chain's cell whose link does not count, which the walk goes on past, or, in a chain that
  `closingSegment` builds, whose key is not in the join's stack list; and at the joining cell unless `ownerOn` gives
  the owner's key and no other position lists it.
  -/
  key? : Option κ
  /--
  The step to the next position (the last position's to the first): a step of the search's graph, or `none` for a step
  of the join's chain. An edge into a key goes on to a counting record of the key, or from the walk's last node closes
  the cycle at a closing key or by the owner's own edge into the joined key.
  -/
  step : Option (Witness κ σ)
  /-- The step is a counted join's step: a step of its chain, its owner's own edge, or a root join's edge into its key. -/
  joinStep : Bool := false
  /-- The step is something that the check checked. -/
  checked : Bool := false
  deriving Repr

/--
A check's refusal: the closed walk that it judged and the name that it reports. The walk starts at the joined record's
node, takes the found walk's steps, closes into the join's chain at its closing key and follows the chain inward, through
the owner's key while its stack edge counts, back to the joined key.
-/
public structure Verdict (κ σ : Type) where
  check : CheckKind
  join : Join κ
  /-- `none` for `joinM`'s scan of the join that it proposes. -/
  joinId? : Option JoinId
  walk : List (WalkPos κ σ)
  /-- The checked position that the search started from, where the naming rule's first erasure starts. -/
  checkedFrom : Nat
  /-- The position that the name's erasure started at. -/
  start : Nat
  kind : NameKind
  /--
  The keys of the node-simple cycle that erasure leaves, from the joined key when the cycle passes it, closed; a key
  repeats only where the cycle passes two nodes of it.
  -/
  name : List κ
  deriving Repr

/--
A closed walk that a search found: its nodes, the step from each (the last closes at `closing`), and with a checked step,
that step's index.
-/
structure Found (κ σ : Type) where
  walk : List Node
  edges : List (Witness κ σ)
  closing : κ
  checkedStep? : Option Nat := none

/-- The records of the walk's nodes but those that a hold step entered, which are attributed to their holders. -/
def Found.records (found : Found κ σ) : List RecId :=
  (found.walk.zip (none :: found.edges.map some)).filterMap fun (node, into?) =>
    if into?.any (·.isHold) then none else some node.record

/-- A walk from a search's start to a node, with the step from each node before it. -/
structure Path (κ σ : Type) where
  walk : List Node
  edges : List (Witness κ σ)

/-- `path`, then `step` from its last node, which enters `tail`'s walk or closes. -/
def Path.join (path : Path κ σ) (step : Witness κ σ) (tail : Found κ σ) : Found κ σ :=
  {walk := path.walk ++ tail.walk, edges := path.edges ++ step :: tail.edges, closing := tail.closing,
   checkedStep? := some (path.walk.length - 1)}

/-- Searches must report a finished life even when its own finish map has not run yet. -/
structure Progress where
  debit : Nat := 0
  finished : List RecId := []
  deriving Inhabited

def Progress.apply (p : Progress) (u : Outcome α) : Progress :=
  {debit := p.debit + u.endedJoins, finished := u.finished ++ p.finished}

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

/-- The walk from a search's start to `node`, through the parents that the search recorded. -/
def unwind (parents : Std.HashMap Node (Node × Witness κ σ)) :
    Nat → Node → List Node → List (Witness κ σ) → List Node × List (Witness κ σ)
  | 0, node, walk, edges => (node :: walk, edges)
  | fuel + 1, node, walk, edges =>
    match parents[node]? with
    | some (parent, edge) => unwind parents fuel parent (node :: walk) (edge :: edges)
    | none => (node :: walk, edges)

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
search's cycle. It enqueues no record or creation node of a key in `avoid`.
-/
def expand [Monad m] (R : Readers m κ σ) (blocked : Std.HashSet Nat)
    (stack : List κ) (own? : Option (OwnEdge κ)) (allowSnapshots : Bool) (avoid : List κ) (node : Node)
    (es : List (Witness κ σ × Target κ σ)) (state : Frontier (κ := κ) (σ := σ)) :
    m (Except (Witness κ σ × κ) (Frontier (κ := κ) (σ := σ))) := do
  let avoided (r : RecId) : m Bool := do
    if avoid.isEmpty then return false
    return (← R.key? r).any avoid.contains
  let mut state := state
  for (witness, target) in es do
    match target with
    | .key k =>
      if stack.contains k || own?.any (·.closes witness k) then return .error (witness, k)
      for r in ← R.live k do
        if ← recordCounts R r then
          unless ← avoided r do state := enqueue state node {record := r} witness
    | .snapshot snapshot =>
      if allowSnapshots && !blocked.contains (R.snapId snapshot) then
        unless ← R.snapEnded snapshot do
          for (token, view) in ← closureFrom R state.2.2 (R.snapTokens snapshot) {} #[] do
            unless ← avoided view.record do
              state := enqueue state node {record := view.record, token? := some token, creation := true} witness
  if node.token?.isNone then
    let job ← R.job node.record
    for (token, view) in ← closureFrom R state.2.2 job {} #[] do
      unless ← avoided view.record do
        state := enqueue state node {record := view.record, token? := some token, creation := true}
          (.job node.record token)
  for (holder, held) in ← nodeLinks R node do
    if (← liveToken R holder).isSome then
      if let some view ← liveToken R held then
        state := enqueue state node {record := view.record, token? := some held} (.hold holder held)
  return .ok state

/-- A breadth-first search from `queue` for an edge that closes at a key of `stack` or by `own?`. -/
partial def searchClosing [Monad m] (R : Readers m κ σ) (blocked : Std.HashSet Nat) (stack : List κ)
    (own? : Option (OwnEdge κ)) (allowSnapshots : Bool) (avoid : List κ) (queue : Array Node) (i : Nat)
    (parents : Std.HashMap Node (Node × Witness κ σ)) (seen : Std.HashSet Node) : m (Option (Found κ σ)) := do
  let some node := queue[i]? | return none
  match ← expand R blocked stack own? allowSnapshots avoid node (← nodeEdges R node) (queue, parents, seen) with
  | .error (witness, k) =>
    let (walk, edges) := unwind parents seen.size node [] [witness]
    return some {walk, edges, closing := k}
  | .ok (queue, parents, seen) => searchClosing R blocked stack own? allowSnapshots avoid queue (i + 1) parents seen

/-- `searchClosing` from the nodes of `starts` that count, but the record and creation nodes of `avoid`'s keys. -/
def findFrom [Monad m] (R : Readers m κ σ) (blocked : Std.HashSet Nat) (stack : List κ) (own? : Option (OwnEdge κ))
    (allowSnapshots : Bool) (avoid : List κ) (starts : List Node) : m (Option (Found κ σ)) := do
  let mut queue : Array Node := #[]
  let mut seen : Std.HashSet Node := {}
  for node in starts do
    if seen.contains node then continue
    unless node.token?.isSome || (← recordCounts R node.record) do continue
    if !avoid.isEmpty then
      if (← R.key? node.record).any avoid.contains then continue
    queue := queue.push node
    seen := seen.insert node
  searchClosing R blocked stack own? allowSnapshots avoid queue 0 {} seen

/-- Where a search for an element's step stops: at a node that has the step. -/
inductive Goal (κ σ : Type) where
  /--
  An edge of `source`'s into `target`, matched by that pair: with `atRecord` only at the record node, where a (d) step
  is; else at any node of `source` that reads the edge, as a fetch's edge is met.
  -/
  | edge (source : RecId) (target : Target κ σ) (atRecord : Bool)
  /-- `holder`'s link to `held`: at the holder's record node with `atRecord`, at its token nodes with `atToken`. -/
  | hold (holder held : Nat) (atRecord atToken : Bool)
  /-- The node itself; the caller takes the step. -/
  | node (node : Node)
  /-- An edge into the snapshot `id`. -/
  | snapshot (id : Nat)

/-- `goal`'s step at `node`, if it has one there: the step, and the node that it enters unless it is an edge. -/
def goalStep [Monad m] (R : Readers m κ σ) (blocked : Std.HashSet Nat) (allowSnapshots : Bool) (goal : Goal κ σ)
    (node : Node) (es : List (Witness κ σ × Target κ σ)) : m (Option (Option (Witness κ σ × Option Node))) := do
  match goal with
  | .edge source target atRecord =>
    if source != node.record || (atRecord && node.token?.isSome) then return none
    return (es.find? fun (_, t) => allowedTarget allowSnapshots t && sameTarget R.snapId t target).map
      fun (witness, _) => some (witness, none)
  | .hold holder held atRecord atToken =>
    let newHere := if node.token?.isNone then atRecord else atToken
    unless newHere do return none
    unless (← nodeLinks R node).contains (holder, held) do return none
    if (← liveToken R holder).isNone then return none
    let some view ← liveToken R held | return none
    return some (some (.hold holder held, some {record := view.record, token? := some held}))
  | .node goal => return if node == goal then some none else none
  | .snapshot id =>
    if !allowSnapshots || blocked.contains id then return none
    for (witness, target) in es do
      if let .snapshot snapshot := target then
        if R.snapId snapshot == id && !(← R.snapEnded snapshot) then return some (some (witness, none))
    return none

/--
A breadth-first search from `queue`, which closes nowhere, for a node with `goal`'s step: the walk to that node, and the
step. A search that meets nothing returns every node that it saw, from none of which the goal is met.
-/
partial def searchGoal [Monad m] (R : Readers m κ σ) (blocked : Std.HashSet Nat) (allowSnapshots : Bool)
    (goal : Goal κ σ) (queue : Array Node) (i : Nat) (parents : Std.HashMap Node (Node × Witness κ σ))
    (seen : Std.HashSet Node) : m (Except (Std.HashSet Node) (Path κ σ × Option (Witness κ σ × Option Node))) := do
  let some node := queue[i]? | return .error seen
  let es ← nodeEdges R node
  if let some step? ← goalStep R blocked allowSnapshots goal node es then
    let (walk, edges) := unwind parents seen.size node [] []
    return .ok ({walk, edges}, step?)
  match ← expand R blocked [] none allowSnapshots [] node es (queue, parents, seen) with
  | .error _ => return .error seen
  | .ok (queue, parents, seen) => searchGoal R blocked allowSnapshots goal queue (i + 1) parents seen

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
A holder cell of a hold chain, as a judged walk passes it: the key that the chain lists there, none where the cell's link
does not count and the walk goes on past it; the cell's record; and its token.
-/
public abbrev HoldCell (κ : Type) := Option κ × RecId × Nat

/-- The holder cells from `token` down the holds that `holdChain` recorded. -/
partial def keysDown [Monad m] (R : Readers m κ σ) (below : Std.HashMap Nat (Nat × RecId × Bool))
    (token : Nat) : m (List (HoldCell κ)) := do
  let some (held, record, counts) := below[token]? | return []
  let key? ← if counts then R.key? record else pure none
  return (key?, record, token) :: (← keysDown R below held)

/--
The holds from the nearest living holder whose key is `closing`, through a link that counts, down to the token that
`queue` starts with, as `holderChain` walks them: on past a living holder whose link does not count, which lists no key.
The search is breadth-first, so the chain is the shortest one and the same on every run.
-/
partial def holdChain [Monad m] (R : Readers m κ σ) (closing : κ) (queue : Array Nat) (i : Nat)
    (below : Std.HashMap Nat (Nat × RecId × Bool)) : m (List (HoldCell κ)) := do
  let some held := queue[i]? | return []
  let mut queue := queue
  let mut below := below
  for (holder, record) in (← R.holders held).links do
    if queue.contains holder || (← liveToken R holder).isNone then continue
    let counts ← holdCounts R holder held record
    below := below.insert holder (held, record, counts)
    queue := queue.push holder
    if counts && (← R.key? record) == some closing then return ← keysDown R below holder
  holdChain R closing queue (i + 1) below

/--
The steps down the chains of holds above the tokens in `todo`, as `holdChain` walks them: each from the key of a living
holder whose link counts to the key paired with the token that it holds, on past a holder whose link does not count.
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
      if ← holdCounts R holder held record then
        let some key ← R.key? record | continue
        if key != below then out := (key, below) :: out
        next := (holder, key) :: next
      else next := (holder, below) :: next
    holdSteps R next (seen.insert held) out

/--
The steps of `j`'s chains that count: inward along the stack keys whose edges count to the joined key, and down each
chain of holds from a holder's key to the joining work's key, which a chain passes while its own edge counts and else
leaves for the joined key.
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
A key of a join's stack chain, with the record and the life whose work waits there.
-/
public abbrev ChainKey (κ : Type) := κ × RecId × Nat

/--
A join's chain from a closing key inward, as a judged walk passes it: stack keys at their records and lives, or a hold
chain's holder cells from its top holder down, after which the walk reaches the joining cell.
-/
public inductive Segment (κ : Type) where
  | stack (keys : List (ChainKey κ))
  | hold (cells : List (HoldCell κ))

/--
The record and life through which `j`'s chain passes `k`: its stamp, else the owner that a fallback pins, else a record
of `k` that counts, else the owner of that key.
-/
def chainKey [Monad m] (R : Readers m κ σ) (j : Join κ) (pinnedOwner : κ → Bool) (k : κ) :
    m (Option (ChainKey κ)) := do
  if let some (_, r, life) := j.stackLives.find? (·.1 == k) then return some (k, r, life)
  if pinnedOwner k then
    if let some owner := j.owner? then return some (k, owner, ← R.life owner)
  for r in ← R.live k do
    if ← recordCounts R r then return some (k, r, ← R.life r)
  if let some owner := j.owner? then
    if (← R.key? owner) == some k then return some (k, owner, ← R.life owner)
  return none

/-- The owner's key, record and life while its stack edge counts or a fallback pins it. -/
def ownerOn [Monad m] (R : Readers m κ σ) (j : Join κ) (stack : List κ) (fallback : Bool) : m (Option (ChainKey κ)) := do
  let some owner := j.owner? | return none
  let some k ← R.key? owner | return none
  unless stack.contains k && (fallback || (← stackKeyCounts R j k)) do return none
  chainKey R j (fun k' => fallback && k' == k) k

/--
`j`'s chain from `closing` inward, as a cycle that closes there passes it: along the stack keys whose edges count, or
down the holds from a holder of `closing`'s key, keeping the keys in `stack`. Empty when the cycle closes at the joined
key, by the owner's own edge or at a root join's key.
-/
def closingSegment [Monad m] (R : Readers m κ σ) (j : Join κ) (stack : List κ) (closing : κ) (fallback : Bool) :
    m (Segment κ) := do
  let joined? ← R.key? j.target
  if joined? == some closing then return .stack []
  let ownerKey? ← match j.owner? with
    | some r => R.key? r
    | none => pure none
  let pinnedOwner := fun k => fallback && ownerKey? == some k
  let callers ← (j.stack.filter fun k => joined? != some k && stack.contains k).eraseDups.filterM fun k => do
    return pinnedOwner k || (← stackKeyCounts R j k)
  if callers.contains closing then
    return .stack (← (closing :: (callers.takeWhile (· != closing)).reverse).filterMapM (chainKey R j pinnedOwner))
  let held ← match j.scope? with
    | some scope => holdChain R closing #[scope] 0 {}
    | none => pure []
  if held.isEmpty then return .stack (← chainKey R j pinnedOwner closing).toList
  return .hold (held.map fun (k?, r, h) => (k?.filter stack.contains, r, h))

/-- The place of a walk's node: a record node is its record in its present life, a token node is itself. -/
def placeOf [Monad m] (R : Readers m κ σ) (node : Node) : m WalkPlace := do
  if node.token?.isSome then return .node node
  return .life node.record (← R.life node.record)

/--
The judged walk's cycle (`Verdict.walk`): the found walk's nodes, then `segment?` or `j`'s chain from the closing key
inward (`closingSegment`). After stack keys or none, the owner's position at its record, while `ownerOn` holds and no
position has its key yet. A hold chain waits at its top holder's record node, passes each holder cell below it at its
token node and ends at the joining cell's token node, the owner's position there, with the owner's key under the same
conditions and else none.
-/
def walkCycle [Monad m] (R : Readers m κ σ) (j : Join κ) (stack : List κ) (found : Found κ σ) (fallback : Bool)
    (segment? : Option (Segment κ)) : m (Array (WalkPos κ σ)) := do
  let mut out : Array (WalkPos κ σ) := #[]
  let mut into? : Option (Witness κ σ) := none
  for (node, step) in found.walk.zip found.edges do
    let held := into?.any (·.isHold)
    let key? ← if held then pure none else R.key? node.record
    out := out.push {node, place := ← placeOf R node, key?, step := some step}
    into? := some step
  let segment ← match segment? with
    | some segment => pure segment
    | none => closingSegment R j stack found.closing fallback
  let owner? ← ownerOn R j stack fallback
  match segment with
  | .stack keys =>
    if keys.isEmpty then
      if let some last := out.back? then out := out.pop.push {last with joinStep := true}
    for (k, r, life) in keys do
      out := out.push {node := {record := r}, place := .life r life, key? := some k, step := none, joinStep := true}
    if let some (k, r, life) := owner? then
      unless out.any (·.key? == some k) do
        out := out.push {node := {record := r}, place := .life r life, key? := some k, step := none, joinStep := true}
  | .hold cells =>
    for ((key?, r, holder), i) in cells.zipIdx do
      if i == 0 then
        out := out.push {node := {record := r}, place := .life r (← R.life r), key?, step := none, joinStep := true}
      else
        let node : Node := {record := r, token? := some holder}
        out := out.push {node, place := .node node, key?, step := none, joinStep := true}
    if let some scope := j.scope? then
      let record := ((← R.token scope).map (·.record)).getD (j.owner?.getD j.target)
      let node : Node := {record, token? := some scope}
      let key? := owner?.bind fun (k, _, _) => if out.any (·.key? == some k) then none else some k
      out := out.push {node, place := .node node, key?, step := none, joinStep := true}
  return out

/-- `walk` with `checked` set where `isChecked` holds of a position and the next one. -/
def markChecked (walk : Array (WalkPos κ σ)) (isChecked : Nat → WalkPos κ σ → Option (WalkPos κ σ) → Bool) :
    Array (WalkPos κ σ) :=
  (walk.toList.zipIdx.map fun (pos, i) => {pos with checked := isChecked i pos walk[(i + 1) % walk.size]?}).toArray

/--
Erasure from position `s`: once round the cycle from `s`, a position at `s`'s place closes it, and one at a place already
kept cuts the kept list back to that entry, which keeps its first visit's position, whose key the name lists, and now
leaves by this position's step. Each kept entry as (its position, the position whose step it leaves by).
-/
def eraseFrom (walk : Array (WalkPos κ σ)) (s : Nat) : Array (Nat × Nat) := Id.run do
  let some first := walk[s]? | return #[]
  let mut kept : Array (WalkPlace × Nat × Nat) := #[(first.place, s, s)]
  for d in (List.range walk.size).drop 1 do
    let i := (s + d) % walk.size
    let some pos := walk[i]? | continue
    if pos.place == first.place then break
    match kept.findIdx? (·.1 == pos.place) with
    | some k =>
      let visit := (kept[k]?.map (·.2.1)).getD i
      kept := (kept.extract 0 k).push (pos.place, visit, i)
    | none => kept := kept.push (pos.place, i, i)
  return kept.map (·.2)

/-- The kept positions' keys, from the first that is the joined key when there is one, closed. -/
def keysOf (walk : Array (WalkPos κ σ)) (kept : Array (Nat × Nat)) (joined? : Option κ) : List κ :=
  let keys := kept.toList.filterMap fun (i, _) => walk[i]?.bind (·.key?)
  let named := match joined?.bind (fun k => keys.findIdx? (· == k)) with
    | some i => keys.drop i ++ keys.take i
    | none => keys
  named ++ named.head?.toList

/--
The naming rule: the cycle that erasure gives from the checked position when it keeps a counted join's step; else the
first that erasure gives from a counted join's step, in walk order, that keeps a checked step, else the first of those.
-/
def nameWalk (walk : Array (WalkPos κ σ)) (checkedFrom : Nat) (joined? : Option κ) : NameKind × Nat × List κ :=
  let joinStep (i : Nat) := (walk[i]?.map (·.joinStep)).getD false
  let checked (i : Nat) := (walk[i]?.map (·.checked)).getD false
  let first := eraseFrom walk checkedFrom
  if first.any (joinStep ·.2) then (.first, checkedFrom, keysOf walk first joined?) else
    let others := ((List.range walk.size).filter joinStep).map fun i => (i, eraseFrom walk i)
    match others.find? (fun (_, kept) => kept.any (checked ·.2)) <|> others.head? with
    | some (i, kept) => (.second, i, keysOf walk kept joined?)
    | none => (.first, checkedFrom, keysOf walk first joined?)

/-- An element of N₀, or a fetch's edge, that a check searches from: a step at a node. -/
inductive Element (κ σ : Type) where
  /--
  An edge of `source`'s into `target`, met by that pair. For (d), `token?` is the revived task, and the element is the
  record node's step into `target` through any edge.
  -/
  | edge (source : RecId) (token? : Option Nat) (target : Target κ σ)
  /--
  (a) or (c): `holder`'s link to `held`, as a step at the holder's record node (`atRecord`) or token nodes (`atToken`)
  where it newly counts.
  -/
  | hold (holder held : Nat) (atRecord atToken : Bool)
  /-- (e*), or a published job: job steps from `record`'s node into the creation nodes of `tokens`. -/
  | job (record : RecId) (tokens : List Nat)
  /-- (e*): snapshot steps of an edge into the snapshot of `ref`, into the creation nodes of `tokens`. -/
  | snapshot (ref : SnapRef) (tokens : List Nat)

def Element.goal : Element κ σ → Goal κ σ
  | .edge source token? target => .edge source target token?.isSome
  | .hold holder held atRecord atToken => .hold holder held atRecord atToken
  | .job record _ => .node {record}
  | .snapshot ref _ => .snapshot ref.id

/-- Whether the step `witness` from `node`, into `next?`, is the element `e`. -/
def Element.has (snapId : σ → Nat) (e : Element κ σ) (node : Node) (witness : Witness κ σ) (next? : Option Node) :
    Bool :=
  match e, witness with
  | .hold holder held atRecord atToken, .hold holder' held' =>
    holder == holder' && held == held' && (if node.token?.isNone then atRecord else atToken)
  | .edge source _ target, .edge source' _ target' =>
    node == ({record := source} : Node) && source == source' && sameTarget snapId target target'
  | .job record tokens, .job record' token =>
    node == ({record} : Node) && record == record' && tokens.contains token
  | .snapshot ref tokens, .edge _ _ (Target.snapshot snap) =>
    snapId snap == ref.id && (next?.bind (·.token?)).any tokens.contains
  | _, _ => false

/--
Whether a hold's or a published job's check checked the step from `pos` to `next?`: an element of N₀, a new step of the
join's hold chains (`pairs`) from `pos`'s key to `nextKey?`, the next key that the cycle lists, past holder cells that
list none, or any step of a join that the change made count (`forced`).
-/
def heldChecked (snapId : σ → Nat) (elements : Array (Element κ σ)) (pairs : List (κ × κ)) (forced : Bool)
    (pos : WalkPos κ σ) (next? : Option (WalkPos κ σ)) (nextKey? : Option κ) : Bool :=
  match pos.step with
  | some witness => (forced && pos.joinStep) || elements.any (·.has snapId pos.node witness (next?.map (·.node)))
  | none => forced || (match pos.key?, nextKey? with
    | some a, some b => pairs.contains (a, b)
    | _, _ => false)

/-- The key of the first position after `i`, round the cycle, that lists one. -/
def nextKey (walk : Array (WalkPos κ σ)) (i : Nat) : Option κ :=
  ((List.range walk.size).drop 1).findSome? fun d => walk[(i + d) % walk.size]?.bind (·.key?)

/--
What a check's search judged: the closed walk, the chain that it closes along when not `closingSegment`'s, the checked
position that the search started from when not the first counted join's step, and the join's new hold-chain steps.
-/
structure Judged (κ σ : Type) where
  found : Found κ σ
  segment? : Option (Segment κ) := none
  checkedAt? : Option Nat := none
  pairs : List (κ × κ) := []

/-- The verdict of a check of kind `kind` on what its search judged, with `j`'s chains in `stack`. -/
def judgeFound [Monad m] (R : Readers m κ σ) (kind : CheckKind) (elements : Array (Element κ σ)) (j : Join κ)
    (joinId? : Option JoinId) (stack : List κ) (fallback : Bool) (judged : Judged κ σ) (forced : Bool) :
    m (Verdict κ σ) := do
  let found := judged.found
  let walk ← walkCycle R j stack found fallback judged.segment?
  let walk := markChecked walk fun i pos next? => match kind with
    | .fetch | .joinOwnEdge => found.checkedStep? == some i
    | .join | .all => pos.joinStep
    | .hold | .publish => heldChecked R.snapId elements judged.pairs forced pos next? (nextKey walk i)
  let firstJoin := ((List.range walk.size).find? fun i => (walk[i]?.map (·.joinStep)).getD false).getD 0
  let checkedFrom := judged.checkedAt?.getD firstJoin
  let (nameKind, start, name) := nameWalk walk checkedFrom (← R.key? j.target)
  return {check := kind, join := j, joinId?, walk := walk.toList, checkedFrom, start, kind := nameKind, name}

def closingFrom [Monad m] (R : Readers m κ σ)
    (blocked : Std.HashSet Nat) (stack : List κ) (own? : Option (OwnEdge κ))
    (allowSnapshots : Bool) : Target κ σ → m (Option (Found κ σ))
  | .key k => do
    if stack.contains k then
      return some {walk := [], edges := [], closing := k}
    findFrom R blocked stack own? allowSnapshots [] ((← R.live k).map fun r => {record := r})
  | .snapshot snapshot => do
    if !allowSnapshots || blocked.contains (R.snapId snapshot) || (← R.snapEnded snapshot) then return none
    let starts := (← closure R (R.snapTokens snapshot) {} #[]).toList.map fun (token, view) =>
      {record := view.record, token? := some token, creation := true}
    findFrom R blocked stack own? true [] starts

partial def joinLoop [Monad m] (R : Readers m κ σ) (j : Join κ)
    (p : Progress) (blocked : Std.HashSet Nat) : m (Progress × Option (Verdict κ σ)) := do
  let p ← pruneJoins R p
  if !(← mayClose R blocked j) then return (p, none)
  let (stack, pinned) ← joinStack R j false
  let (closeAt, own?) ← closers R j stack
  let some found ← findFrom R blocked closeAt own? true [] [{record := j.target}]
    | return (p, none)
  let (retiredProgress, retired) ← retireEnded R p (found.records ++ (← closingRecords R pinned found.closing))
  if retired then return ← joinLoop R j retiredProgress blocked
  let (blocked, valid) ← revalidate R blocked found.edges
  if !valid then return ← joinLoop R j p blocked
  return (p, some (← judgeFound R .join #[] j none stack false {found} false))

/-- The creation nodes of the living tokens of `tokens`. -/
def creationNodes [Monad m] (R : Readers m κ σ) (tokens : List Nat) : m (List Node) :=
  tokens.filterMapM fun t => do
    return (← liveToken R t).map fun view => {record := view.record, token? := some t, creation := true}

/--
The search from a step element, as a fetch's check searches from its edge: from the joined record to a node with the
element's step, the step, then from where it leads to a closing key of `j` or its own edge. `missed` are nodes from which
an earlier search for this element met nothing; a search that meets nothing returns the nodes it saw.
-/
def searchElement [Monad m] (R : Readers m κ σ) (blocked : Std.HashSet Nat) (j : Join κ) (stack : List κ)
    (life : JoinLife) (e : Element κ σ) (missed : Std.HashSet Node) :
    m (Except (Std.HashSet Node) (Option (Found κ σ))) := do
  let start : Node := {record := j.target}
  if missed.contains start then return .error missed
  unless ← recordCounts R j.target do return .ok none
  let (closeAt, own?) ← closers R j stack
  let allowSnapshots := life == .live
  match ← searchGoal R blocked allowSnapshots e.goal #[start] 0 {} (missed.insert start) with
  | .error seen => return .error seen
  | .ok (path, step?) =>
    let tail := fun (starts : List Node) => findFrom R blocked closeAt own? allowSnapshots [] starts
    match e, step? with
    | .edge _ _ target, some (step, _) =>
      -- A new edge that is the join's own edge into the joined key is the join's link: it closes here.
      if let (.key k, some own, some node) := (target, own?, path.walk.getLast?) then
        let es ← nodeEdges R node
        if let some (witness, _) := es.find? fun (w, t) => sameTarget R.snapId t target && own.closes w k then
          let edges := path.edges ++ [witness]
          return .ok (some {walk := path.walk, edges, closing := k, checkedStep? := some (path.walk.length - 1)})
      let some rest ← closingFrom R blocked closeAt own? allowSnapshots target | return .ok none
      return .ok (some (path.join step rest))
    | .hold .., some (step, some next) =>
      let some rest ← tail [next] | return .ok none
      return .ok (some (path.join step rest))
    | .job record tokens, _ =>
      let some rest ← tail (← creationNodes R tokens) | return .ok none
      let some token := rest.walk.head?.bind (·.token?) | return .ok none
      return .ok (some (path.join (.job record token) rest))
    | .snapshot _ tokens, some (step, _) =>
      let some rest ← tail (← creationNodes R tokens) | return .ok none
      return .ok (some (path.join step rest))
    | _, _ => return .ok none

/-- The snapshot of a snapshot edge, while that edge counts at its record or, kept, at its token. -/
def resolveSnap [Monad m] (R : Readers m κ σ) (ref : SnapRef) : m (Option σ) := do
  for (target, _) in ← R.edges ref.source do
    if let .snapshot snapshot := target then
      if R.snapId snapshot == ref.id then return some snapshot
  let some token := ref.token? | return none
  if (← liveToken R token).isNone then return none
  for target in ← R.kept token do
    if let .snapshot snapshot := target then
      if R.snapId snapshot == ref.id then return some snapshot
  return none

/--
What lies above the tokens in `todo` through their holders, transitively: the records whose jobs list one of these
tokens, the records whose present-life links hold one, and the snapshot edges that name one.
-/
partial def above [Monad m] (R : Readers m κ σ) (todo : List Nat) (seen : Std.HashSet Nat)
    (jobs links : Array RecId) (snaps : Array SnapRef) : m (Array RecId × Array RecId × Array SnapRef) := do
  match todo with
  | [] => return (jobs, links, snaps)
  | t :: rest =>
    if seen.contains t then return ← above R rest seen jobs links snaps
    let seen := seen.insert t
    let some view ← liveToken R t | return ← above R rest seen jobs links snaps
    let mut jobs := jobs
    let mut links := links
    let mut snaps := snaps
    let mut next := rest
    for r in ← R.jobRecords t do
      unless jobs.contains r do jobs := jobs.push r
    for ref in view.snapshots do
      unless snaps.contains ref do snaps := snaps.push ref
    for (holder, record) in (← R.holders t).links do
      if (← liveToken R holder).isNone then continue
      if (← R.links record).contains (holder, t) then
        unless links.contains record do links := links.push record
      next := holder :: next
    above R next seen jobs links snaps

/-- The tokens in the closure of `roots` with `R` that are not in the closure of `before` with `old`. -/
def newClosure [Monad m] (R old : Readers m κ σ) (roots before : List Nat) : m (List Nat) := do
  let had := (← closure old before {} #[]).foldl (fun had (t, _) => had.insert t) ({} : Std.HashSet Nat)
  return (← closure R roots {} #[]).toList.filterMap fun (t, _) => if had.contains t then none else some t

/--
(e*): the closure steps into tokens that are newly in a closure, from a record's node through its job or through a
snapshot edge, for the closures above the tokens in `changed`.
-/
def closureElements [Monad m] (R old : Readers m κ σ) (blocked : Std.HashSet Nat) (changed : List Nat) :
    m (Array (Element κ σ)) := do
  let (jobs, _, snaps) ← above R changed {} #[] #[] #[]
  let mut out : Array (Element κ σ) := #[]
  for r in jobs do
    unless ← recordCounts R r do continue
    let tokens ← newClosure R old (← R.job r) (← old.job r)
    unless tokens.isEmpty do out := out.push (.job r tokens)
  for ref in snaps do
    let some snapshot ← resolveSnap R ref | continue
    if blocked.contains ref.id || (← R.snapEnded snapshot) then continue
    let tokens ← newClosure R old (R.snapTokens snapshot) (R.snapTokens snapshot)
    unless tokens.isEmpty do out := out.push (.snapshot ref tokens)
  return out

/--
Where `holder`'s link to `held` makes a hold step count that did not count just before, at node grain: at the holder's
record node unless, with `old`, that node already stepped into `held`'s node through another link; at the holder's token
nodes unless, with `old`, they already listed the link, as a move's kept link.
-/
def newHoldSteps [Monad m] (R old : Readers m κ σ) (holder held : Nat) : m (Bool × Bool) := do
  let some view ← liveToken R holder | return (false, false)
  let heldBefore := (← liveToken old held).isSome
  let links ← R.links view.record
  let oldLinks ← old.links view.record
  let atRecord ← if !links.contains (holder, held) then pure false
    else if !heldBefore then pure true
    else oldLinks.allM fun (h, d) => do return d != held || (← liveToken old h).isNone
  let listed := ((links.filter (·.1 == holder)).map (·.2) ++ (← R.keptLinks holder)).contains held
  let listedBefore := ((oldLinks.filter (·.1 == holder)).map (·.2) ++ (← old.keptLinks holder)).contains held
  let atToken := listed && !(heldBefore && (← liveToken old holder).isSome && listedBefore)
  return (atRecord, atToken)

/--
N₀'s parts (a), (c), (d) and (e*) for a hold's, an inner job's or a move's change `f`, with `old` the readers without it:
its own and moved links, the links into and out of the tasks it revived, each where its step newly counts, the revived
tasks' edges at their records' nodes, and the closure steps into tokens newly in a closure.
-/
def stepElements [Monad m] (R old : Readers m κ σ) (blocked : Std.HashSet Nat) (f : Fresh) :
    m (Array (Element κ σ)) := do
  let mut holds : Array (Nat × Nat) := #[]
  for (holder, held) in f.links ++ f.moved do
    if (← liveToken R holder).isSome && (← liveToken R held).isSome && !holds.contains (holder, held) then
      holds := holds.push (holder, held)
  for t in f.revived do
    let some view ← liveToken R t | continue
    for (holder, _) in (← R.holders t).links do
      if (← liveToken R holder).isSome && !holds.contains (holder, t) then holds := holds.push (holder, t)
    let mine := ((← R.links view.record).filter (·.1 == t)).map (·.2) ++ (← R.keptLinks t)
    for held in mine do
      if (← liveToken R held).isSome && !holds.contains (t, held) then holds := holds.push (t, held)
  let mut out : Array (Element κ σ) := #[]
  for (holder, held) in holds do
    let (atRecord, atToken) ← newHoldSteps R old holder held
    if atRecord || atToken then out := out.push (.hold holder held atRecord atToken)
  for t in f.revived do
    if f.liveEdges.contains t then continue
    let some view ← liveToken R t | continue
    -- At node grain the record node's step into a target is new unless it took that step before through a settled edge.
    unless ← recordCounts R view.record do continue
    let before ← old.settledEdges view.record
    for (target, token?) in ← R.edges view.record do
      if token? != some t || before.any (sameTarget R.snapId ·.1 target) then continue
      let dup := out.any fun
        | .edge r _ t' => r == view.record && sameTarget R.snapId t' target
        | _ => false
      unless dup do out := out.push (.edge view.record (some t) target)
  let mut changed := f.revived
  for (holder, held) in f.links do
    if let some view ← R.token holder then
      if view.inner.contains held then changed := held :: changed
  return out ++ (← closureElements R old blocked changed)

/-- A published job's check's elements: the job steps from its record's node into the tokens newly in its closure. -/
def publishElements [Monad m] (R old : Readers m κ σ) (f : Fresh) : m (Array (Element κ σ)) := do
  let some (record, _) := f.job? | return #[]
  unless ← recordCounts R record do return #[]
  let tokens ← newClosure R old (← R.job record) (← old.job record)
  return if tokens.isEmpty then #[] else #[.job record tokens]

/-- The inner end of `j`'s hold chains: the joined key, then the owner's while its stack edge counts or a fallback pins it. -/
def chainBase [Monad m] (R : Readers m κ σ) (j : Join κ) (fallback : Bool) : m (List (ChainKey κ)) := do
  let some joined ← R.key? j.target | return []
  let base := [(joined, j.target, ← R.life j.target)]
  let some owner := j.owner? | return base
  let some ownerKey ← R.key? owner | return base
  if ownerKey == joined || !j.stack.contains ownerKey then return base
  unless fallback || (← stackKeyCounts R j ownerKey) do return base
  let some entry ← chainKey R j (fun k => fallback && k == ownerKey) ownerKey | return base
  return base ++ [entry]

/--
The steps of hold chains, as `holdSteps` walks them, each with its chain from the joined key out to its outer key and
the holder cells from the holder that gave that key down to the joining cell, as `walkCycle` passes them.
-/
partial def holdTree [Monad m] (R : Readers m κ σ) (todo : List (Nat × List (ChainKey κ) × List (HoldCell κ)))
    (seen : Std.HashSet Nat) (out : Array (List (ChainKey κ) × List (HoldCell κ))) :
    m (Array (List (ChainKey κ) × List (HoldCell κ))) := do
  match todo with
  | [] => return out
  | (held, chain, cells) :: rest =>
    if seen.contains held then return ← holdTree R rest seen out
    let mut next := rest
    let mut out := out
    for (holder, record) in (← R.holders held).links do
      if (← liveToken R holder).isNone then continue
      if ← holdCounts R holder held record then
        let some key ← R.key? record | continue
        let cells := (some key, record, holder) :: cells
        if chain.getLast?.map (·.1) == some key then next := (holder, chain, cells) :: next
        else
          let chain := chain ++ [(key, record, ← R.life record)]
          out := out.push (chain, cells)
          next := (holder, chain, cells) :: next
      else next := (holder, chain, (none, record, holder) :: cells) :: next
    holdTree R next (seen.insert held) out

/--
(f): the steps of `j`'s hold chains that `R` has and `old` lacks, each with its chain from the joined key out to its
outer key and the holder cells from the holder that gave that key down.
-/
def chainElements [Monad m] (R old : Readers m κ σ) (j : Join κ) (fallback : Bool) :
    m (Array (List (ChainKey κ) × List (HoldCell κ))) := do
  let some scope := j.scope? | return #[]
  let had ← chainSteps old j fallback
  let tree ← holdTree R [(scope, ← chainBase R j fallback, [])] {} #[]
  return tree.filter fun (chain, _) => match chain.reverse with
    | (outer, _, _) :: (inner, _, _) :: _ => !had.contains (outer, inner)
    | _ => false

/--
The searches from (f)'s chain steps of `j`, each a walk from the joined record to a key at or outside the step, avoiding
the record and creation nodes of the keys inside it: the new steps' key pairs, and the first walk found, with the chain
that it closes along and the step's outer position on it.
-/
def searchChains [Monad m] (R old : Readers m κ σ) (blocked : Std.HashSet Nat) (j : Join κ) (life : JoinLife) :
    m (List (κ × κ) × Option (Found κ σ × Segment κ × Nat)) := do
  let steps ← chainElements R old j (life == .fallback)
  let pairs := steps.toList.filterMap fun (chain, _) => match chain.reverse with
    | (outer, _, _) :: (inner, _, _) :: _ => some (outer, inner)
    | _ => none
  for (chain, cells) in steps do
    let some (outer, _, _) := chain.getLast? | continue
    let some (_, _, holder) := cells.head? | continue
    let outside ← (← holderChain R [holder] {} #[]).toList.filterMapM R.key?
    let inner := (chain.dropLast.drop 1).map (·.1)
    let some found ← findFrom R blocked (outer :: outside) none (life == .live) inner [{record := j.target}]
      | continue
    let down ← if found.closing == outer then pure [] else holdChain R found.closing #[holder] 0 {}
    return (pairs, some (found, .hold (down ++ cells), found.walk.length + down.length))
  return (pairs, none)

/-- An entry point of rule 1: a key, a live snapshot, or a counted join's joined record. -/
inductive Entry (κ : Type) where
  | key (k : κ)
  | snapshot (ref : SnapRef)
  | joined (record : RecId)
  deriving BEq

/-- Whether `r` is the joined record of a join that counts. -/
def joinedRecord [Monad m] (R : Readers m κ σ) (r : RecId) : m Bool := do
  let joins ← R.joins
  ((← R.index).byTarget.getD r {}).toList.anyM fun id => do
    let some j := joins[id]? | return false
    if !j.counted then return false
    let life ← R.joinLife id
    return life != .dormant && life != .ended

/-- The nodes that a walk enters by the entry point. -/
def entryStarts [Monad m] (R : Readers m κ σ) (blocked : Std.HashSet Nat) : Entry κ → m (List Node)
  | .key k => do
    return (← (← R.live k).filterM (recordCounts R)).map fun r => {record := r}
  | .joined r => do
    if (← recordCounts R r) && (← joinedRecord R r) then return [{record := r}] else return []
  | .snapshot ref => do
    let some snapshot ← resolveSnap R ref | return []
    if blocked.contains ref.id || (← R.snapEnded snapshot) then return []
    return (← closure R (R.snapTokens snapshot) {} #[]).toList.map fun (t, view) =>
      {record := view.record, token? := some t, creation := true}

/-- The nodes that `queue`'s nodes reach by hold steps and job steps. -/
partial def downReach [Monad m] (R : Readers m κ σ) (queue : Array Node) (i : Nat) (seen : Std.HashSet Node) :
    m (Array Node) := do
  let some node := queue[i]? | return queue
  let mut queue := queue
  let mut seen := seen
  let mut next : Array Node := #[]
  if node.token?.isNone then
    for (token, view) in ← closure R (← R.job node.record) {} #[] do
      next := next.push {record := view.record, token? := some token, creation := true}
  for (holder, held) in ← nodeLinks R node do
    if (← liveToken R holder).isSome then
      if let some view ← liveToken R held then next := next.push {record := view.record, token? := some held}
  for n in next do
    unless seen.contains n do
      queue := queue.push n
      seen := seen.insert n
  downReach R queue (i + 1) seen

/-- An edge as rule 1 compares it, whichever node reads it: its record and token, or its kept token, and its target. -/
def edgeId (snapId : σ → Nat) (witness : Witness κ σ) (target : Target κ σ) :
    Option RecId × Option Nat × Option κ × Nat :=
  let into : Option κ × Nat := match target with
    | .key k => (some k, 0)
    | .snapshot snapshot => (none, snapId snapshot)
  match witness with
  | .edge source token? _ => (some source, token?, into)
  | .kept token _ => (none, some token, into)
  | .job .. | .hold .. => (none, none, into)

/--
(R1-e) at one entry point: some edge is reachable from it through hold steps and job steps with `R` and was not with
`old`. An edge that `old` read at one node counted from the entry point already, so a node that `R` newly reaches and
that reads the same edge, such as the token node of a task whose edges its record's node reads, adds nothing.
-/
def newFromEntry [Monad m] (R old : Readers m κ σ) (blocked : Std.HashSet Nat) (e : Entry κ) : m Bool := do
  let reachedBy (R : Readers m κ σ) : m (Array Node) := do
    let starts ← entryStarts R blocked e
    downReach R starts.toArray 0 (starts.foldl (·.insert ·) {})
  let mut had : Std.HashSet (Option RecId × Option Nat × Option κ × Nat) := {}
  for node in ← reachedBy old do
    for (witness, target) in ← nodeEdges old node do
      had := had.insert (edgeId R.snapId witness target)
  (← reachedBy R).anyM fun node => do
    return (← nodeEdges R node).any fun (witness, target) => !had.contains (edgeId R.snapId witness target)

/--
Rule 1: the hold makes a join or an edge of started work count from a key that it did not count from at that moment,
read off N. (R1-j): a join that counts only since the change, or a join that gains a closing key. (R1-e): an edge step
newly reachable from an entry point, walking up to the entry points from the source node of every step element and from
the record of every revived task's edge that (d) considered.
-/
def ruleOne [Monad m] (R old : Readers m κ σ) (blocked : Std.HashSet Nat) (f : Fresh) (elements : Array (Element κ σ)) :
    m Bool := do
  if !f.joins.isEmpty then return true
  for (id, j) in ← R.joins do
    if !j.counted || j.scope?.isNone then continue
    let life ← R.joinLife id
    if life == .dormant || life == .ended then continue
    let (after, _) ← joinStack R j (life == .fallback)
    let (before, _) ← joinStack old j (life == .fallback)
    if after.any (!before.contains ·) then return true
  let mut tokens : List Nat := []
  let mut records : Array RecId := #[]
  let mut entries : Array (Entry κ) := #[]
  for e in elements do
    match e with
    | .hold holder _ atRecord atToken =>
      if atToken then tokens := holder :: tokens
      if atRecord then
        if let some view ← liveToken R holder then records := records.push view.record
    | .edge source _ _ | .job source _ => records := records.push source
    | .snapshot ref _ => entries := entries.push (.snapshot ref)
  -- An edge that (d) drops for a settled cover is still new by identity, and its record may be no other element's.
  for t in f.revived do
    if f.liveEdges.contains t then continue
    let some view ← liveToken R t | continue
    if (← R.edges view.record).any (·.2 == some t) then records := records.push view.record
  let (jobs, links, snaps) ← above R tokens {} #[] #[] #[]
  for r in records ++ jobs ++ links do
    unless ← recordCounts R r do continue
    if let some k ← R.key? r then
      unless entries.contains (.key k) do entries := entries.push (.key k)
    unless entries.contains (.joined r) do entries := entries.push (.joined r)
  for ref in snaps do
    unless entries.contains (.snapshot ref) do entries := entries.push (.snapshot ref)
  entries.anyM (newFromEntry R old blocked)

/-- What a check searches from. -/
inductive Origin (κ σ : Type) where
  /-- A fetch edge, or a joining owner's edge to the joined key. -/
  | edge (source : RecId) (target : Target κ σ)
  | fresh (fresh : Fresh)
  /-- Every counted join, for a check that is not told what changed. -/
  | all

/-- A join that the check searches whole: one that its change made count, whose every step it checked. -/
def Origin.forces (origin : Origin κ σ) (id : JoinId) : Bool :=
  match origin with
  | .edge .. => false
  | .fresh f => f.joins.contains id
  | .all => true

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
A check: for each candidate join, oldest first, a search from each element that the check checked, as a fetch's check
searches from its edge, or of the whole join when the change made it count; the first walk found is judged and named.
A restart after ending a join, retiring ended records, blocking ended snapshots or seeing a life or stack change starts
again at the join being checked: such a change adds no cycle through the joins before it, which the check already found
none through. An element's search that meets nothing leaves the nodes it saw to that element's searches from the later
joins, since none of them meets that element's goal either.
-/
partial def checkLoop [Monad m] (R : Readers m κ σ) (origin : Origin κ σ) (kind : CheckKind)
    (only? : Option (List JoinId)) (p : Progress) (blocked : Std.HashSet Nat) (start : JoinId := 0) :
    m (Progress × Option (Verdict κ σ)) := do
  let p ← pruneJoins R p
  let old := match origin with
    | .fresh f => R.without f
    | _ => R
  let elements ← match origin with
    | .edge source target => pure #[Element.edge source none target]
    | .fresh f => if f.job?.isSome then publishElements R old f else stepElements R old blocked f
    | .all => pure #[]
  if let .fresh f := origin then
    if kind == .hold then
      unless ← ruleOne R old blocked f elements do return (p, none)
  let ids ← candidates R blocked origin
  let ids := ids.filter fun id => start ≤ id && only?.all (·.contains id)
  let mut missed : Std.HashMap (Nat × Bool) (Std.HashSet Node) := {}
  for id in ids do
    let some j := (← R.joins)[id]? | continue
    if !j.counted then continue
    let life ← R.joinLife id
    if life == .dormant then continue
    if life == .ended then return ← checkLoop R origin kind only? (p.apply (← R.endJoin id)) blocked id
    let live := life == .live
    let fallback := life == .fallback
    let (stack, pinned) ← joinStack R j fallback
    let forced := origin.forces id
    let mut judged? : Option (Judged κ σ) := none
    if forced then
      let (closeAt, own?) ← closers R j stack
      if let some found ← findFrom R blocked closeAt own? live [] [{record := j.target}] then
        judged? := some {found}
    else
      let mut pairs : List (κ × κ) := []
      if kind == .hold then
        let (newPairs, chainFound?) ← searchChains R old blocked j life
        pairs := newPairs
        if let some (found, segment, checkedAt) := chainFound? then
          judged? := some {found, segment? := some segment, checkedAt? := some checkedAt, pairs}
      if judged?.isNone then
        for (e, i) in elements.toList.zipIdx do
          match ← searchElement R blocked j stack life e (missed.getD (i, live) {}) with
          | .error seen => missed := missed.insert (i, live) seen
          | .ok none => pure ()
          | .ok (some found) =>
            judged? := some {found, checkedAt? := found.checkedStep?, pairs}
            break
    let some judged := judged? | continue
    let found := judged.found
    let (retiredProgress, retired) ← retireEnded R p (found.records ++ (← closingRecords R pinned found.closing))
    if retired then return ← checkLoop R origin kind only? retiredProgress blocked id
    let (blocked, valid) ← revalidate R blocked found.edges
    if !valid then return ← checkLoop R origin kind only? p blocked id
    let currentLife ← R.joinLife id
    if currentLife == .dormant then continue
    if currentLife == .ended then return ← checkLoop R origin kind only? (p.apply (← R.endJoin id)) blocked id
    if currentLife == .fallback && usesSnapshot found then return ← checkLoop R origin kind only? p blocked id
    let (currentStack, _) ← joinStack R j (currentLife == .fallback)
    if !currentStack.contains found.closing then return ← checkLoop R origin kind only? p blocked id
    let verdict ← judgeFound R kind elements j (some id) currentStack (currentLife == .fallback) judged forced
    -- A hold's check reports only the name of the walk it judged; a stack or life that changed since judges it again.
    if kind == .hold then
      let judgedName := (← judgeFound R kind elements j (some id) stack fallback judged forced).name
      if judgedName != verdict.name then return ← checkLoop R origin kind only? p blocked id
    return (p, some verdict)
  return (p, none)

section Checks
variable {n : Type → Type} [Monad n] [TableStore κ σ n]

/-- The reached source's token filter must admit this edge, including an explicit snapshot target. -/
public def checkFetchM
    (edges : RecId → n (List (Target κ σ × Option Nat))) (ended jobEnded : RecId → n Bool)
    (snapEnded : σ → n Bool) (snapId : σ → Nat) (snapTokens : σ → List Nat)
    (joinLife : JoinId → n JoinLife) (token : Nat → n (Option TokenView))
    (source : RecId) (target : Target κ σ) (holdersByLife := true) : n (Outcome (Option (Verdict κ σ))) := do
  unless ← activeM source do return {value := none}
  let R := checkReaders edges ended jobEnded snapEnded snapId snapTokens joinLife token holdersByLife
  let (p, verdict?) ← (checkLoop R (.edge source target) .fetch none {} {}).run' {}
  return {value := verdict?, endedJoins := p.debit, finished := p.finished}

/--
A hold, a move, an inner job or a published job can make more work count from a key. With
`fresh?` the check looks for cycles through what it made count; without, through every counted join, or
those that `only?` names. A caller whose edges can be pending passes the settled ones as `settledEdges`.
-/
public def checkJoinsM
    (edges : RecId → n (List (Target κ σ × Option Nat))) (ended jobEnded : RecId → n Bool)
    (snapEnded : σ → n Bool) (snapId : σ → Nat) (snapTokens : σ → List Nat)
    (joinLife : JoinId → n JoinLife) (token : Nat → n (Option TokenView))
    (only? : Option (List JoinId) := none) (fresh? : Option Fresh := none) (holdersByLife := true)
    (settledEdges : RecId → n (List (Target κ σ × Option Nat)) := edges) :
    n (Outcome (Option (Verdict κ σ))) := do
  let R := checkReaders edges ended jobEnded snapEnded snapId snapTokens joinLife token holdersByLife settledEdges
  let (origin, kind) : Origin κ σ × CheckKind := match fresh? with
    | some f => (.fresh f, if f.job?.isSome then .publish else .hold)
    | none => (.all, .all)
  let (p, verdict?) ← (checkLoop R origin kind only? {} {}).run' {}
  return {value := verdict?, endedJoins := p.debit, finished := p.finished}

/--
For each record on `owner?`'s parent chain whose key is on `stack` after the joined key, that key, the record and the
life that made its edge: the owner in its present life, then each record's parent in the life that reserved that
record. A key fetched inline has no record, so it gets no entry.
-/
def stackLivesM (owner? : Option RecId) (stack : List κ) : n (List (κ × RecId × Nat)) := do
  let some owner := owner? | return []
  let keys := stack.drop 1
  let mut out : Array (κ × RecId × Nat) := #[]
  let mut r := owner
  let mut life := ((← TableStore.record? owner).map (·.life)).getD 0
  for _ in keys do
    let some record ← TableStore.record? r | break
    if keys.contains record.key then out := out.push (record.key, r, life)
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
    (stackLives? : Option (List (κ × RecId × Nat)) := none) (holdersByLife := true) :
    n (Outcome (Except (Verdict κ σ) JoinId)) := do
  let R := checkReaders edges ended jobEnded snapEnded snapId snapTokens joinLife token holdersByLife
  let stackLives ← match stackLives? with
    | some given => pure given
    | none => stackLivesM owner? stack
  let j : Join κ := {stack, target, owner?, scope?, outlivesOwner, stackLives}
  let (p, verdict?) ← (joinLoop R j {} {}).run' {}
  if let some verdict := verdict? then
    return {value := .error verdict, endedJoins := p.debit + 1, finished := p.finished}
  let mut p := p
  if let some owner := owner? then
    if let some targetKey ← TableStore.key? target then
      let (c, verdict?) ← (checkLoop R (.edge owner (.key targetKey)) .joinOwnEdge none p {}).run' {}
      if let some verdict := verdict? then
        return {value := .error verdict, endedJoins := c.debit + 1, finished := c.finished}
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
    (table : Table κ σ) (source : RecId) (target : Target κ σ) : m (Update κ σ (Option (Verdict κ σ))) := do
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
    m (Update κ σ (Option (Verdict κ σ))) := do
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
    m (Update κ σ (Except (Verdict κ σ) JoinId)) := do
  let (o, t) ← (joinM (n := StateT (Table κ σ) m) (fun r => StateT.lift (edges r))
    (fun r => StateT.lift (ended r)) (fun r => StateT.lift (jobEnded r)) (fun s => StateT.lift (snapEnded s))
    snapId snapTokens (fun id => StateT.lift (joinLife id)) (fun id => StateT.lift (token id))
    target stack owner? scope? outlivesOwner).run table
  return o.toUpdate t

end Lake.ReservationTable
