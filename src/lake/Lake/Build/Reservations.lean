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
  /--
  The cells that this one holds. `holders` names cells by id, so that cells form no reference cycle,
  which reference counting would never free.
  -/
  inputs : List TaskCell := []
  inner : IO.Ref (Task (Option WorkToken))
  done : IO.Ref Bool
  joins : IO.Ref (List Nat)
  /-- The ids of the cells that hold this one; a holder stays listed after its task ends. -/
  holders : IO.Ref (List Nat)
  /--
  Whether this cell or a cell below it has a task-scoped join. A cell that holds a marked cell is
  marked too, so a hold or a release walks below a cell only when it is marked.
  -/
  reachesJoin : IO.Ref Bool
  /-- The hold epoch in which a walk found this cell not counting; `0` for none. -/
  deadIn : IO.Ref Nat

/-- The number of shards of the token registry, so that constructors that run at once seldom wait. -/
def registryShards : Nat := 64

/-- This build's `.task` cells by id. -/
public abbrev TaskRegistry := Array (Std.Mutex (Std.HashMap Nat TaskCell))

builtin_initialize profWalkOn : Bool ← return (← IO.getEnv "LAKE_STORE_PROF").isSome
/-- Per locked site `s`: `s` countsBy calls, `16 + s` countsLoop steps, `32 + s` joinLife reads, `48 + s` stamp hits. -/
builtin_initialize profWalk : IO.Ref (Array Nat) ← IO.mkRef (Array.replicate 64 0)
builtin_initialize profSite : IO.Ref Nat ← IO.mkRef 15
/-- Per locked site `s` and part `p`: ns at `32 * s + 2 * p`, count at `32 * s + 2 * p + 1`. -/
builtin_initialize profSplit : IO.Ref (Array Nat) ← IO.mkRef (Array.replicate 512 0)

public def profWalkBump (offset : Nat) : BaseIO Unit := do
  if profWalkOn then
    let s ← profSite.get
    profWalk.modify fun a => a.modify (offset + s) (· + 1)

/-- The thread that holds the store lock in a counted section; other threads' work counts at site 15. -/
builtin_initialize profLockTid : IO.Ref UInt64 ← IO.mkRef 0
builtin_initialize profSplitOn : Bool ← return (← IO.getEnv "LAKE_STORE_PROF_SPLIT").isSome

def profSplitAddAt (s part ns : Nat) : BaseIO Unit :=
  profSplit.modify fun a => (a.modify (32 * s + 2 * part) (· + ns)).modify (32 * s + 2 * part + 1) (· + 1)

@[noinline] def profForce (_ : Nat) (f : Unit → α) : α := f ()
@[noinline] def profAfter (_ : α) : BaseIO Nat := IO.monoNanosNow

/-- Times the pure `f ()` as part `part` of the current locked site; only called under the lock. -/
public def profTime (part : Nat) (f : Unit → α) : BaseIO α := do
  if !profSplitOn then return f ()
  let t0 ← IO.monoNanosNow
  let a := profForce t0 f
  let t1 ← profAfter a
  profSplitAddAt (← profSite.get) part (t1 - t0)
  return a

/-- Times `x` as part `part` of the current locked site; only called under the lock. -/
public def profTimeIO (part : Nat) (x : BaseIO α) : BaseIO α := do
  if !profSplitOn then return ← x
  let t0 ← IO.monoNanosNow
  let a ← x
  let t1 ← IO.monoNanosNow
  profSplitAddAt (← profSite.get) part (t1 - t0)
  return a

/-- Times `x`, which may run outside the lock: it counts at site 15 unless this thread holds the lock. -/
public def profTimeAny (part : Nat) (x : BaseIO α) : BaseIO α := do
  if !profSplitOn then return ← x
  let t0 ← IO.monoNanosNow
  let a ← x
  let t1 ← IO.monoNanosNow
  let s ← if (← IO.getTID) == (← profLockTid.get) then profSite.get else pure 15
  profSplitAddAt s part (t1 - t0)
  return a

def TaskRegistry.lookup (registry : TaskRegistry) (id : Nat) : BaseIO (Option TaskCell) :=
  profTimeAny 0 do
    let some shard := registry[id % registryShards]? | return none
    shard.atomically (return (← get)[id]?)

/--
The epoch of holds. Only a new hold link can make a finished cell count again, since `done` is never
cleared, so a cell found not counting stays so until `takeHolds` adds a link and raises the epoch.
Shared by every build: a cell belongs to one build, and the epoch only rises.
-/
builtin_initialize holdEpoch : IO.Ref Nat ← IO.mkRef 1

/-- The mark of every edge recorded under the lock; nothing writes it, since checks flag only pending marks. -/
public builtin_initialize settledMark : IO.Ref UInt8 ← IO.mkRef 0

/--
Whether a cell in `todo`, or a cell above it through a chain of holds, still runs. A cell found not
counting in `epoch` is not walked again. A negative answer also returns every cell it walked: the
walk visited all their holders, so none of them counts.
-/
partial def TaskRegistry.countsLoop (registry : TaskRegistry) (epoch : Nat) (seen : Std.HashSet Nat)
    (walked : Array TaskCell) : List Nat → BaseIO (Bool × Std.HashSet Nat × Array TaskCell)
  | [] => return (false, seen, walked)
  | id :: rest => do
    if seen.contains id then return ← TaskRegistry.countsLoop registry epoch seen walked rest
    profWalkBump 16
    let some c ← TaskRegistry.lookup registry id
      | return ← TaskRegistry.countsLoop registry epoch (seen.insert id) walked rest
    if (← c.deadIn.get) == epoch then
      profWalkBump 48
      return ← TaskRegistry.countsLoop registry epoch (seen.insert id) walked rest
    if !(← c.done.get) then return (true, seen, walked)
    TaskRegistry.countsLoop registry epoch (seen.insert id) (walked.push c) ((← c.holders.get) ++ rest)

/--
The hold rule: a task's work counts while its task runs or a cell that counts holds it. `dead` are
cells known not to count; a negative answer returns them with every cell that it walked, and marks
those cells with the current epoch.
-/
def TaskCell.countsBy (c : TaskCell) (registry : TaskRegistry) (dead : Std.HashSet Nat := {}) :
    BaseIO (Bool × Std.HashSet Nat) := do
  if dead.contains c.id then return (false, dead)
  if !(← c.done.get) then return (true, dead)
  let epoch ← holdEpoch.get
  if (← c.deadIn.get) == epoch then
    profWalkBump 48
    return (false, dead.insert c.id)
  profWalkBump 0
  let (live, seen, walked) ←
    TaskRegistry.countsLoop registry epoch (dead.insert c.id) #[c] (← c.holders.get)
  if live then return (true, dead)
  for w in walked do w.deadIn.set epoch
  return (false, seen)

/-- A task's work is unfinished while its task runs or a living token holds it. -/
public def TaskCell.live (c : TaskCell) (registry : TaskRegistry) : BaseIO Bool := do
  return (← c.countsBy registry).1

/-- A fresh cell; a lease outside every record has record 0. -/
public def TaskCell.new (id record : Nat) (inputs : List TaskCell := [])
    (inner : Task (Option WorkToken) := .pure none) : BaseIO TaskCell := do
  return {
    id, record, inputs, inner := ← IO.mkRef inner, done := ← IO.mkRef false, joins := ← IO.mkRef [],
    holders := ← IO.mkRef [], reachesJoin := ← IO.mkRef false, deadIn := ← IO.mkRef 0}

/--
The innermost work of a context in a record: the creation, a task that a job constructor started,
or a public `toFn` run.
-/
public inductive StoreScope where
  | creation
  | task (cell : TaskCell)
  | lease (cell : TaskCell)
  deriving Inhabited

/--
A fetch edge, with the scope of the work that consed it and its mark: 0 once fetch checks count it,
1 while it is pending, 2 once a fetch check skipped it while pending. An edge added without the lock is
born pending, until the counter read after its cons finds no join or its own check ends.
-/
public inductive StoreEdge where
  | key (key : BuildKey) (scope : StoreScope) (mark : IO.Ref UInt8)
  | snapshot (snap : StoreSnap) (scope : StoreScope) (mark : IO.Ref UInt8)

def StoreEdge.target : StoreEdge → ReservationTable.Target BuildKey StoreSnap
  | .key k _ _ => .key k
  | .snapshot snap _ _ => .snapshot snap

def StoreEdge.mark : StoreEdge → IO.Ref UInt8
  | .key _ _ m | .snapshot _ _ m => m

/--
An attempt's record. Its live count holds one share for the creation, one for each task that Lake's
job constructors start in its work, and one for each `toFn` lease; the created job's life is apart.
-/
public structure StoreWork where
  id : ReservationTable.RecId
  key : BuildKey
  /-- Resolved when the creation ends; every request that joins the record waits on it. -/
  promise : IO.Promise (StoreCreationOutcome key)
  edges : IO.Ref (List StoreEdge)
  job? : IO.Ref (Option OpaqueJob)
  /--
  The record's shares and life, in one word that steps outside the lock change by one atomic update
  each, so that a step decides on its own update's result (`StoreWork.bLive` and its siblings).
  -/
  state : IO.Ref Nat
  /-- Cleared under the table's lock when the creation returns or fails. -/
  creating : IO.Ref Bool
  /-- Raised at each end of the record's life, so a later revival is a life of its own. -/
  life : IO.Ref Nat

namespace StoreWork

/-- The record is in a life; changed only under the table's lock. -/
def bLive : Nat := 1
/-- An entrant may proceed without the lock: the life it joins is on and stays on while it holds a share. -/
def bJoinable : Nat := 2
/-- The job is published; set under the table's lock with `job?`. -/
def bPublished : Nat := 4
/-- The job's finish map ran. -/
def bDone : Nat := 8
/-- One share; the shares fill the bits above the flags. -/
def shareUnit : Nat := 16

def has (w b : Nat) : Bool := w &&& b != 0

def clear (w b : Nat) : Nat := if has w b then w - b else w

/-- No share is left, the life is on, and no published job is still waiting for its finish map. -/
def retireDue (w : Nat) : Bool :=
  w < shareUnit && has w bLive && !(has w bPublished && !has w bDone)

/-- The new record holds its creation's share. -/
public def new (id : ReservationTable.RecId) (key : BuildKey)
    (promise : IO.Promise (StoreCreationOutcome key)) : BaseIO StoreWork := do
  return {
    id, key, promise, edges := ← IO.mkRef [], job? := ← IO.mkRef none,
    state := ← IO.mkRef (shareUnit + bLive + bJoinable), creating := ← IO.mkRef true,
    life := ← IO.mkRef 0}

/-- The creation's promise, as a creation of `key`. -/
public def promiseOf? (work : StoreWork) (key : BuildKey) : Option (IO.Promise (StoreCreationOutcome key)) :=
  if h : work.key = key then
    some (cast (congrArg (fun k => IO.Promise (StoreCreationOutcome k)) h) work.promise)
  else none

/--
The job's finish map can run after continuations attached later, so the job's own end counts. The
finish map runs only after the job's task finished, so `bDone` changing outside the lock never
changes this value.
-/
def jobLive (work : StoreWork) : BaseIO Bool := do
  match ← work.job?.get with
  | none => return false
  | some job => return !has (← work.state.get) bDone && !(← IO.hasFinished job.task)

/-- The creation's own work: it lives while the creation runs or its created job is unfinished. -/
public def creationLive (work : StoreWork) : BaseIO Bool := do
  if ← work.creating.get then return true
  work.jobLive

/--
Takes a share; true when the entrant may proceed at once. A share taken from none leaves the record
not joinable until `settle` has revived it.
-/
def enterUpdate (work : StoreWork) : BaseIO Bool :=
  work.state.modifyGet fun w =>
    let w := (if w < shareUnit then clear w bJoinable else w) + shareUnit
    (has w bJoinable, w)

/-- Releases a share, and with `finished` records the job's finish map; true when the retire is due. -/
def leaveUpdate (work : StoreWork) (finished : Bool) : BaseIO Bool :=
  work.state.modifyGet fun w =>
    let w := w - shareUnit
    let w := if finished then w ||| bDone else w
    (retireDue w, w)

/-- Records the job's finish map; true when the retire is due. -/
def doneUpdate (work : StoreWork) : BaseIO Bool :=
  work.state.modifyGet fun w =>
    let w := w ||| bDone
    (retireDue w, w)

/-- Claims the end of the record's life when `due` holds of its word; callers hold the table's lock. -/
def claimEnd (work : StoreWork) (due : Nat → Bool) : BaseIO Bool :=
  work.state.modifyGet fun w =>
    if due w then (true, clear (clear w bLive) bJoinable) else (false, w)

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

/-- The `.task` ids of `c`'s resolved `inner`. An id can repeat. -/
def TaskCell.innerIds (c : TaskCell) : BaseIO (List Nat) := do
  let innerTask ← c.inner.get
  return if (← IO.hasFinished innerTask) then WorkToken.taskIds innerTask.get else []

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
The reservation table and the records of this build change together under the mutex. The table keeps
each key, record and token in cells, and a record's runtime state is in its `StoreWork`, so that an
update under the mutex copies one cell's value, not a map.
-/
public structure StoreReservationState where
  table : ReservationTable.CellTable BuildKey StoreSnap := {}
  /-- Every record of this build from its reservation on; `StoreWork.inLife` says which are in a life. -/
  works : Std.TreeMap ReservationTable.RecId StoreWork := {}
  joinScopes : Std.TreeMap ReservationTable.JoinId JoinScope := {}
  /-- `StoreReservations.registry`, for the readers that get only this state. -/
  registry : TaskRegistry := #[]

/-- The record `id` if it is in a life now. -/
public def StoreReservationState.inLife? (s : StoreReservationState) (id : ReservationTable.RecId) :
    BaseIO (Option StoreWork) := do
  let some work := s.works[id]? | return none
  return if StoreWork.has (← work.state.get) StoreWork.bLive then some work else none

/--
The table is shared by a build's tasks. A creation runs with its own record as `work?`, so the jobs
it starts and the fetches they make carry that record in the context they capture.
-/
public structure StoreReservations where
  state : Std.Mutex StoreReservationState
  /-- At least the joins that count, so a fetch that reads zero needs no check. -/
  liveJoins : IO.Ref Nat
  /-- This build's `.task` cells by id; foreign ids from earlier builds miss here. -/
  registry : TaskRegistry
  work? : Option StoreWork := none
  scope : StoreScope := .creation

/-- Kept jobs of an earlier build in the same process can meet this build's tokens. -/
builtin_initialize storeIds : IO.Ref Nat ← IO.mkRef 0

def nextId : BaseIO Nat :=
  storeIds.modifyGet fun n => (n, n + 1)

builtin_initialize profOn : Bool ← return (← IO.getEnv "LAKE_STORE_PROF").isSome
builtin_initialize profCounters : IO.Ref (Array Nat) ← IO.mkRef (Array.replicate 96 0)
builtin_initialize profStart : IO.Ref Nat ← IO.mkRef 0

public def profBump (i : Nat) (n : Nat := 1) : BaseIO Unit := do
  if profOn then profCounters.modify fun a => a.modify i (· + n)

/-- Phase `j` accrues to slot `86 + j`, in ns, until the next switch. -/
builtin_initialize profPhaseState : IO.Ref (Nat × Nat) ← IO.mkRef (9, 0)

public def profPhase (j : Nat) : BaseIO Unit := do
  if !profOn then return
  let t ← IO.monoNanosNow
  let (cur, last) ← profPhaseState.get
  if last != 0 then profCounters.modify fun a => a.modify (86 + cur) (· + (t - last))
  profPhaseState.set (j, t)

def profPhases : Array String :=
  #["p0", "p1", "p2", "p3", "p4", "p5", "p6", "p7", "lockedOther", "unlocked"]

def profParts : Array String :=
  #["lookup", "table", "keepEdges", "suspend", "records", "p5", "counts", "store", "alloc",
    "p9", "p10", "p11", "p12", "p13", "free", "wait"]

def profSites : Array String :=
  #["reserveOrJoin", "endJoin", "failPath", "enter", "leave", "jobFinished", "publishJob", "withToken",
    "releaseCell", "releaseDead", "resolveInner", "recordEdge", "counts", "s13", "s14", "s15"]

def profNames : Array (Nat × String) :=
  #[(32, "recordEdgeCalls"), (33, "recordEdgeChecked"), (34, "readEdges"), (35, "closureCells"),
    (46, "joinLifeReads"), (47, "tokenReads"), (48, "holdLinks"),
    (49, "unlinkLinks"), (50, "searchAll"), (51, "publishSearch"), (52, "registered"),
    (56, "takeHolds"), (57, "heldDirect"), (58, "revived"), (59, "deadWalk"), (60, "markWalk"),
    (61, "lookups"), (82, "freshTokens"), (83, "deadCells"), (84, "finishedInstalled"),
    (85, "epochBumps"), (36, "fetchLocked"), (37, "fetchLockFree"), (38, "secondReadJoin"),
    (39, "casSettled"), (40, "casRecheck"), (41, "markFlags"), (42, "markAllocs"), (43, "drop.fetch"),
    (44, "drop.joinOwner"), (45, "drop.hold"), (53, "drop.inner"), (54, "drop.publish"),
    (55, "joinErrEnds")]

def profLine (tag : String) (s : StoreReservationState) (liveJoins : Nat) : BaseIO Unit := do
  let a ← profCounters.get
  let start ← profStart.get
  let t := ((← IO.monoNanosNow) - start) / 1000000
  let mut line := s!"storeprof {tag} ms={t} sections={a[63]!} records={s.table.records.size} \
    keys={s.table.keys.size} tokens={s.table.tokens.size} joins={s.table.joins.size} \
    works={s.works.size} joinScopes={s.joinScopes.size} liveJoins={liveJoins}"
  for i in [0:16] do
    line := line ++ s!" {profSites[i]!}={a[i]!}/{a[16 + i]! / 1000}us"
  for (i, name) in profNames do
    line := line ++ s!" {name}={a[i]!}"
  let w ← profWalk.get
  for i in [0:16] do
    line := line ++ s!" walk.{profSites[i]!}={w[i]!}/{w[16 + i]!}/{w[32 + i]!}/{w[48 + i]!}"
  for j in [0:10] do
    line := line ++ s!" t.{profPhases[j]!}={a[86 + j]! / 1000}us"
  let sp ← profSplit.get
  for s in [0:16] do
    for p in [0:16] do
      line := line ++
        s!" split.{profSites[s]!}.{profParts[p]!}={sp[32 * s + 2 * p + 1]!}/{sp[32 * s + 2 * p]! / 1000}us"
  -- The cost of one clock read and one counter update here, to subtract the counters' own share.
  let c0 ← IO.monoNanosNow
  for _ in [0:100000] do
    let _ ← IO.monoNanosNow
  let c1 ← IO.monoNanosNow
  for _ in [0:100000] do
    profWalk.modify id
  let c2 ← IO.monoNanosNow
  line := line ++ s!" calib.clockNs={(c1 - c0) / 100000} calib.modifyNs={(c2 - c1) / 100000}"
  discard <| (IO.eprintln line).toBaseIO

def profLocked (site : Nat) (x : Std.AtomicT StoreReservationState BaseIO α) :
    Std.AtomicT StoreReservationState BaseIO α := do
  if !profOn then return ← x
  let t0 ← IO.monoNanosNow
  profSite.set site
  if profSplitOn then
    let tid ← IO.getTID
    profLockTid.set tid
  profPhase 8
  let a ← x
  profPhase 9
  profLockTid.set 0
  profSite.set 15
  let t1 ← IO.monoNanosNow
  profCounters.modify fun c => ((c.modify site (· + 1)).modify (16 + site) (· + (t1 - t0))).modify 63 (· + 1)
  return a

/--
`state.atomically` for site `site`. An acquisition that `tryLock` gets counts as `free`; one that had
to wait counts as `wait`, with the time from the failed try to holding the lock. The clock is read
only around a waiting acquisition.
-/
public def profAtomically (site : Nat) (state : Std.Mutex StoreReservationState)
    (x : Std.AtomicT StoreReservationState BaseIO α) : BaseIO α := do
  if !profOn then return ← state.atomically x
  if let some a ← state.tryAtomically (profLocked site x) then
    profSplitAddAt site 14 0
    return a
  let t0 ← IO.monoNanosNow
  state.atomically do
    profSplitAddAt site 15 ((← IO.monoNanosNow) - t0)
    profLocked site x

/-- Times `x` as part `part` of the current locked site; only called under the lock. -/
public def profTimeAt (part : Nat) (x : Std.AtomicT StoreReservationState BaseIO α) :
    Std.AtomicT StoreReservationState BaseIO α := do
  if !profSplitOn then return ← x
  let t0 ← IO.monoNanosNow
  let a ← x
  let t1 ← IO.monoNanosNow
  profSplitAddAt (← profSite.get) part (t1 - t0)
  return a

namespace StoreScope

public def tokenId? : StoreScope → Option Nat
  | .creation => none
  | .task c | .lease c => some c.id

/--
While the creation runs, no one knows which of its record's tasks the returned job will hold, so
every task edge lives; after it, the job's own work lives with the job. `own` gives that work; only
an ended task's edge while the job runs needs it.
-/
def live (work : StoreWork) (own : BaseIO (Std.HashSet Nat)) (registry : TaskRegistry) :
    StoreScope → BaseIO Bool
  | .creation => work.creationLive
  | .task c => do
    if ← work.creating.get then return true
    if ← c.live registry then return true
    if !(← work.creationLive) then return false
    return (← own).contains c.id
  | .lease c => c.live registry

/-- Whether two scopes are one context's: its record's creation, or one task or lease. -/
def same : StoreScope → StoreScope → Bool
  | .creation, .creation => true
  | .task c, .task c' | .lease c, .lease c' => c.id == c'.id
  | _, _ => false

end StoreScope

/--
Removes the row that `edge` is: the newest row with its key and scope whose mark is the same ref. Rows
recorded under the lock share `settledMark`, and identical settled rows give one graph edge.
-/
public def StoreWork.dropEdge (work : StoreWork) (edge : StoreEdge) : BaseIO Unit := do
  let rows ← work.edges.get
  let mut i := 0
  for e in rows do
    let same := match e, edge with
      | .key k s _, .key k' s' _ => k == k' && s.same s'
      | .snapshot n s _, .snapshot n' s' _ => n.id == n'.id && s.same s'
      | _, _ => false
    if same && (← e.mark.ptrEq edge.mark) then
      -- Only the head gains rows outside the lock, so the row keeps its distance from the tail.
      work.edges.modify fun cur => cur.eraseIdx (cur.length - rows.length + i)
      return
    i := i + 1

namespace StoreReservations

public def new : BaseIO StoreReservations := do
  if profOn then profStart.set (← IO.monoNanosNow)
  let registry : TaskRegistry ← (Array.range registryShards).mapM fun _ => Std.Mutex.new {}
  let state ← Std.Mutex.new ({registry := registry} : StoreReservationState)
  return {state, liveJoins := ← IO.mkRef 0, registry}

def register (self : StoreReservations) (id : Nat) (cell : TaskCell) : BaseIO Unit := do
  profBump 52
  let some shard := self.registry[id % registryShards]? | return
  shard.atomically (modify (·.insert id cell))

def lookup (self : StoreReservations) (id : Nat) : BaseIO (Option TaskCell) := do
  profBump 61
  TaskRegistry.lookup self.registry id

def ownCells (self : StoreReservations) (ids : List Nat) : BaseIO (List TaskCell) :=
  ids.filterMapM self.lookup

/-- The `.task` ids of `token?` that belong to this build. -/
public def ownIds (self : StoreReservations) (token? : Option WorkToken) : BaseIO (List Nat) :=
  (WorkToken.taskIds token?).filterM fun id => return (← self.lookup id).isSome

/--
The cells at and below `todo` that do not count, each once: only the marked ones, unless
`everyCell`. The walk goes below a cell only when that cell does not count, since everything that a
counting cell holds counts. `dead` are cells known not to count.
-/
partial def deadLoop (self : StoreReservations) (everyCell : Bool) (dead visited : Std.HashSet Nat)
    (acc : Array TaskCell) : List TaskCell → BaseIO (Array TaskCell)
  | [] => return acc
  | c :: rest => do
    if visited.contains c.id || !(everyCell || (← c.reachesJoin.get)) then
      return ← self.deadLoop everyCell dead visited acc rest
    let visited := visited.insert c.id
    profBump 59
    let (live, dead) ← c.countsBy self.registry dead
    if live then return ← self.deadLoop everyCell dead visited acc rest
    let below := c.inputs ++ (← self.ownCells (← c.innerIds))
    self.deadLoop everyCell dead visited (acc.push c) (below ++ rest)

/-- Marks the cells in `todo` and every cell that holds one of them, through chains of holds. -/
partial def markLoop (self : StoreReservations) : List TaskCell → BaseIO Unit
  | [] => return
  | c :: rest => do
    if ← c.reachesJoin.get then return ← self.markLoop rest
    c.reachesJoin.set true
    profBump 60
    self.markLoop ((← self.ownCells (← c.holders.get)) ++ rest)

partial def closureLoop (self : StoreReservations)
    (seen : Std.HashSet Nat) (acc : Array TaskCell) :
    List TaskCell → BaseIO (Array TaskCell)
  | [] => return acc
  | c :: rest => do
    if seen.contains c.id then return ← self.closureLoop seen acc rest
    let more := c.inputs ++ (← self.ownCells (← c.innerIds))
    self.closureLoop (seen.insert c.id) (acc.push c) (more ++ rest)

/-- A job's own work in this build: its `.task` tokens, their inputs and their finished `inner`. -/
public def tokenClosure (self : StoreReservations) (token? : Option WorkToken) :
    BaseIO (Array TaskCell) := do
  self.closureLoop {} #[] (← self.ownCells (WorkToken.taskIds token?))

/-- A reader for the table's cycle search: a `.task` token of this build by its id. -/
public def token (self : StoreReservations) (id : Nat) : BaseIO (Option ReservationTable.TokenView) := do
  profBump 47
  let some c ← self.lookup id | return none
  return some {
    record := c.record, live := ← c.live self.registry, inputs := c.inputs.map (·.id),
    inner := ← c.innerIds}

/--
A reader for the table's cycle search; its callers hold the mutex. It omits edges that ended, and for a
fetch check, which passes the mark of the edge it checks, other fetches' pending edges.
-/
public def readEdges (self : StoreReservations) (s : StoreReservationState)
    (id : ReservationTable.RecId) (fetchCheck : Option (IO.Ref UInt8) := none) :
    BaseIO (List (ReservationTable.Target BuildKey StoreSnap × Option Nat)) := do
  profBump 34
  let some work ← s.inLife? id | return []
  let ownRef ← IO.mkRef (none : Option (Std.HashSet Nat))
  let own : BaseIO (Std.HashSet Nat) := do
    if let some ids := (← ownRef.get) then return ids
    let ids ← match (← work.job?.get) with
      | some job => do
        let tokens ← self.tokenClosure job.token?
        profBump 35 tokens.size
        pure (tokens.foldl (fun ids t => ids.insert t.id) {})
      | none => pure {}
    ownRef.set (some ids)
    return ids
  (← work.edges.get).filterMapM fun edge => do
    -- The flag makes the owner run the edge's own check, after this one, so that check sees what this
    -- one adds. The update is atomic because the owner settles the mark without the lock.
    if let some checked := fetchCheck then
      unless (← edge.mark.ptrEq settledMark) || (← edge.mark.ptrEq checked) do
        let m ← edge.mark.modifyGet fun m => (m, if m == 1 then 2 else m)
        if m == 1 then profBump 41
        if m != 0 then return none
    let scope := match edge with | .key _ scope _ | .snapshot _ scope _ => scope
    if ← scope.live work own self.registry then return some (edge.target, scope.tokenId?) else return none

open StoreWork in
/--
The `ended` reader of the table's checks, which call it right before they retire a record: it claims
the end of the record's life, so a check retires only by its own update. Callers hold the mutex.
-/
public def claimEnded (s : StoreReservationState) (id : ReservationTable.RecId) : BaseIO Bool := do
  let some work := s.works[id]? | return true
  -- A task only goes from running to finished, so this read stays true once it is.
  let taskFinished ← match ← work.job?.get with
    | some job => IO.hasFinished job.task
    | none => pure true
  work.claimEnd fun w =>
    w < shareUnit && has w bLive && !(has w bPublished && !has w bDone && !taskFinished)

/-- A reader for the table's cycle search: whether the record's creation and created job ended. -/
public def jobEnded (s : StoreReservationState) (id : ReservationTable.RecId) : BaseIO Bool := do
  let some work ← s.inLife? id | return true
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
  profWalkBump 32
  match s.joinScopes[id]? with
  | none | some .root => return .live
  | some (.creation work) => return if (← work.creationLive) then .live else .ended
  | some (.task t) => return if (← t.live s.registry) then .live else .dormant
  | some (.lease t joined life) =>
    if ← t.live s.registry then return .live
    return if (← joined.life.get) == life then .fallback else .ended

/--
The scope of a join made from this context, accepted on the record `joined`; callers hold the table's
lock. A task scope's cell, and every cell that holds it, then reach a task-scoped join.
-/
public def joinScope (self : StoreReservations) (joined : StoreWork) : BaseIO JoinScope := do
  match self.scope, self.work? with
  | .lease t, _ => return .lease t joined (← joined.life.get)
  | .task t, _ =>
    self.markLoop [t]
    return .task t
  | .creation, some work => return .creation work
  | .creation, none => return .root

/-- What a snapshot hit of `job` reached in this build. -/
public def newSnap (self : StoreReservations) (job : OpaqueJob) : BaseIO StoreSnap := do
  return {id := ← nextId, tokens := ← self.ownIds job.token?, task := job.task}

/-- Keeps the lock-free counter in step with the table's debits. -/
public def subtractEnded (self : StoreReservations) (n : Nat) : BaseIO Unit := do
  if n != 0 then self.liveJoins.modify (· - n)

/-- Runs `x` on the table; callers hold the table's lock. -/
public def onTable (x : StateT (ReservationTable.CellTable BuildKey StoreSnap) BaseIO α) :
    Std.AtomicT StoreReservationState BaseIO α := do
  let s ← get
  let (a, table) ← x.run s.table
  set {s with table}
  return a

/-- The end of a record's life takes its dormant task joins out of the counter; they stay for revival. -/
def suspendRecordJoins (self : StoreReservations) (id : ReservationTable.RecId) :
    Std.AtomicT StoreReservationState BaseIO Unit := do
  let s ← get
  if s.table.index.through ≥ s.table.nextJoin && (s.table.index.byOwner.getD id {}).isEmpty then return
  let u ← profTimeAt 3 (onTable (ReservationTable.suspendDormantM (fun j => joinLife s j) id))
  self.subtractEnded u.endedJoins

/-- The search for cycles through what `fresh` made count, with this build's readers. -/
def searchJoins (self : StoreReservations) (s : StoreReservationState) (fresh : ReservationTable.Fresh) :
    StateT (ReservationTable.CellTable BuildKey StoreSnap) BaseIO
      (ReservationTable.Outcome (Option (List BuildKey))) :=
  ReservationTable.checkJoinsM (fun r => self.readEdges s r) (fun r => claimEnded s r)
    (fun r => jobEnded s r) (fun snap => snapEnded snap) snapId snapTokens (fun j => joinLife s j)
    (fun id => self.token id) (fresh? := some fresh)

/--
Installs a transition's outcome under the lock. A search can finish records itself, so the runtime
half of each record the transition finished ends here too: its life ends, once per life, and its
edges go, those that carry a token into the table's kept edges, where a later hold of the token still
reaches them.
-/
public def install (self : StoreReservations) (u : ReservationTable.Outcome α) :
    Std.AtomicT StoreReservationState BaseIO α := do
  self.subtractEnded u.endedJoins
  profBump 84 u.finished.length
  for id in u.finished do
    if let some work ← profTimeAt 4 (do return (← get).works[id]?) then
      let edges ← work.edges.get
      work.edges.set []
      work.life.modify (· + 1)
      let kept := edges.filterMap fun
        | .key k (.task c) _ => some (c.id, .key k)
        | .snapshot snap (.task c) _ => some (c.id, .snapshot snap)
        | _ => none
      profTimeAt 2 (onTable (ReservationTable.keepEdgesM id kept))
    self.suspendRecordJoins id
  return u.value

/-- Ends the record's present life, whose end the caller claimed; callers hold the table's lock. -/
def finishLife (self : StoreReservations) (work : StoreWork) :
    Std.AtomicT StoreReservationState BaseIO Unit := do
  let u ← profTimeAt 1 (onTable (ReservationTable.finishRecordM work.id))
  self.install {u with finished := work.id :: u.finished.erase work.id}

open StoreWork in
/--
Does what the record's word says is owed, under the table's lock: the end of a life whose retire is
due, then the revival that an entrant who found no share waits for. A life whose creation and job
ended but whose finish map has not run yet is finished before that revival.
-/
def settle (self : StoreReservations) (work : StoreWork) :
    Std.AtomicT StoreReservationState BaseIO Unit := do
  if ← work.claimEnd retireDue then self.finishLife work
  let entry ← work.state.modifyGet fun w =>
    if w ≥ shareUnit && !has w bJoinable then (some (has w bLive), w) else (none, w)
  let some wasLive := entry | return
  if wasLive && !(← work.creationLive) then
    if ← work.claimEnd (has · bLive) then self.finishLife work
  profTimeAt 1 (onTable (ReservationTable.reviveM work.id))
  work.state.modify (· ||| bLive ||| bJoinable)

/-- Takes the share of an entrant; callers hold the table's lock. -/
def enterLocked (self : StoreReservations) (work : StoreWork) :
    Std.AtomicT StoreReservationState BaseIO Unit := do
  unless ← work.enterUpdate do self.settle work

public def enter (self : StoreReservations) (work : StoreWork) : BaseIO Unit := do
  unless ← work.enterUpdate do profAtomically 3 self.state (self.settle work)

public def leave (self : StoreReservations) (work : StoreWork) : BaseIO Unit := do
  if ← work.leaveUpdate false then profAtomically 4 self.state (self.settle work)

/-- The job's finish map. -/
public def jobFinished (self : StoreReservations) (work : StoreWork) : BaseIO Unit := do
  if ← work.doneUpdate then profAtomically 5 self.state (self.settle work)

/--
The creation's `leave` after `publishJob` published the job `task`, then the job's finish map. A job
that has already finished has its finish map recorded in the same update as the leave.
-/
public def leavePublished (self : StoreReservations) (work : StoreWork) (task : Task α) :
    BaseIO Unit := do
  let finished ← IO.hasFinished task
  if ← work.leaveUpdate finished then profAtomically 4 self.state (self.settle work)
  unless finished do BaseIO.chainTask task fun _ => self.jobFinished work

/-- A last hold may end a join whose record already finished, so it leaves the counter here. -/
def suspendDeadLocked (self : StoreReservations) (dead : Array TaskCell) :
    Std.AtomicT StoreReservationState BaseIO Unit := do
  for c in dead do
    unless (← c.joins.get).isEmpty do self.suspendRecordJoins c.record

/--
Takes the holds of `holder` on the `.task` tokens `held`, recorded in the table as links; `links`
pairs each held id with its record. A held token that did not count revives with the marked tokens
below it that did not count either, and the counter rises for their task-scoped joins. Returns
whether the holds made a join or an edge count from a key, so that a search is due, and what they
made count, for that search. Callers hold the table's lock.
-/
def takeHolds (self : StoreReservations) (holder : TaskCell) (held : List TaskCell)
    (links : List (Nat × ReservationTable.RecId)) :
    Std.AtomicT StoreReservationState BaseIO (Bool × ReservationTable.Fresh) := do
  profBump 56
  profBump 57 held.length
  let mut marked : List TaskCell := []
  for c in held do
    if ← c.reachesJoin.get then marked := c :: marked
  let revived ← self.deadLoop false {} {} #[] marked
  let mut joins : List Nat := []
  for c in revived do
    joins := (← c.joins.get) ++ joins
  profBump 58 revived.size
  -- While a join counts, a revived cell's edges can close a cycle through it, joins below or not.
  let dead ← if (← self.liveJoins.get) != 0 then self.deadLoop true {} {} #[] held else pure #[]
  profBump 83 dead.size
  profBump 48 held.length
  let changed : Std.HashSet Nat :=
    if revived.isEmpty && dead.isEmpty then {} else (revived ++ dead).foldl (·.insert ·.id) {}
  let check := held.any fun c => c.record != holder.record || changed.contains c.id
  let r ← self.install (← profTimeAt 1 (onTable (ReservationTable.holdM holder.id holder.record links joins)))
  self.liveJoins.modify (· + r.resumed)
  for c in held do
    c.holders.modify (holder.id :: ·)
  -- After the links, so that the walks above, which read the cells without them, go stale.
  unless held.isEmpty do
    holdEpoch.modify (· + 1)
    profBump 85
  unless marked.isEmpty do self.markLoop [holder]
  return (check, {
    tokens := held.map (·.id) ++ dead.toList.map (·.id)
    records := (dead.foldl (init := (#[], ({} : Std.HashSet Nat))) fun (out, seen) c =>
      if seen.contains c.record then (out, seen) else (out.push c.record, seen.insert c.record)).1.toList
    holds := !held.isEmpty
    joins})

def searchFresh (self : StoreReservations) (fresh : ReservationTable.Fresh) :
    Std.AtomicT StoreReservationState BaseIO (Option (List BuildKey)) := do
  profBump 50
  profBump 82 fresh.tokens.length
  let s ← get
  self.install (← onTable (self.searchJoins s fresh))

/--
The returned job can come from another key without a fetch. Check its new token path before a
store hit or reservation waiter can observe a successful creation.
-/
public def publishJob (self : StoreReservations) (key : BuildKey) (work : StoreWork)
    (job : Job (BuildData key)) (store : IO.Ref BuildStore) : BaseIO (Option (List BuildKey)) := do
  -- The job's token names only cells registered before it existed, so this reads the same here.
  let jobIds ← self.ownIds job.token?
  let opaqueJob := job.toOpaque
  profAtomically 6 self.state do
    let s ← get
    let some original ← profTimeAt 1 (onTable (ReservationTable.TableStore.record? work.id))
      | return panic! "a reserved key has no record"
    profTimeAt 1 (onTable (ReservationTable.completeM key work.id jobIds))
    let checked ← if (← self.liveJoins.get) == 0 then
        pure ({value := none} : ReservationTable.Outcome (Option (List BuildKey)))
      else do profBump 51; onTable (self.searchJoins s {tokens := jobIds})
    if checked.value.isSome then
      -- Failure keeps its reservation until the normal error path publishes its outcome.
      profBump 54
      onTable do
        ReservationTable.TableStore.setFinished work.id original.finished
        ReservationTable.TableStore.setJob work.id original.job
        ReservationTable.TableStore.setLinks work.id original.links
        ReservationTable.TableStore.setReservation key (some work.id)
      discard <| self.install checked
      return checked.value
    work.job?.set (some opaqueJob)
    work.state.modify (· ||| StoreWork.bPublished)
    profTimeIO 7 (store.modify (·.insert key job))
    work.creating.set false
    discard <| self.install checked
    return none

/--
The context for the body of a task that a job constructor makes, which holds `inputs` while it lives.
Outside any record no edge is kept, so no token is made. Returns the cycle that the hold closed. With
`enter`, it also takes the task's share of the record (`enterWork`) unless the hold closed a cycle,
in the hold's own section when there is one.
-/
public def withToken (self : StoreReservations) (inputs : List WorkToken)
    (inner : Task (Option WorkToken) := .pure none) (enter := false) :
    BaseIO (StoreReservations × Option WorkToken × Option (List BuildKey)) := do
  let some work := self.work? | return (self, none, none)
  let held ← self.ownCells (WorkToken.tasksIds inputs)
  let cell ← TaskCell.new (← nextId) work.id held inner
  self.register cell.id cell
  let links := held.map fun c => (c.id, c.record)
  let cycle? ← if held.isEmpty then do
      if enter then self.enter work
      pure none
    else
      profAtomically 7 self.state do
        let (check, made) ← self.takeHolds cell held links
        -- With no join counting, no cycle through a join can close; a join made later searches itself.
        let cycle? ← if check && (← self.liveJoins.get) != 0 then self.searchFresh made else pure none
        if cycle?.isSome then
          profBump 45
          -- The holder fails with the error and no longer waits, so its holds stop counting here.
          onTable (ReservationTable.unlinkM cell.id (held.map (·.id)))
          for c in held do
            c.holders.modify fun ids => ids.filter (· != cell.id)
          self.suspendDeadLocked (← self.deadLoop false {} {} #[] held)
        if enter && cycle?.isNone then self.enterLocked work
        return cycle?
  return ({self with scope := .task cell}, some (.task cell.id), cycle?)

/--
Ends a token's task. A token that reaches a task-scoped join ends under the table's lock: tokens
that only it kept counting stop counting, and their joins leave the counter.
-/
def releaseCell (self : StoreReservations) (cell : TaskCell) : BaseIO Unit := do
  if ← cell.reachesJoin.get then
    profAtomically 8 self.state do
      cell.done.set true
      self.suspendDeadLocked (← self.deadLoop false {} {} #[] [cell])
  else
    profBump 9
    cell.done.set true

def release (self : StoreReservations) (token : WorkToken) : BaseIO Unit := do
  let .task id := token | return
  if let some cell ← self.lookup id then self.releaseCell cell

/-- Ends a token whose task never ran, as a holder that failed at once; its holds stop counting. -/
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
checks for cycles through it: through the new holds, and through every job's closure that reaches
the bind's token and now goes on into the inner job. The holds of tasks that its inputs already
hold are not taken again, so undoing the inner job's holds keeps them, and those tasks are already
in every closure that reaches the bind's token. The hold and the publication come before the counter
read, as an edge's cons does.
-/
public def resolveInner (self : StoreReservations) (token? : Option WorkToken)
    (inner? : Option WorkToken) : BaseIO (Option (List BuildKey)) := do
  let some (.task holderId) := token? | return none
  let some holder ← self.lookup holderId | return none
  let innerCells ← self.ownCells (WorkToken.taskIds inner?)
  let innerIds := innerCells.map (·.id)
  if innerIds.isEmpty then return none
  let inputIds : Std.HashSet Nat := holder.inputs.foldl (·.insert ·.id) {}
  let fresh := innerCells.filter fun c => !inputIds.contains c.id
  let links := fresh.map fun c => (c.id, c.record)
  let published := Task.pure (some (.combine (innerIds.map .task)))
  profAtomically 10 self.state do
    let (_, made) ← self.takeHolds holder fresh links
    holder.inner.set published
    let cycle? ← if (← self.liveJoins.get) != 0 then self.searchFresh made else pure none
    if cycle?.isSome then
      profBump 53
      -- A rejected inner job is never awaited; undo its hold and inner publication atomically.
      holder.inner.set (.pure none)
      profBump 49 fresh.length
      onTable (ReservationTable.unlinkM holder.id (fresh.map (·.id)))
      for c in fresh do
        c.holders.modify fun ids => ids.filter (· != holder.id)
      self.suspendDeadLocked (← self.deadLoop false {} {} #[] fresh)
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

/-- A fetch edge from this context to `key`, recorded under the lock. -/
@[inline] public def keyEdge (self : StoreReservations) (key : BuildKey) : StoreEdge :=
  .key key self.scope settledMark

/-- Checks `source`'s new edge and ends its pending mark; callers hold the table's lock. -/
def checkEdge (self : StoreReservations) (source : StoreWork) (edge : StoreEdge) :
    Std.AtomicT StoreReservationState BaseIO (Option (List BuildKey)) := do
  let s ← get
  let cycle? ← self.install (← onTable (ReservationTable.checkFetchM
    (fun r => self.readEdges s r (fetchCheck := some edge.mark))
    (fun r => claimEnded s r) (fun r => jobEnded s r) (fun snap => snapEnded snap) snapId snapTokens
    (fun j => joinLife s j) (fun id => self.token id) source.id edge.target))
  -- The request gets the error and no longer waits, so its edge stops counting in this step.
  if cycle?.isSome then
    profBump 43
    source.dropEdge edge
  else edge.mark.set 0
  return cycle?

/--
Adds a fetch edge from `source` and checks it. The edge is added without the lock and born pending, and
the counter is read after the cons; a join raises the counter before its search, so the join's search or
the edge's own check sees a closing edge. A fetch check skips other fetches' pending edges, since one that
a join's search missed can close a cycle whose check has not run yet.
-/
public def recordEdge (self : StoreReservations) (source : StoreWork) (edge : IO.Ref UInt8 → StoreEdge) :
    BaseIO (Option (List BuildKey)) := do
  profBump 32
  profBump 37
  profBump 42
  let edge := edge (← IO.mkRef (1 : UInt8))
  source.edges.modify (edge :: ·)
  -- Both accesses are exchanges, so this one read stays ordered after the cons; a weaker read could let
  -- a join's scan and this read both miss the edge.
  if (← self.liveJoins.get) == 0 then
    if (← edge.mark.modifyGet fun m => (m, if m == 1 then 0 else m)) == 1 then
      profBump 39
      return none
    profBump 40
  else
    profBump 38
  profBump 33
  profAtomically 11 self.state (self.checkEdge source edge)

/-- Prints the profile's totals and the table's sizes at the end of a build. -/
public def profReport (self : StoreReservations) : BaseIO Unit := do
  if !profOn then return
  self.state.atomically do profLine "final" (← get) (← self.liveJoins.get)

end StoreReservations
end Lake
