/-
Copyright (c) 2026 Lean FRO. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Authors: Sami Jawhar
-/
module

prelude
public import Init.Data.Hashable
public import Std.Data.HashMap.Basic
public import Std.Data.HashSet.Basic
public import Std.Data.TreeMap.Basic
public import Std.Data.TreeSet.Basic
public import Lean.Data.PersistentHashMap

/-!
# Build-store reservations

The runtime calls each transition under one lock. It keeps the lock-free fetch edges, task tokens,
live counts and join counter itself, and supplies readers for their current lifetimes.

* `reserve` distinguishes a stored job, a new creation and an existing reservation.
* `join` checks the owner's new key edge and the proposed join before recording the join.
* `checkFetch` checks a fetch edge consed while the join counter was positive.
* `checkJoins` searches again from joins after a hold or an inner job makes more work count.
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
`kept` holds each task token's edges from finished lives: a done token can be held later, and its
edges then count again from the holder's key. `keptLinks` likewise holds, by holding token, the
`.task` ids that a finished record's tokens hold, since a holder in another record can still reach
them. `holders` maps a held `.task` id to its holding tokens and their records. A link stays after
its holder ends, because a later hold of the holder makes it count again; the readers say which
tokens count. A check visits `joins` in the order of their ids, oldest first.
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

variable {κ : Type} [BEq κ] [Hashable κ]
variable {σ : Type}

public instance : Inhabited (Table κ σ) := ⟨{}⟩

/-- The store is read under the same lock, so a stale snapshot cannot cause a second creation. -/
public def reserve (table : Table κ σ) (key : κ) (inStore : Bool) (parent? : Option RecId) :
    Update κ σ ReserveResult :=
  if inStore then
    {table := table, value := .stored}
  else if let some r := table.reservations[key]? then
    {table := table, value := .mustJoin r}
  else
    let r := table.nextRecord
    let table := {table with
      nextRecord := r + 1
      records := table.records.insert r {key := key, parent? := parent?}
      live := table.live.insert key (r :: table.live.getD key [])
      reservations := table.reservations.insert key r}
    {table := table, value := .reserved r}

def release (table : Table κ σ) (key : κ) (r : RecId) : Table κ σ :=
  if table.reservations[key]? == some r then
    {table with reservations := table.reservations.erase key}
  else
    table

/--
The store insert precedes this release, so no request can miss both job and reservation. The
record keeps the job's token so that a search reaches the work behind a returned job.
-/
public def complete (table : Table κ σ) (key : κ) (r : RecId) (job : List Nat := []) : Table κ σ :=
  let table := match table.records[r]? with
    | some record => {table with records := table.records.insert r {record with job := job}}
    | none => table
  release table key r

/-- Failure permits a new attempt but does not disconnect work that this creation started. -/
public def fail (table : Table κ σ) (key : κ) (r : RecId) : Table κ σ :=
  release table key r

/-- Only the first finish of a life debits exact-scope joins; joins that can outlive it stay marked. -/
public def finishRecord (table : Table κ σ) (r : RecId) : Update κ σ Unit := Id.run do
  let some record := table.records[r]? | return {table := table, value := ()}
  if record.finished then return {table := table, value := ()}
  let mut joins := table.joins
  let mut ended := 0
  for (id, j) in table.joins do
    if j.owner? == some r then
      if j.outlivesOwner then
        joins := joins.insert id {j with ownerEnded := true}
      else
        joins := joins.erase id
        if j.counted then ended := ended + 1
  -- `hold` records each link once, in a live record's links or in `keptLinks`, never in both.
  let keptLinks := record.links.foldl (init := table.keptLinks) fun kept (holder, held) =>
    kept.insert holder (held :: kept.getD holder [])
  let table := {table with
    records := table.records.insert r {record with finished := true, links := []}
    live := table.live.insert record.key ((table.live.getD record.key []).filter (· != r))
    joins := joins
    keptLinks := keptLinks}
  return {table := table, value := (), endedJoins := ended, finished := [r]}

/--
Called after every finish of `r`, with that life's edges that carry a task token: the record's next
life starts with none of them, but a later hold of a token makes its edges count again.
-/
public def keepEdges (table : Table κ σ) (_r : RecId) (edges : List (Nat × Target κ σ)) : Table κ σ :=
  {table with kept := edges.foldl (fun kept (token, target) =>
    kept.insert token (target :: kept.getD token [])) table.kept}

/-- A dormant join whose owner life ended leaves the counter until a first hold resumes it. -/
public def suspendDormant [Monad m] (joinLife : JoinId → m JoinLife) (table : Table κ σ)
    (r : RecId) : m (Update κ σ Unit) := do
  let mut joins := table.joins
  let mut ended := 0
  for (id, j) in table.joins do
    if j.owner? == some r && j.counted && j.ownerEnded then
      if (← joinLife id) == .dormant then
        joins := joins.insert id {j with counted := false}
        ended := ended + 1
  return {table := {table with joins := joins}, value := (), endedJoins := ended}

/-- The runtime raises the counter by the returned count before checking the resumed joins. -/
public def resumeJoins (table : Table κ σ) (ids : List JoinId) : Update κ σ Nat := Id.run do
  let mut joins := table.joins
  let mut resumed := 0
  for id in ids do
    if let some j := joins[id]? then
      if !j.counted then
        joins := joins.insert id {j with counted := true}
        resumed := resumed + 1
  return {table := {table with joins := joins}, value := resumed}

/-- What the runtime does under the same lock after a hold: raise the counter, then maybe search. -/
public structure HoldResult where
  resumed : Nat
  check : Bool
  deriving BEq, Repr, Inhabited

/--
A hold makes the held tasks' joins and edges count from the holder's key. The runtime raises the
counter by `resumed` and then searches when `check` is set: a holder of another record, or revived
joins, can make a key count that did not count before. A holder whose record has finished keeps its
links in `keptLinks`, where a finished life's links are.
-/
public def hold (table : Table κ σ) (holder : Nat) (holderRecord : RecId) (held : List (Nat × RecId))
    (revived : List JoinId) : Update κ σ HoldResult := Id.run do
  let link := (holder, holderRecord)
  let mut holders := table.holders
  let mut fresh : List Nat := []
  for (id, _) in held do
    let up := holders.getD id {}
    unless up.members.contains link do
      holders := holders.insert id {links := link :: up.links, members := up.members.insert link}
      fresh := id :: fresh
  let mut table := {table with holders := holders}
  unless fresh.isEmpty do
    if let some record := table.records[holderRecord]? then
      if record.finished then
        table := {table with keptLinks := table.keptLinks.insert holder (fresh ++ table.keptLinks.getD holder [])}
      else
        table := {table with
          records := table.records.insert holderRecord {record with links := fresh.map (holder, ·) ++ record.links}}
  let u := resumeJoins table revived
  return {table := u.table, value := {resumed := u.value, check := !revived.isEmpty || held.any (·.2 != holderRecord)}}

/--
Removes the holder's links to `held`, which then stop counting from the holder's key. The runtime
keeps the links of a holder that ended and removes only a rejected hold's.
-/
public def unlink (table : Table κ σ) (holder : Nat) (held : List Nat) : Table κ σ := Id.run do
  let mut table := table
  for id in held do
    let up := table.holders.getD id {}
    let mine := up.links.filter (·.1 == holder)
    for (_, r) in mine do
      if let some record := table.records[r]? then
        table := {table with
          records := table.records.insert r {record with links := record.links.filter (· != (holder, id))}}
    let rest : Holders := {
      links := up.links.filter (·.1 != holder)
      members := mine.foldl (init := up.members) fun members link => members.erase link}
    table := {table with
      holders := if rest.links.isEmpty then table.holders.erase id else table.holders.insert id rest}
    let ids := (table.keptLinks.getD holder []).filter (· != id)
    table := {table with
      keptLinks := if ids.isEmpty then table.keptLinks.erase holder else table.keptLinks.insert holder ids}
  return table

/-- A queued raw task can enter through `toFn` after its captured record's previous life ended. -/
public def revive (table : Table κ σ) (r : RecId) : Table κ σ :=
  match table.records[r]? with
  | some record =>
    if record.finished then
      {table with
        records := table.records.insert r {record with finished := false}
        live := table.live.insert record.key (r :: table.live.getD record.key [])}
    else
      table
  | none => table

/-- A root join has no record whose finish could end it; uncounted rows have no counter share. -/
public def endJoin (table : Table κ σ) (id : JoinId) : Update κ σ Unit :=
  match table.joins[id]? with
  | some j =>
    {table := {table with joins := table.joins.erase id}, value := (),
     endedJoins := if j.counted then 1 else 0}
  | none => {table := table, value := ()}

def active (table : Table κ σ) (r : RecId) : Bool :=
  table.records[r]?.any (! ·.finished)

/--
The runtime's readers. A check reads each record's edges and each token once, because its searches
meet them many times; a found cycle's recheck reads them again, because lock-free work changes them.
-/
structure Readers (m : Type → Type) (κ σ : Type) where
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

/-- What one check has read of the runtime's edges and tokens. -/
structure Reads (κ σ : Type) where
  edges : Std.HashMap RecId (List (Target κ σ × Option Nat)) := {}
  tokens : Std.HashMap Nat (Option TokenView) := {}

def checkReaders [Monad m] (readEdges : RecId → m (List (Target κ σ × Option Nat)))
    (ended jobEnded : RecId → m Bool) (snapEnded : σ → m Bool) (snapId : σ → Nat)
    (snapTokens : σ → List Nat) (joinLife : JoinId → m JoinLife) (readToken : Nat → m (Option TokenView)) :
    Readers (StateT (Reads κ σ) m) κ σ where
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

/-- Records of the living holders above the tokens in `todo`, transitively, through the up links. -/
partial def holderChain [Monad m] (R : Readers m κ σ) (table : Table κ σ) (todo : List Nat)
    (seen : Std.HashSet Nat) (out : Array RecId) : m (Array RecId) := do
  match todo with
  | [] => return out
  | id :: rest =>
    if seen.contains id then return ← holderChain R table rest seen out
    let mut next := rest
    let mut out := out
    for (holder, record) in (table.holders.getD id {}).links do
      if (← liveToken R holder).isSome then
        next := holder :: next
        out := out.push record
    holderChain R table next (seen.insert id) out

/--
The joined key always counts; a fallback keeps the owner's key; holder keys and other stack keys,
the owner's included, count while the key has live work.
-/
def joinStack [Monad m] (R : Readers m κ σ) (table : Table κ σ) (j : Join κ) (fallback : Bool) :
    m (List κ × List κ) := do
  let some joined := table.records[j.target]? | return ([], [])
  let holders ← match j.scope? with
    | none => pure #[]
    | some scope => holderChain R table [scope] {} #[]
  let ownerKey? := if fallback then j.owner?.bind fun r => table.records[r]?.map (·.key) else none
  let pinned := (joined.key :: ownerKey?.toList).eraseDups
  let holderKeys := holders.toList.filterMap fun r => table.records[r]?.map (·.key)
  let liveKey := fun (key : κ) => (table.live.getD key []).any (active table)
  let rest := (holderKeys ++ j.stack).eraseDups.filter fun key => !pinned.contains key && liveKey key
  return (pinned ++ rest, pinned)

def closingRecords (table : Table κ σ) (pinned : List κ) (key : κ) : List RecId :=
  if pinned.contains key then [] else table.live.getD key []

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

structure Found (κ σ : Type) where
  path : List RecId
  edges : List (Witness κ σ)
  closing? : Option κ := none

/-- Searches must report a finished life even when its own finish map has not run yet. -/
structure Progress (κ σ : Type) [BEq κ] [Hashable κ] where
  table : Table κ σ
  debit : Nat := 0
  finished : List RecId := []

instance : Inhabited (Progress κ σ) := ⟨{table := {}}⟩

def Progress.apply (p : Progress κ σ) (u : Update κ σ α) : Progress κ σ :=
  {table := u.table, debit := p.debit + u.endedJoins, finished := u.finished ++ p.finished}

def sameTarget (snapId : σ → Nat) : Target κ σ → Target κ σ → Bool
  | .key a, .key b => a == b
  | .snapshot a, .snapshot b => snapId a == snapId b
  | _, _ => false

def nodeEdges [Monad m] (R : Readers m κ σ) (table : Table κ σ) (node : Node) :
    m (List (Witness κ σ × Target κ σ)) := do
  let current ← R.edges node.record
  match node.token? with
  | none => return current.map fun (target, token?) => (.edge node.record token? target, target)
  | some token =>
    let kept := if (← liveToken R token).isSome then
        (table.kept.getD token []).map fun target => (.kept token target, target)
      else []
    let own := current.filterMap fun (target, token?) =>
      if token? == some token || (node.creation && token?.isNone && active table node.record) then
        some (.edge node.record token? target, target)
      else none
    return kept ++ own

/-- Holds that the node's record lists, or only the node's own token's holds, kept ones included. -/
def nodeLinks (table : Table κ σ) (node : Node) : List (Nat × Nat) :=
  let links := (table.records[node.record]?.map (·.links)).getD []
  match node.token? with
  | none => links
  | some token => links.filter (·.1 == token) ++ (table.keptLinks.getD token []).map (token, ·)

/-- A held node is attributed to its holder, so its record's key is not on the cycle. -/
def unwind (parents : Std.HashMap Node (Node × Witness κ σ)) :
    Nat → Node → List RecId → List (Witness κ σ) → List RecId × List (Witness κ σ)
  | 0, node, path, edges => (node.record :: path, edges)
  | fuel + 1, node, path, edges =>
    match parents[node]? with
    | some (parent, edge) =>
      let path := if edge.isHold then path else node.record :: path
      unwind parents fuel parent path (edge :: edges)
    | none => (node.record :: path, edges)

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

partial def search [Monad m] (R : Readers m κ σ)
    (table : Table κ σ) (blocked : Std.HashSet Nat) (stack : List κ) (own? : Option (OwnEdge κ))
    (allowSnapshots : Bool) (goal? : Option (RecId × Target κ σ)) (queue : Array Node) (i : Nat)
    (parents : Std.HashMap Node (Node × Witness κ σ)) (seen : Std.HashSet Node) :
    m (Option (Found κ σ)) := do
  let some node := queue[i]? | return none
  let es ← nodeEdges R table node
  let allowed := fun (target : Target κ σ) => match target with
    | .key _ => true
    | .snapshot _ => allowSnapshots
  if let some (source, goal) := goal? then
    if source == node.record then
      for (witness, target) in es do
        if allowed target && sameTarget R.snapId target goal then
          let (path, witnesses) := unwind parents seen.size node [] [witness]
          return some {path := path, edges := witnesses}
  let mut state : Frontier (κ := κ) (σ := σ) := (queue, parents, seen)
  for (witness, target) in es do
    match target with
    | .key k =>
      if stack.contains k || own?.any (·.closes witness k) then
        let (path, witnesses) := unwind state.2.1 seen.size node [] [witness]
        return some {path := path, edges := witnesses, closing? := some k}
      for r in table.live.getD k [] do
        if active table r then state := enqueue state node {record := r} witness
    | .snapshot snapshot =>
      if allowSnapshots && !blocked.contains (R.snapId snapshot) then
        unless ← R.snapEnded snapshot do
          for (token, view) in ← closureFrom R state.2.2 (R.snapTokens snapshot) {} #[] do
            state := enqueue state node {record := view.record, token? := some token, creation := true} witness
  if node.token?.isNone then
    let job := (table.records[node.record]?.map (·.job)).getD []
    for (token, view) in ← closureFrom R state.2.2 job {} #[] do
      state := enqueue state node {record := view.record, token? := some token, creation := true}
        (.job node.record token)
  for (holder, held) in nodeLinks table node do
    if (← liveToken R holder).isSome then
      if let some view ← liveToken R held then
        state := enqueue state node {record := view.record, token? := some held} (.hold holder held)
  let (queue, parents, seen) := state
  search R table blocked stack own? allowSnapshots goal? queue (i + 1) parents seen

def findFrom [Monad m] (R : Readers m κ σ)
    (table : Table κ σ) (blocked : Std.HashSet Nat) (stack : List κ) (own? : Option (OwnEdge κ))
    (allowSnapshots : Bool) (goal? : Option (RecId × Target κ σ)) (starts : List Node) :
    m (Option (Found κ σ)) :=
  let (queue, seen) := starts.foldl (init := (#[], ({} : Std.HashSet Node))) fun (queue, seen) node =>
    if (node.token?.isSome || active table node.record) && !seen.contains node then
      (queue.push node, seen.insert node)
    else (queue, seen)
  search R table blocked stack own? allowSnapshots goal? queue 0 {} seen

def retireEnded [Monad m] (R : Readers m κ σ) (p : Progress κ σ)
    (records : List RecId) : m (Progress κ σ × Bool) := do
  let mut p := p
  let mut retired := false
  for r in records do
    if active p.table r then
      if ← R.jobEnded r then
        if ← R.ended r then
          p := p.apply (finishRecord p.table r)
          retired := true
  return (p, retired)

def pruneJoins [Monad m] (joinLife : JoinId → m JoinLife) (p : Progress κ σ) :
    m (Progress κ σ) := do
  let mut p := p
  for (id, j) in p.table.joins do
    let life ← joinLife id
    if life == .ended || (life == .fallback && !active p.table j.target) then
      p := p.apply (endJoin p.table id)
    else if life == .dormant && j.counted && j.ownerEnded then
      let table := {p.table with joins := p.table.joins.insert id {j with counted := false}}
      p := {p with table := table, debit := p.debit + 1}
  return p

def witnessPresent [Monad m] (R : Readers m κ σ) (table : Table κ σ) :
    Witness κ σ → m Bool
  | .edge source token? target => do
    return (← R.edges source).any fun (t, k?) => k? == token? && sameTarget R.snapId t target
  | .kept token target => do
    return (← liveToken R token).isSome && (table.kept.getD token []).any (sameTarget R.snapId · target)
  | .job record token => do
    let job := (table.records[record]?.map (·.job)).getD []
    return (← closure R job {} #[]).any (·.1 == token)
  | .hold holder held => do
    return (← liveToken R holder).isSome && (← liveToken R held).isSome &&
      (table.holders.getD held {}).links.any (·.1 == holder)

def revalidate [Monad m] (R : Readers m κ σ) (table : Table κ σ) (blocked : Std.HashSet Nat)
    (witnesses : List (Witness κ σ)) : m (Std.HashSet Nat × Bool) := do
  let now := {R with edges := R.edgesNow, token := R.tokenNow}
  for witness in witnesses do
    unless ← witnessPresent now table witness do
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
def closers (table : Table κ σ) (j : Join κ) (stack : List κ) : List κ × Option (OwnEdge κ) :=
  match j.owner?, table.records[j.target]? with
  | some owner, some joined =>
    (stack.filter (· != joined.key), some {joined := joined.key, owner, scope? := j.scope?})
  | _, _ => (stack, none)

/--
A non-root join's cycle passes the owner's work: through a stack link, through a holder key whose
chain of holds ends at the joining task, or through the owner's own edge into the joined key; so the
owner's live key is on it.
-/
def cycleKeys (table : Table κ σ) (j : Join κ) (stack : List κ) (path : List RecId) (closing : κ) :
    List κ :=
  let forward := path.filterMap fun r => table.records[r]?.map (·.key)
  let own := (j.owner?.bind fun r => table.records[r]?.map (·.key)).filter stack.contains
  let backward := (stack.takeWhile (· != closing)).reverse
  let keys := (forward ++ closing :: backward ++ own.toList).eraseDups
  match keys with
  | first :: _ => keys ++ [first]
  | [] => []

partial def joinLoop [Monad m] (R : Readers m κ σ) (j : Join κ)
    (p : Progress κ σ) (blocked : Std.HashSet Nat) : m (Progress κ σ × Option (List κ)) := do
  let p ← pruneJoins R.joinLife p
  let (stack, pinned) ← joinStack R p.table j false
  let (closeAt, own?) := closers p.table j stack
  let some found ← findFrom R p.table blocked closeAt own? true none [{record := j.target}]
    | return (p, none)
  let some closing := found.closing? | return (p, none)
  let (retiredProgress, retired) ← retireEnded R p (found.path ++ closingRecords p.table pinned closing)
  if retired then return ← joinLoop R j retiredProgress blocked
  let (blocked, valid) ← revalidate R p.table blocked found.edges
  if !valid then return ← joinLoop R j p blocked
  return (p, some (cycleKeys p.table j stack found.path closing))

def closingFrom [Monad m] (R : Readers m κ σ)
    (table : Table κ σ) (blocked : Std.HashSet Nat) (stack : List κ) (own? : Option (OwnEdge κ))
    (allowSnapshots : Bool) : Target κ σ → m (Option (Found κ σ))
  | .key k =>
    if stack.contains k then
      pure (some {path := [], edges := [], closing? := some k})
    else
      findFrom R table blocked stack own? allowSnapshots none ((table.live.getD k []).map fun r => {record := r})
  | .snapshot snapshot => do
    if !allowSnapshots || blocked.contains (R.snapId snapshot) || (← R.snapEnded snapshot) then return none
    let starts := (← closure R (R.snapTokens snapshot) {} #[]).toList.map fun (token, view) =>
      {record := view.record, token? := some token, creation := true}
    findFrom R table blocked stack own? true none starts

def findCycle [Monad m] (R : Readers m κ σ)
    (table : Table κ σ) (blocked : Std.HashSet Nat) (j : Join κ) (stack : List κ) (life : JoinLife)
    (newEdge? : Option (RecId × Target κ σ)) : m (Option (Found κ σ)) := do
  let (stack, own?) := closers table j stack
  let allowSnapshots := life == .live
  match newEdge? with
  | none => findFrom R table blocked stack own? allowSnapshots none [{record := j.target}]
  | some (source, target) =>
    let some toSource ← findFrom R table blocked [] none allowSnapshots (some (source, target)) [{record := j.target}]
      | return none
    let some tail ← closingFrom R table blocked stack own? allowSnapshots target | return none
    return some {path := toSource.path ++ tail.path, edges := toSource.edges ++ tail.edges, closing? := tail.closing?}

/--
A restart after ending a join, retiring ended records, blocking ended snapshots or seeing a life or
stack change starts again at the join being checked: such a change adds no cycle through the joins
before it, which the check already found none through.
-/
partial def checkLoop [Monad m] (R : Readers m κ σ) (newEdge? : Option (RecId × Target κ σ))
    (only? : Option (List JoinId)) (p : Progress κ σ) (blocked : Std.HashSet Nat) (start : JoinId := 0) :
    m (Progress κ σ × Option (List κ)) := do
  let p ← pruneJoins R.joinLife p
  for (id, j) in p.table.joins do
    if id < start then continue
    if !only?.all (·.contains id) then continue
    if !j.counted then continue
    let life ← R.joinLife id
    if life == .dormant then continue
    if life == .ended then return ← checkLoop R newEdge? only? (p.apply (endJoin p.table id)) blocked id
    let (stack, pinned) ← joinStack R p.table j (life == .fallback)
    let some found ← findCycle R p.table blocked j stack life newEdge? | continue
    let some closing := found.closing? | continue
    let (retiredProgress, retired) ← retireEnded R p (found.path ++ closingRecords p.table pinned closing)
    if retired then return ← checkLoop R newEdge? only? retiredProgress blocked id
    let (blocked, valid) ← revalidate R p.table blocked found.edges
    if !valid then return ← checkLoop R newEdge? only? p blocked id
    let currentLife ← R.joinLife id
    if currentLife == .dormant then continue
    if currentLife == .ended then return ← checkLoop R newEdge? only? (p.apply (endJoin p.table id)) blocked id
    if currentLife == .fallback && usesSnapshot found then return ← checkLoop R newEdge? only? p blocked id
    let (currentStack, _) ← joinStack R p.table j (currentLife == .fallback)
    if !currentStack.contains closing then return ← checkLoop R newEdge? only? p blocked id
    return (p, some (cycleKeys p.table j currentStack found.path closing))
  return (p, none)

/-- The reached source's token filter must admit this edge, including an explicit snapshot target. -/
public def checkFetch [Monad m]
    (edges : RecId → m (List (Target κ σ × Option Nat))) (ended jobEnded : RecId → m Bool)
    (snapEnded : σ → m Bool) (snapId : σ → Nat) (snapTokens : σ → List Nat)
    (joinLife : JoinId → m JoinLife) (token : Nat → m (Option TokenView))
    (table : Table κ σ) (source : RecId) (target : Target κ σ) : m (Update κ σ (Option (List κ))) := do
  if !active table source then return {table := table, value := none}
  let R := checkReaders edges ended jobEnded snapEnded snapId snapTokens joinLife token
  let (p, cycle?) ← (checkLoop R (some (source, target)) none {table := table} {}).run' {}
  return {table := p.table, value := cycle?, endedJoins := p.debit, finished := p.finished}

/--
A hold, a revival or an inner job's resolution can make more work count from a key, so the joins
are searched again: all of them, or those that `only?` names.
-/
public def checkJoins [Monad m]
    (edges : RecId → m (List (Target κ σ × Option Nat))) (ended jobEnded : RecId → m Bool)
    (snapEnded : σ → m Bool) (snapId : σ → Nat) (snapTokens : σ → List Nat)
    (joinLife : JoinId → m JoinLife) (token : Nat → m (Option TokenView))
    (table : Table κ σ) (only? : Option (List JoinId) := none) : m (Update κ σ (Option (List κ))) := do
  let R := checkReaders edges ended jobEnded snapEnded snapId snapTokens joinLife token
  let (p, cycle?) ← (checkLoop R none only? {table := table} {}).run' {}
  return {table := p.table, value := cycle?, endedJoins := p.debit, finished := p.finished}

/--
A rejection rolls back the caller's pending counter increment as well as any retired joins. The
owner's edge to the joined key is consed before this step, so it is also checked against the other
live joins, as a later fetch is.
-/
public def join [Monad m]
    (edges : RecId → m (List (Target κ σ × Option Nat))) (ended jobEnded : RecId → m Bool)
    (snapEnded : σ → m Bool) (snapId : σ → Nat) (snapTokens : σ → List Nat)
    (joinLife : JoinId → m JoinLife) (token : Nat → m (Option TokenView))
    (table : Table κ σ) (target : RecId) (stack : List κ) (owner? : Option RecId)
    (scope? : Option Nat := none) (outlivesOwner : Bool := false) :
    m (Update κ σ (Except (List κ) JoinId)) := do
  let R := checkReaders edges ended jobEnded snapEnded snapId snapTokens joinLife token
  let j : Join κ := {stack, target, owner?, scope?, outlivesOwner}
  let (p, cycle?) ← (joinLoop R j {table := table} {}).run' {}
  if let some keys := cycle? then
    return {table := p.table, value := .error keys, endedJoins := p.debit + 1, finished := p.finished}
  let mut p := p
  if let some owner := owner? then
    if let some targetRecord := p.table.records[target]? then
      let (c, keys?) ← (checkLoop R (some (owner, .key targetRecord.key)) none p {}).run' {}
      if let some keys := keys? then
        return {table := c.table, value := .error keys, endedJoins := c.debit + 1, finished := c.finished}
      p := c
  if !owner?.all (active p.table) then
    return {table := p.table, value := .ok p.table.nextJoin, endedJoins := p.debit + 1, finished := p.finished}
  let id := p.table.nextJoin
  let table := {p.table with nextJoin := id + 1, joins := p.table.joins.insert id j}
  return {table := table, value := .ok id, endedJoins := p.debit, finished := p.finished}

end Lake.ReservationTable
