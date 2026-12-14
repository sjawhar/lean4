/-
Copyright (c) 2026 Lean FRO. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Authors: Sami Jawhar
-/
module

prelude
public import Lake.Build.ReservationTable
public import Lake.Build.Job.Basic
public import Lake.Build.Store
public import Std.Data.DTreeMap.Basic
public import Std.Sync.Mutex
public import Init.System.Promise

/-!
# The build store's reservations

The runtime half of `Lake.ReservationTable`: one table per build behind a mutex, the promise of
each reserved key's creation, and the lock-free parts that the table only reads: each record's
fetch edges and live count, the work tokens of the tasks that Lake's job constructors start, and a
counter of live joins.
-/

namespace Lake

/-- The failure is relative to the creation's own log, not the creator's earlier entries. -/
public abbrev StoreCreationOutcome (key : BuildKey) :=
  Except (Log.Pos × Log) (Job (BuildData key))

/--
What a snapshot hit returned: the job's task and its `.task` token ids, through `.combine`, each
once. Each snapshot edge has its own `id`, also when two return one job.
-/
public structure StoreSnap where
  id : Nat
  tokens : List Nat
  task : OpaqueJobTask

/--
A `.task` token's identity and per-build state, kept in this build's registry so a retained job
from an earlier build cannot activate or keep alive this build's tracking data.
-/
public structure TaskCell where
  id : Nat
  record : Nat
  inputs : List Nat := []
  inner : IO.Ref (Task (Option WorkToken))
  state : IO.Ref Nat
  joins : IO.Ref (List Nat)

/-- A task's work is unfinished while its task runs or a living token holds it. -/
public def TaskCell.live (c : TaskCell) : BaseIO Bool := do
  return (← c.state.get) != 1

/-- A fresh cell; a lease outside every record has record 0. -/
public def TaskCell.new (id record : Nat) (inputs : List Nat := [])
    (inner : Task (Option WorkToken) := .pure none) : BaseIO TaskCell := do
  return {id, record, inputs, inner := ← IO.mkRef inner, state := ← IO.mkRef 0, joins := ← IO.mkRef []}


/--
The innermost work of a context in a record: the creation, a task that a job constructor started,
or a public `toFn` run.
-/
public inductive StoreScope where
  | creation
  | task (cell : TaskCell)
  | lease (cell : TaskCell)
  deriving Inhabited

/-- A fetch edge, with the scope of the work that consed it. -/
public inductive StoreEdge where
  | key (key : BuildKey) (scope : StoreScope)
  | snapshot (snap : StoreSnap) (scope : StoreScope)

/--
An attempt's record. Its live count holds one share for the creation, one for each task that Lake's
job constructors start in its work, and one for each `toFn` lease; the created job's life is apart.
-/
public structure StoreWork where
  id : ReservationTable.RecId
  key : BuildKey
  edges : IO.Ref (List StoreEdge)
  job? : IO.Ref (Option OpaqueJob)
  count : IO.Ref Nat
  /-- Cleared under the table's lock when the creation returns or fails. -/
  creating : IO.Ref Bool
  /-- Set by the job's finish map under the table's lock, so retiring reads no task state. -/
  jobDone : IO.Ref Bool
  /-- Raised at each end of the record's life, so a later revival is a life of its own. -/
  life : IO.Ref Nat

namespace StoreWork

/-- The new record holds its creation's share. -/
public def new (id : ReservationTable.RecId) (key : BuildKey) : BaseIO StoreWork := do
  return {
    id, key, edges := ← IO.mkRef [], job? := ← IO.mkRef none, count := ← IO.mkRef 1,
    creating := ← IO.mkRef true, jobDone := ← IO.mkRef false, life := ← IO.mkRef 0}

/-- The job's finish map can run after continuations attached later, so the job's own end counts. -/
def jobLive (work : StoreWork) : BaseIO Bool := do
  match ← work.job?.get with
  | none => return false
  | some job => return !(← work.jobDone.get) && !(← IO.hasFinished job.task)

/-- The creation's own work: it lives while the creation runs or its created job is unfinished. -/
public def creationLive (work : StoreWork) : BaseIO Bool := do
  if ← work.creating.get then return true
  work.jobLive

public def hasEnded (work : StoreWork) : BaseIO Bool := do
  if (← work.count.get) != 0 then return false
  return !(← work.jobLive)

end StoreWork

namespace WorkToken

partial def taskIdsLoop (seen : Std.HashSet Nat) (acc : Array Nat) :
    List WorkToken → List Nat
  | [] => acc.toList
  | .combine inputs :: rest => taskIdsLoop seen acc (inputs ++ rest)
  | .task id :: rest =>
    if seen.contains id then taskIdsLoop seen acc rest
    else taskIdsLoop (seen.insert id) (acc.push id) rest

/-- The `.task` ids that the tokens name, through `.combine`, each once. -/
public def tasksIds (tokens : List WorkToken) : List Nat :=
  taskIdsLoop {} #[] tokens

/-- The `.task` ids that the token names, through `.combine`, each once. -/
public def taskIds (token? : Option WorkToken) : List Nat :=
  tasksIds token?.toList

end WorkToken

/-- The `.task` ids that `c` holds while it lives: its inputs and its resolved `inner`. -/
def TaskCell.heldIds (c : TaskCell) : BaseIO (List Nat) := do
  let innerTask ← c.inner.get
  let inner := if (← IO.hasFinished innerTask) then WorkToken.taskIds innerTask.get else []
  return (c.inputs ++ inner).eraseDups

/-- What ends a join after its request returned. A root join ends when its request returns. -/
public inductive JoinScope where
  | root
  | creation (work : StoreWork)
  /-- Counts while the token lives; a first hold after the task's end makes it count again. -/
  | task (cell : TaskCell)
  /--
  A public `toFn` run's join also counts after the run through the joined record's life that was
  current at the join, since a lakefile can keep the joined job past the run.
  -/
  | lease (cell : TaskCell) (joined : StoreWork) (life : Nat)

/-- Whether the join can still count after its own record finished: through a holder or the fallback. -/
public def JoinScope.outlivesOwner : JoinScope → Bool
  | .task _ | .lease .. => true
  | _ => false

/--
The reservation table and the promises of its reserved keys change together under the mutex. Its maps
are trees, as the table's are, so that an update under the mutex copies one path, not the whole map.
-/
public structure StoreReservationState where
  table : ReservationTable.Table BuildKey StoreSnap := {}
  promises : Std.DTreeMap BuildKey (fun key => IO.Promise (StoreCreationOutcome key)) BuildKey.quickCmp := {}
  /-- The records in a life now. -/
  records : Std.TreeMap ReservationTable.RecId StoreWork := {}
  joinScopes : Std.TreeMap ReservationTable.JoinId JoinScope := {}
  counts : Std.TreeMap BuildKey (Nat × Nat) BuildKey.quickCmp := {}

/-- The number of shards of the token registry, so that constructors that run at once seldom wait. -/
def registryShards : Nat := 64

/--
The table is shared by a build's tasks. A creation runs with its own record as `work?`, so the jobs
it starts and the fetches they make carry that record in the context they capture.
-/
public structure StoreReservations where
  state : Std.Mutex StoreReservationState
  /-- At least the joins that count, so a fetch that reads zero needs no check. -/
  liveJoins : IO.Ref Nat
  /-- This build's `.task` cells by id; foreign ids from earlier builds miss here. -/
  registry : Array (Std.Mutex (Std.HashMap Nat TaskCell))
  work? : Option StoreWork := none
  scope : StoreScope := .creation

/-- Kept jobs of an earlier build in the same process can meet this build's tokens. -/
builtin_initialize storeIds : IO.Ref Nat ← IO.mkRef 0

def nextId : BaseIO Nat :=
  storeIds.modifyGet fun n => (n, n + 1)

builtin_initialize profOn : Bool ← return (← IO.getEnv "LAKE_STORE_PROF").isSome
builtin_initialize profCounters : IO.Ref (Array Nat) ← IO.mkRef (Array.replicate 64 0)
builtin_initialize profStart : IO.Ref Nat ← IO.mkRef 0

public def profBump (i : Nat) (n : Nat := 1) : BaseIO Unit := do
  if profOn then profCounters.modify fun a => a.modify i (· + n)

def profSites : Array String :=
  #["reserveOrJoin", "endJoin", "failPath", "enter", "leave", "jobFinished", "publishJob", "withToken",
    "releaseCell", "releaseDead", "resolveInner", "recordEdge", "counts", "s13", "s14", "s15"]

def profNames : Array (Nat × String) :=
  #[(32, "recordEdgeCalls"), (33, "recordEdgeChecked"), (34, "readEdges"), (35, "closureCells"),
    (36, "checkLoopIter"), (37, "findCycle"), (38, "restartRetired"), (39, "restartInvalid"),
    (40, "restartEnded"), (41, "restartFallbackSnap"), (42, "restartStack"), (43, "searchNodes"),
    (44, "joinLoopIter"), (46, "joinLifeReads"), (47, "tokenReads"), (48, "holdLinks"),
    (49, "unlinkLinks"), (50, "searchAll"), (51, "publishSearch"), (52, "registered"),
    (53, "maxReservations"), (54, "maxPromises"), (55, "maxJoins")]

def profLine (tag : String) (s : StoreReservationState) (liveJoins : Nat) : BaseIO Unit := do
  let a ← profCounters.get
  let start ← profStart.get
  let t := ((← IO.monoNanosNow) - start) / 1000000
  let mut line := s!"storeprof {tag} ms={t} sections={a[63]!} records={s.table.records.size} \
    live={s.table.live.size} holders={s.table.holders.size} keptLinks={s.table.keptLinks.size} \
    kept={s.table.kept.size} joins={s.table.joins.size} reservations={s.table.reservations.size} \
    rtRecords={s.records.size} promises={s.promises.size} counts={s.counts.size} \
    joinScopes={s.joinScopes.size} liveJoins={liveJoins}"
  for i in [0:16] do
    if a[i]! != 0 then
      line := line ++ s!" {profSites[i]!}={a[i]!}/{a[16 + i]! / 1000}us"
  for (i, name) in profNames do
    if a[i]! != 0 then
      line := line ++ s!" {name}={a[i]!}"
  discard <| (IO.eprintln line).toBaseIO

public def profLocked (site : Nat) (liveJoins : IO.Ref Nat) (x : Std.AtomicT StoreReservationState BaseIO α) :
    Std.AtomicT StoreReservationState BaseIO α := do
  if !profOn then return ← x
  let t0 ← IO.monoNanosNow
  let a ← x
  let t1 ← IO.monoNanosNow
  profCounters.modify fun c => ((c.modify site (· + 1)).modify (16 + site) (· + (t1 - t0))).modify 63 (· + 1)
  let s ← get
  profCounters.modify fun c =>
    ((c.modify 53 (max s.table.reservations.size)).modify 54 (max s.promises.size)).modify 55 (max s.table.joins.size)
  let n := (← profCounters.get)[63]!
  if n % 5000 == 0 then profLine "at" (← get) (← liveJoins.get)
  return a

namespace StoreScope

public def tokenId? : StoreScope → Option Nat
  | .creation => none
  | .task c | .lease c => some c.id

/--
While the creation runs, no one knows which of its record's tasks the returned job will hold, so
every task edge lives; after it, the job's own work lives with the job.
-/
def live (work : StoreWork) (own : Std.HashSet Nat) : StoreScope → BaseIO Bool
  | .creation => work.creationLive
  | .task c => do
    if ← work.creating.get then return true
    if ← c.live then return true
    if own.contains c.id then work.creationLive else return false
  | .lease c => c.live

end StoreScope

namespace StoreReservations

public def new : BaseIO StoreReservations := do
  if profOn then profStart.set (← IO.monoNanosNow)
  return {
    state := ← Std.Mutex.new {}, liveJoins := ← IO.mkRef 0,
    registry := ← (Array.range registryShards).mapM fun _ => Std.Mutex.new {}}

def register (self : StoreReservations) (id : Nat) (cell : TaskCell) : BaseIO Unit := do
  profBump 52
  let some shard := self.registry[id % registryShards]? | return
  shard.atomically (modify (·.insert id cell))

def lookup (self : StoreReservations) (id : Nat) : BaseIO (Option TaskCell) := do
  let some shard := self.registry[id % registryShards]? | return none
  shard.atomically (return (← get)[id]?)

def ownCells (self : StoreReservations) (ids : List Nat) : BaseIO (List TaskCell) :=
  ids.filterMapM self.lookup

/-- The `.task` ids of `token?` that belong to this build. -/
public def ownIds (self : StoreReservations) (token? : Option WorkToken) : BaseIO (List Nat) :=
  (WorkToken.taskIds token?).filterM fun id => return (← self.lookup id).isSome

def heldOf (self : StoreReservations) (c : TaskCell) : BaseIO (List TaskCell) := do
  self.ownCells (← c.heldIds)

partial def holdAll (self : StoreReservations)
    (revived : Array TaskCell) (links : Array (TaskCell × TaskCell)) :
    List (TaskCell × TaskCell) → BaseIO (Array TaskCell × Array (TaskCell × TaskCell))
  | [] => return (revived, links)
  | (holder, c) :: rest => do
    let links := links.push (holder, c)
    if (← c.state.modifyGet fun s => (s, s + 2)) == 1 then
      let more ← self.heldOf c
      self.holdAll (revived.push c) links ((more.map (c, ·)) ++ rest)
    else
      self.holdAll revived links rest

partial def unholdAll (self : StoreReservations)
    (dead : Array TaskCell) (links : Array (Nat × Nat)) :
    List (TaskCell × TaskCell) → BaseIO (Array TaskCell × Array (Nat × Nat))
  | [] => return (dead, links)
  | (holder, c) :: rest => do
    let links := links.push (holder.id, c.id)
    if (← c.state.modifyGet fun s => (s, s - 2)) == 3 then
      let more ← self.heldOf c
      self.unholdAll (dead.push c) links ((more.map (c, ·)) ++ rest)
    else
      self.unholdAll dead links rest

def finishCell (self : StoreReservations) (c : TaskCell) :
    BaseIO (Array TaskCell × Array (Nat × Nat)) := do
  if (← c.state.modifyGet fun s => (s, s ||| 1)) == 0 then
    let more ← self.heldOf c
    self.unholdAll #[c] #[] (more.map (c, ·))
  else
    return (#[], #[])

partial def closureLoop (self : StoreReservations)
    (seen : Std.HashSet Nat) (acc : Array TaskCell) :
    List Nat → BaseIO (Array TaskCell)
  | [] => return acc
  | id :: rest => do
    if seen.contains id then return ← self.closureLoop seen acc rest
    let some c ← self.lookup id | return ← self.closureLoop (seen.insert id) acc rest
    let more ← c.heldIds
    self.closureLoop (seen.insert id) (acc.push c) (more ++ rest)

/-- A job's own work in this build: its `.task` tokens, their inputs and their finished `inner`. -/
public def tokenClosure (self : StoreReservations) (token? : Option WorkToken) :
    BaseIO (Array TaskCell) :=
  self.closureLoop {} #[] (WorkToken.taskIds token?)

/-- A reader for the table's cycle search: a `.task` token of this build by its id. -/
public def token (self : StoreReservations) (id : Nat) : BaseIO (Option ReservationTable.TokenView) := do
  profBump 47
  let some c ← self.lookup id | return none
  let innerTask ← c.inner.get
  let inner := if (← IO.hasFinished innerTask) then WorkToken.taskIds innerTask.get else []
  return some {record := c.record, live := (← c.state.get) != 1, inputs := c.inputs, inner}

/-- A reader for the table's cycle search; its callers hold the mutex. It omits edges that ended. -/
public def readEdges (self : StoreReservations) (s : StoreReservationState)
    (id : ReservationTable.RecId) :
    BaseIO (List (ReservationTable.Target BuildKey StoreSnap × Option Nat)) := do
  profBump 34
  let some work := s.records[id]? | return []
  let own : Std.HashSet Nat ← match (← work.job?.get) with
    | some job => do
      let tokens ← self.tokenClosure job.token?
      profBump 35 tokens.size
      pure (tokens.foldl (fun ids t => ids.insert t.id) {})
    | none => pure {}
  (← work.edges.get).filterMapM fun edge => do
    let (target, scope) : ReservationTable.Target BuildKey StoreSnap × StoreScope := match edge with
      | .key k scope => (.key k, scope)
      | .snapshot snap scope => (.snapshot snap, scope)
    if ← scope.live work own then return some (target, scope.tokenId?) else return none

/-- A reader for the table's cycle search; its callers hold the mutex. -/
public def hasEnded (s : StoreReservationState) (id : ReservationTable.RecId) : BaseIO Bool := do
  let some work := s.records[id]? | return true
  work.hasEnded

/-- A reader for the table's cycle search: whether the record's creation and created job ended. -/
public def jobEnded (s : StoreReservationState) (id : ReservationTable.RecId) : BaseIO Bool := do
  let some work := s.records[id]? | return true
  return !(← work.creationLive)

public def snapEnded (snap : StoreSnap) : BaseIO Bool :=
  IO.hasFinished snap.task

public def snapId (snap : StoreSnap) : Nat :=
  snap.id

public def snapTokens (snap : StoreSnap) : List Nat :=
  snap.tokens

/-- A reader for the table's cycle search; its callers hold the mutex. -/
public def joinLife (s : StoreReservationState) (id : ReservationTable.JoinId) :
    BaseIO ReservationTable.JoinLife := do
  profBump 46
  match s.joinScopes[id]? with
  | none | some .root => return .live
  | some (.creation work) => return if (← work.creationLive) then .live else .ended
  | some (.task t) => return if (← t.live) then .live else .dormant
  | some (.lease t joined life) =>
    if ← t.live then return .live
    return if (← joined.life.get) == life then .fallback else .ended

/-- The scope of a join made from this context, accepted on the record `joined`. -/
public def joinScope (self : StoreReservations) (joined : StoreWork) : BaseIO JoinScope := do
  match self.scope, self.work? with
  | .lease t, _ => return .lease t joined (← joined.life.get)
  | .task t, _ => return .task t
  | .creation, some work => return .creation work
  | .creation, none => return .root

/-- What a snapshot hit of `job` reached in this build. -/
public def newSnap (self : StoreReservations) (job : OpaqueJob) : BaseIO StoreSnap := do
  return {id := ← nextId, tokens := ← self.ownIds job.token?, task := job.task}

/-- Keeps the lock-free counter in step with the table's debits. -/
public def subtractEnded (self : StoreReservations) (n : Nat) : BaseIO Unit := do
  if n != 0 then self.liveJoins.modify (· - n)

/-- The end of a record's life takes its dormant task joins out of the counter; they stay for revival. -/
def suspendRecordJoins (self : StoreReservations) (id : ReservationTable.RecId) :
    Std.AtomicT StoreReservationState BaseIO Unit := do
  let s ← get
  let u ← ReservationTable.suspendDormant (m := BaseIO) (joinLife s) s.table id
  set {s with table := u.table}
  self.subtractEnded u.endedJoins

/-- The search over the given joins, or every live join, with this build's readers. -/
def searchJoins (self : StoreReservations) (s : StoreReservationState)
    (table : ReservationTable.Table BuildKey StoreSnap) (only? : Option (List ReservationTable.JoinId)) :
    BaseIO (ReservationTable.Update BuildKey StoreSnap (Option (List BuildKey))) :=
  ReservationTable.checkJoins (m := BaseIO) (self.readEdges s) (hasEnded s) (jobEnded s) snapEnded
    snapId snapTokens (joinLife s) self.token table only? (fun k => profBump (35 + k))

/--
Installs a table update under the lock. A search can finish records itself, so the runtime half of
each record the update finished ends here too: its life ends, once per life, and its edges go, those
that carry a token into the table's kept edges, where a later hold of the token still reaches them.
-/
public def install (self : StoreReservations) (u : ReservationTable.Update BuildKey StoreSnap α) :
    Std.AtomicT StoreReservationState BaseIO α := do
  modify fun s => {s with table := u.table}
  self.subtractEnded u.endedJoins
  for id in u.finished do
    let s ← get
    if let some work := s.records[id]? then
      let edges ← work.edges.get
      work.edges.set []
      work.life.modify (· + 1)
      let kept := edges.filterMap fun
        | .key k (.task c) => some (c.id, .key k)
        | .snapshot snap (.task c) => some (c.id, .snapshot snap)
        | _ => none
      set {s with
        table := ReservationTable.keepEdges s.table id kept, records := s.records.erase id}
    self.suspendRecordJoins id
  return u.value

/-- Ends the record's present life; callers hold the table's lock. -/
def finishLife (self : StoreReservations) (work : StoreWork) :
    Std.AtomicT StoreReservationState BaseIO Unit := do
  let s ← get
  unless s.records.contains work.id do return
  let u := ReservationTable.finishRecord s.table work.id
  self.install {u with finished := work.id :: u.finished}

/-- Callers hold the table's lock: a share taken or the job's end recorded meanwhile decides. -/
def retireIfIdle (self : StoreReservations) (work : StoreWork) :
    Std.AtomicT StoreReservationState BaseIO Unit := do
  if (← work.count.get) != 0 then return
  if (← work.job?.get).isSome && !(← work.jobDone.get) then return
  self.finishLife work

/--
A share taken on a record whose count was zero brings it back among its key's live records. A life
whose creation and job ended but whose finish map has not run yet is finished first.
-/
public def enter (self : StoreReservations) (work : StoreWork) : BaseIO Unit :=
  self.state.atomically <| profLocked 3 self.liveJoins do
    -- A second entrant must not run before the first has published a revived record.
    if (← work.count.modifyGet fun n => (n, n + 1)) == 0 then
      if (← get).records.contains work.id && !(← work.creationLive) then
        self.finishLife work
      let s ← get
      set {s with table := ReservationTable.revive s.table work.id, records := s.records.insert work.id work}

public def leave (self : StoreReservations) (work : StoreWork) : BaseIO Unit := do
  if (← work.count.modifyGet fun n => (n - 1, n - 1)) == 0 then
    self.state.atomically (profLocked 4 self.liveJoins (self.retireIfIdle work))

/-- The job's finish map. -/
public def jobFinished (self : StoreReservations) (work : StoreWork) : BaseIO Unit :=
  self.state.atomically <| profLocked 5 self.liveJoins do
    work.jobDone.set true
    self.retireIfIdle work

/-- A last hold may end a join whose record already finished, so it leaves the counter here. -/
def suspendDeadLocked (self : StoreReservations) (dead : Array TaskCell) :
    Std.AtomicT StoreReservationState BaseIO Unit := do
  for c in dead do
    unless (← c.joins.get).isEmpty do self.suspendRecordJoins c.record

/--
Takes the holds of `holder` on the `.task` tokens `held`, each recorded in the table as a link, and
raises the counter for the joins that a first hold brought back. Returns whether the holds made a
join or an edge count from a key, so that a search is due. Callers hold the table's lock.
-/
def takeHolds (self : StoreReservations) (holder : TaskCell) (held : List TaskCell) :
    Std.AtomicT StoreReservationState BaseIO Bool := do
  let (revived, links) ← self.holdAll #[] #[] (held.map (holder, ·))
  let mut joins ← revived.foldlM (init := []) fun ids c => return (← c.joins.get) ++ ids
  let mut check := !revived.isEmpty
  for (h, c) in links do
    profBump 48
    let r ← self.install
      (ReservationTable.hold (← get).table h.id h.record [(c.id, c.record)] joins)
    joins := []
    self.liveJoins.modify (· + r.resumed)
    check := check || r.check
  return check

def searchAll (self : StoreReservations) :
    Std.AtomicT StoreReservationState BaseIO (Option (List BuildKey)) := do
  profBump 50
  let s ← get
  self.install (← self.searchJoins s s.table none)

/--
The returned job can come from another key without a fetch. Check its new token path before a
store hit or reservation waiter can observe a successful creation.
-/
public def publishJob (self : StoreReservations) (key : BuildKey) (work : StoreWork)
    (job : Job (BuildData key)) (store : IO.Ref BuildStore) : BaseIO (Option (List BuildKey)) :=
  self.state.atomically <| profLocked 6 self.liveJoins do
    let s ← get
    let some original := s.table.records[work.id]?
      | return panic! "a reserved key has no record"
    let candidate := ReservationTable.complete s.table key work.id (← self.ownIds job.token?)
    let checked ← if (← self.liveJoins.get) == 0 then
        pure ({table := candidate, value := none} :
          ReservationTable.Update BuildKey StoreSnap (Option (List BuildKey)))
      else do profBump 51; self.searchJoins s candidate none
    if checked.value.isSome then
      -- Failure keeps its reservation until the normal error path publishes its outcome.
      discard <| self.install {checked with table := {checked.table with
        records := checked.table.records.insert work.id original,
        reservations := checked.table.reservations.insert key work.id}}
      return checked.value
    work.job?.set (some job.toOpaque)
    store.modify (·.insert key job)
    work.creating.set false
    discard <| self.install checked
    modify fun s => {s with promises := s.promises.erase key}
    return none

/--
The context for the body of a task that a job constructor makes, which holds `inputs` while it lives.
Outside any record no edge is kept, so no token is made. Returns the cycle that the hold closed.
-/
public def withToken (self : StoreReservations) (inputs : List WorkToken)
    (inner : Task (Option WorkToken) := .pure none) :
    BaseIO (StoreReservations × Option WorkToken × Option (List BuildKey)) := do
  let some work := self.work? | return (self, none, none)
  let held ← self.ownCells (WorkToken.tasksIds inputs)
  let cell ← TaskCell.new (← nextId) work.id (held.map (·.id)) inner
  self.register cell.id cell
  let cycle? ← if held.isEmpty then pure none else
    self.state.atomically <| profLocked 7 self.liveJoins do
      let check ← self.takeHolds cell held
      -- With no join counting, no cycle through a join can close; a join made later searches itself.
      if check && (← self.liveJoins.get) != 0 then self.searchAll else return none
  return ({self with scope := .task cell}, some (.task cell.id), cycle?)

/--
Ends a token's task. A token that holds work stops under the table's lock, so that the links of its
holds leave the table with them.
-/
def releaseCell (self : StoreReservations) (cell : TaskCell) : BaseIO Unit := do
  if !(← cell.heldIds).isEmpty then
    self.state.atomically <| profLocked 8 self.liveJoins do
      let (dead, links) ← self.finishCell cell
      for (holder, held) in links do
        profBump 49
        modify fun s => {s with table := ReservationTable.unlink s.table holder [held]}
      self.suspendDeadLocked dead
  else
    let (dead, _) ← self.finishCell cell
    if ← dead.anyM (fun c => return !(← c.joins.get).isEmpty) then
      self.state.atomically (profLocked 9 self.liveJoins (self.suspendDeadLocked dead))

def release (self : StoreReservations) (token : WorkToken) : BaseIO Unit := do
  let .task id := token | return
  if let some cell ← self.lookup id then self.releaseCell cell

/-- Gives back the holds of a token whose task never ran, as a holder that failed at once. -/
public def dropToken (self : StoreReservations) (token? : Option WorkToken) : BaseIO Unit := do
  if let some token := token? then self.release token

/-- The share of a task that Lake's job constructors start in this context's work. -/
@[inline] public def enterWork (self : StoreReservations) : BaseIO Unit := do
  if let some work := self.work? then self.enter work

@[inline] public def leaveWork (self : StoreReservations) : BaseIO Unit := do
  if let some work := self.work? then self.leave work

/-- The end of a constructor's task, when its share is released. -/
public def finishWork (self : StoreReservations) (token? : Option WorkToken) : BaseIO Unit := do
  if let some token := token? then self.release token
  self.leaveWork

/--
Publishes the inner job's token that a `Job.bindM` callback returned, held by the bind's token, and
checks the live joins that a path through the bind's token can now take further. The holds of tasks
that its inputs already hold are not taken twice, so each release matches a hold. The hold and the
publication come before the counter read, as an edge's cons does.
-/
public def resolveInner (self : StoreReservations) (token? : Option WorkToken)
    (inner? : Option WorkToken) : BaseIO (Option (List BuildKey)) := do
  let some (.task holderId) := token? | return none
  let some holder ← self.lookup holderId | return none
  let innerCells ← self.ownCells (WorkToken.taskIds inner?)
  let innerIds := innerCells.map (·.id)
  if innerIds.isEmpty then return none
  let fresh := innerCells.filter fun c => !holder.inputs.contains c.id
  let published := Task.pure (some (.combine (innerIds.map .task)))
  self.state.atomically <| profLocked 10 self.liveJoins do
    discard <| self.takeHolds holder fresh
    holder.inner.set published
    let cycle? ← if (← self.liveJoins.get) != 0 then self.searchAll else pure none
    if cycle?.isSome then
      -- A rejected inner job is never awaited; undo its hold and inner publication atomically.
      holder.inner.set (.pure none)
      let (dead, links) ← self.unholdAll #[] #[] (fresh.map (holder, ·))
      for (h, held) in links do
        modify fun s => {s with table := ReservationTable.unlink s.table h [held]}
      self.suspendDeadLocked dead
    return cycle?

/--
Runs `act` with a lease on this context's record, so that a raw task's fetches stay in the graph. A
lease outside every record still scopes the run's joins.
-/
public def lease (self : StoreReservations) (act : StoreReservations → BaseIO α) : BaseIO α := do
  let cell ← TaskCell.new (← nextId) (self.work?.map (·.id) |>.getD 0)
  self.enterWork
  let a ← act {self with scope := .lease cell}
  self.releaseCell cell
  self.leaveWork
  return a

/-- A fetch edge from this context to `key`. -/
@[inline] public def keyEdge (self : StoreReservations) (key : BuildKey) : StoreEdge :=
  .key key self.scope

/--
Adds the fetch edge from `source` to `target` and checks it. The cons comes before the counter read,
and a join raises the counter before its search, so one of the two sees a closing edge.
-/
public def recordEdge (self : StoreReservations) (source : StoreWork) (edge : StoreEdge) :
    BaseIO (Option (List BuildKey)) := do
  let target : ReservationTable.Target BuildKey StoreSnap := match edge with
    | .key k _ => .key k
    | .snapshot snap _ => .snapshot snap
  source.edges.modify (edge :: ·)
  profBump 32
  if (← self.liveJoins.get) == 0 then return none
  profBump 33
  self.state.atomically <| profLocked 11 self.liveJoins do
    let s ← get
    self.install (← ReservationTable.checkFetch (m := BaseIO) (self.readEdges s) (hasEnded s) (jobEnded s)
      snapEnded snapId snapTokens (joinLife s) self.token s.table source.id target (fun k => profBump (35 + k)))

/-- Prints the profile's totals and the table's sizes at the end of a build. -/
public def profReport (self : StoreReservations) : BaseIO Unit := do
  if !profOn then return
  self.state.atomically do profLine "final" (← get) (← self.liveJoins.get)

end StoreReservations
end Lake
