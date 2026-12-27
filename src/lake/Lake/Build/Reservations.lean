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
counter of live joins. While no join counts, a record's end and a task's holds pass a gate instead
of the mutex and queue the table's part of their change, and a published job queues its tasks; the
next section that closes the gate applies the queue before its own transition.
-/

namespace Lake

/-!
With `LAKE_STORE_COUNTERS` set to a file, the store counts its paths and `Lake.cli` appends one JSON line
of the counts to that file when it returns. Each count is its own cell, raised by one take-and-put of the
cell (`IO.Ref.modify`), so no count takes a lock or changes what the store decides.
-/
namespace StoreCounts

public builtin_initialize path? : Option String ← IO.getEnv "LAKE_STORE_COUNTERS"
public builtin_initialize start : Nat ← IO.monoNanosNow

@[inline] public def on : Bool := path?.isSome

public def fetchHitFast : Nat := 0
public def fetchHitLocked : Nat := 1
public def fetchReserved : Nat := 2
public def fetchJoined : Nat := 3
public def fetchJoinCycle : Nat := 4
public def snapshotHit : Nat := 5
public def snapshotMiss : Nat := 6
public def joinRoot : Nat := 7
public def joinCounted : Nat := 8
public def joinUncounted : Nat := 9
public def edgeZeroKey : Nat := 10
public def edgeZeroSnapshot : Nat := 11
public def edgePositiveKey : Nat := 12
public def edgePositiveSnapshot : Nat := 13
public def edgeFastExit : Nat := 14
public def edgeSkippedPendingCheck : Nat := 15
public def fetchCheck : Nat := 16
public def readEdgesFetchCheck : Nat := 17
public def pendingSkipped : Nat := 18
public def joinSearch : Nat := 19
public def readEdgesJoinSearch : Nat := 20
public def searchJoinsPublish : Nat := 21
public def searchJoinsHold : Nat := 22
public def searchJoinsInner : Nat := 23
public def readEdgesSearchJoins : Nat := 24
public def withTokenCalls : Nat := 25
public def holds : Nat := 26
public def leaseCalls : Nat := 27
public def newSnapCalls : Nat := 28
public def registryLookups : Nat := 29
public def registryRegisters : Nat := 30
public def liveJoinsRaised : Nat := 31
public def liveJoinsMax : Nat := 32
/--
`moveLinksCalls`: calls of `moveLinks`, which runs in a section of its own after a gate hold, or
inside a locked hold's section; `moveLinksMoved`: those that moved a kept link. `rejectHoldCalls`:
rejected holds and inner jobs. A join's `joinRecord` calls are `joinSearch`, in the reserve section.
-/
public def moveLinksCalls : Nat := 33
public def moveLinksMoved : Nat := 34
public def rejectHoldCalls : Nat := 35
/--
`holds`: the holds of a task or of an inner job that took a task, through the gate or under the lock;
`holdLinks`: their links, queued or put in the table; `holderRows`: the rows that they added to the held cells'
`holders`. `snapListed`: the rows that snapshot edges added to a cell's list of them. `tasksSpawned`: the
finish maps of published jobs, the only tasks that the store itself starts.
-/
public def holdLinks : Nat := 36
public def holderRows : Nat := 37
public def snapListed : Nat := 38
public def tasksSpawned : Nat := 39

public def names : Array String := #[
  "fetchHitFast", "fetchHitLocked", "fetchReserved", "fetchJoined", "fetchJoinCycle", "snapshotHit",
  "snapshotMiss", "joinRoot", "joinCounted", "joinUncounted", "edgeZeroKey", "edgeZeroSnapshot",
  "edgePositiveKey", "edgePositiveSnapshot", "edgeFastExit", "edgeSkippedPendingCheck", "fetchCheck",
  "readEdgesFetchCheck", "pendingSkipped", "joinSearch", "readEdgesJoinSearch", "searchJoinsPublish",
  "searchJoinsHold", "searchJoinsInner", "readEdgesSearchJoins", "withTokenCalls", "holds",
  "leaseCalls", "newSnapCalls", "registryLookups", "registryRegisters", "liveJoinsRaised", "liveJoinsMax",
  "moveLinksCalls", "moveLinksMoved", "rejectHoldCalls", "holdLinks", "holderRows", "snapListed",
  "tasksSpawned"]

public def lockReserve : Nat := 0
public def lockEndJoin : Nat := 1
public def lockFail : Nat := 2
public def lockCounts : Nat := 3
public def lockSettleEnter : Nat := 4
public def lockSettleLeave : Nat := 5
public def lockSettleJobFinished : Nat := 6
public def lockSettleLeavePublished : Nat := 7
public def lockPublish : Nat := 8
public def lockWithToken : Nat := 9
public def lockReleaseCell : Nat := 10
public def lockResolveInner : Nat := 11
public def lockRecordEdge : Nat := 12
public def lockMoveLinks : Nat := 13

public def lockNames : Array String := #[
  "reserve", "endJoin", "fail", "counts", "settleEnter", "settleLeave", "settleJobFinished",
  "settleLeavePublished", "publish", "withToken", "releaseCell", "resolveInner", "recordEdge",
  "moveLinks"]

/-- The sites that try the gate: the settles of the three leaves, a task's holds, an inner job's hold. -/
public def siteSettleLeave : Nat := 0
public def siteSettleJobFinished : Nat := 1
public def siteSettleLeavePublished : Nat := 2
public def siteWithToken : Nat := 3
public def siteResolveInner : Nat := 4

public def siteNames : Array String := #[
  "settleLeave", "settleJobFinished", "settleLeavePublished", "withToken", "resolveInner"]

/-- Why a section closed the gate: a join, the counts read, an entrant's revival, a refused settle,
hold or inner job, a hold or inner job whose held task reaches a join, a marked task's release, or a
gate hold's links moving into its holder's later life. -/
public def closeJoin : Nat := 0
public def closeCounts : Nat := 1
public def closeRevival : Nat := 2
public def closeRefusedSettle : Nat := 3
public def closeRefusedHold : Nat := 4
public def closeMarkedHold : Nat := 5
public def closeRefusedInner : Nat := 6
public def closeMarkedInner : Nat := 7
public def closeMarkedRelease : Nat := 8
public def closeMoveLinks : Nat := 9

public def closeNames : Array String := #[
  "join", "counts", "revival", "refusedSettle", "refusedHold", "markedHold", "refusedInner",
  "markedInner", "markedRelease", "moveLinks"]

/--
`refuseAtZero`: refusals that read the counter at zero. `closeFromOpen`: closes that found the gate
open. `closeRunMax`: the most closes in a row with no admission between them. `revivals`: the
settles that revived a record, an entrant's or one nested in a hold.
-/
public def gateRefuseAtZero : Nat := 0
public def gateCloseFromOpen : Nat := 1
public def gateCloseRunMax : Nat := 2
public def logPushFinish : Nat := 3
public def logPushHold : Nat := 4
public def logApplies : Nat := 5
public def logEntriesApplied : Nat := 6
public def logApplyMaxEntries : Nat := 7
public def logApplyNs : Nat := 8
public def logApplyMaxNs : Nat := 9
public def settleRevivals : Nat := 10
/-- The published jobs whose tasks were queued. -/
public def logPushJob : Nat := 11

public def gateNames : Array String := #[
  "gate.refuseAtZero", "gate.closeFromOpen", "gate.closeRunMax", "log.pushFinish", "log.pushHold",
  "log.applies", "log.entriesApplied", "log.applyMaxEntries", "log.applyNs", "log.applyMaxNs",
  "settle.revivals", "log.pushJob"]

/--
The shared refs whose updates are timed: the gate word, the log, and the process-wide hold epoch.
Each has four counts: its updates, their summed ns, the slow ones, and the longest ns. A take or a
put spins and then yields while another thread holds the ref's value, so an update that took at
least `slowNs` either waited for the ref's slot or lost its processor.
-/
public def refGate : Nat := 0
public def refLog : Nat := 1
public def refEpoch : Nat := 2

public def refNames : Array String := #["gateRef", "logRef", "epochRef"]

public def slowNs : Nat := 1000

public builtin_initialize cells : Array (IO.Ref Nat) ← names.mapM fun _ => IO.mkRef 0
public builtin_initialize lockCells : Array (IO.Ref Nat) ← lockNames.mapM fun _ => IO.mkRef 0
public builtin_initialize lockWaitNsCells : Array (IO.Ref Nat) ← lockNames.mapM fun _ => IO.mkRef 0
public builtin_initialize lockHoldNsCells : Array (IO.Ref Nat) ← lockNames.mapM fun _ => IO.mkRef 0
public builtin_initialize lockHoldMaxNsCells : Array (IO.Ref Nat) ← lockNames.mapM fun _ => IO.mkRef 0
public builtin_initialize admitCells : Array (IO.Ref Nat) ← siteNames.mapM fun _ => IO.mkRef 0
public builtin_initialize refuseCells : Array (IO.Ref Nat) ← siteNames.mapM fun _ => IO.mkRef 0
public builtin_initialize markedCells : Array (IO.Ref Nat) ← siteNames.mapM fun _ => IO.mkRef 0
public builtin_initialize closeCells : Array (IO.Ref Nat) ← closeNames.mapM fun _ => IO.mkRef 0
public builtin_initialize closeWaitNsCells : Array (IO.Ref Nat) ← closeNames.mapM fun _ => IO.mkRef 0
public builtin_initialize closeWaitMaxNsCells : Array (IO.Ref Nat) ← closeNames.mapM fun _ => IO.mkRef 0
public builtin_initialize gateCells : Array (IO.Ref Nat) ← gateNames.mapM fun _ => IO.mkRef 0
/-- Four cells per timed ref, in the order of `refNames`: updates, ns, slow updates, longest ns. -/
public builtin_initialize refCells : Array (IO.Ref Nat) ←
  (Array.range (4 * refNames.size)).mapM fun _ => IO.mkRef 0
/-- The admissions that the last close saw, and the closes since one saw a new admission. -/
public builtin_initialize lastCloseAdmits : IO.Ref Nat ← IO.mkRef 0
public builtin_initialize closeRun : IO.Ref Nat ← IO.mkRef 0

@[inline] public def bumpIn (cs : Array (IO.Ref Nat)) (i : Nat) (n : Nat := 1) : BaseIO Unit := do
  if on then if let some c := cs[i]? then c.modify (· + n)

@[inline] public def raiseIn (cs : Array (IO.Ref Nat)) (i : Nat) (v : Nat) : BaseIO Unit := do
  if on then if let some c := cs[i]? then c.modify (max · v)

@[inline] public def bump (i : Nat) (n : Nat := 1) : BaseIO Unit :=
  bumpIn cells i n

@[inline] public def raiseTo (i : Nat) (v : Nat) : BaseIO Unit :=
  raiseIn cells i v

/-- `act`, an update of the timed ref `ref`; with the counts on, also its count, time and slowness. -/
@[inline] public def timed (ref : Nat) (act : BaseIO α) : BaseIO α := do
  if !on then return ← act
  let t0 ← IO.monoNanosNow
  let a ← act
  let ns := (← IO.monoNanosNow) - t0
  bumpIn refCells (4 * ref)
  bumpIn refCells (4 * ref + 1) ns
  if ns ≥ slowNs then bumpIn refCells (4 * ref + 2)
  raiseIn refCells (4 * ref + 3) ns
  return a

/--
A close that `cause` made, which waited `wait` ns for the gate to drain; callers hold the table's
lock, so the run of closes changes in one section at a time.
-/
public def noteClose (cause wait : Nat) (wasOpen : Bool) : BaseIO Unit := do
  if !on then return
  bumpIn closeCells cause
  bumpIn closeWaitNsCells cause wait
  raiseIn closeWaitMaxNsCells cause wait
  if wasOpen then bumpIn gateCells gateCloseFromOpen
  let admits ← admitCells.foldlM (fun n c => do return n + (← c.get)) 0
  let last ← lastCloseAdmits.swap admits
  let prev ← closeRun.get
  let run := if admits == last then prev + 1 else 1
  closeRun.set run
  raiseIn gateCells gateCloseRunMax run

/-- A hold that took `held`, with its `links`. -/
public def noteHold (links : List α) (held : List β) : BaseIO Unit := do
  if !on then return
  bump holds
  bump holdLinks links.length
  bump holderRows held.length

/-- `mutex.atomically k`; with the counts on, also the acquisition at `site`, its wait and its hold. -/
@[inline] public def atomically (mutex : Std.Mutex σ) (site : Nat) (k : Std.AtomicT σ BaseIO α) :
    BaseIO α := do
  if !on then return ← mutex.atomically k
  let t0 ← IO.monoNanosNow
  let (a, wait, hold) ← mutex.atomically do
    let t1 ← IO.monoNanosNow
    let a ← k
    return (a, t1 - t0, (← IO.monoNanosNow) - t1)
  bumpIn lockCells site
  bumpIn lockWaitNsCells site wait
  bumpIn lockHoldNsCells site hold
  raiseIn lockHoldMaxNsCells site hold
  return a

def sum (cs : Array (IO.Ref Nat)) : BaseIO Nat :=
  cs.foldlM (fun n c => do return n + (← c.get)) 0

public def write (args : List String) : BaseIO Unit := do
  let some path := path? | return
  let ms := ((← IO.monoNanosNow) - start) / 1000000
  let run := match ← IO.getEnv "FIXEDCOST_RUN_ID" with
    | some id => id.quote
    | none => "null"
  let mut counts : Array String := #[]
  for name in names, c in cells do
    counts := counts.push s!"{name.quote}:{← c.get}"
  for name in lockNames, c in lockCells do
    counts := counts.push s!"{("lock." ++ name).quote}:{← c.get}"
  for name in lockNames, wait in lockWaitNsCells, hold in lockHoldNsCells, holdMax in lockHoldMaxNsCells do
    counts := counts.push s!"{("lockWaitNs." ++ name).quote}:{← wait.get}"
    counts := counts.push s!"{("lockHoldNs." ++ name).quote}:{← hold.get}"
    counts := counts.push s!"{("lockHoldMaxNs." ++ name).quote}:{← holdMax.get}"
  counts := counts.push s!"\"lockWaitNs\":{← sum lockWaitNsCells}"
  counts := counts.push s!"\"lockHoldNs\":{← sum lockHoldNsCells}"
  for (name, c) in [
      ("table.tokenEntries", ReservationTable.Counts.tokenEntries),
      ("table.tokenEntryNs", ReservationTable.Counts.tokenEntryNs),
      ("table.tokenGrowths", ReservationTable.Counts.tokenGrowths),
      ("table.tokenGrowthNs", ReservationTable.Counts.tokenGrowthNs),
      ("table.holderSets", ReservationTable.Counts.holderSets),
      ("table.linkSets", ReservationTable.Counts.linkSets),
      ("table.jobRecordSets", ReservationTable.Counts.jobRecordSets)] do
    counts := counts.push s!"{name.quote}:{← c.get}"
  for name in siteNames, admit in admitCells, refuse in refuseCells, marked in markedCells do
    counts := counts.push s!"{("gate.admit." ++ name).quote}:{← admit.get}"
    counts := counts.push s!"{("gate.refuse." ++ name).quote}:{← refuse.get}"
    counts := counts.push s!"{("gate.marked." ++ name).quote}:{← marked.get}"
  for name in closeNames, n in closeCells, ns in closeWaitNsCells, maxNs in closeWaitMaxNsCells do
    counts := counts.push s!"{("close." ++ name).quote}:{← n.get}"
    counts := counts.push s!"{("closeWaitNs." ++ name).quote}:{← ns.get}"
    counts := counts.push s!"{("closeWaitMaxNs." ++ name).quote}:{← maxNs.get}"
  for name in gateNames, c in gateCells do
    counts := counts.push s!"{name.quote}:{← c.get}"
  for i in [0:refNames.size] do
    let name := refNames[i]?.getD ""
    for (part, k) in [("ops", 0), ("ns", 1), ("slow", 2), ("maxNs", 3)] do
      if let some c := refCells[4 * i + k]? then
        counts := counts.push s!"{(name ++ "." ++ part).quote}:{← c.get}"
  let args := ",".intercalate (args.map (·.quote))
  let line := s!"\{\"pid\":{← IO.Process.getPID},\"run\":{run},\"args\":[{args}],\"ms\":{ms}," ++
    s!"\"counts\":\{{",".intercalate counts.toList}}}"
  let r ← (do
    let h ← IO.FS.Handle.mk path .append
    h.putStrLn line
    h.flush : IO Unit).toBaseIO
  if let .error e := r then
    discard <| (IO.eprintln s!"LAKE_STORE_COUNTERS: cannot append to {path}: {e}").toBaseIO

end StoreCounts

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
  /--
  The snapshot edges that name this cell, newest first, by the snapshot's id and the edge's record and scope token, so
  that the list keeps no job alive. It grows by one entry per snapshot hit of this build that names the cell, and the
  cell lives no longer than this build's registry.
  -/
  snaps : IO.Ref (List ReservationTable.SnapRef)

/-- The number of shards of the token registry, so that constructors that run at once seldom wait. -/
def registryShards : Nat := 64

/--
This build's `.task` cells by id, `base` being the first id after the build began: `storeIds` runs on
across the builds of one process, so an earlier build's id misses here and no array grows with them.
A shard's array is shared between threads, so an insert copies it instead of updating it in place; an
`IdMap` push copies a short tail, and shards keep constructors that register at once from waiting on
one mutex.
-/
public structure TaskRegistry where
  base : Nat := 0
  shards : Array (Std.Mutex (ReservationTable.IdMap TaskCell)) := #[]

/-- The shard of `id` and its slot there. -/
def TaskRegistry.slot? (registry : TaskRegistry) (id : Nat) :
    Option (Std.Mutex (ReservationTable.IdMap TaskCell) × Nat) :=
  if id < registry.base then none
  else
    let i := id - registry.base
    registry.shards[i % registryShards]?.map (·, i / registryShards)

def TaskRegistry.lookup (registry : TaskRegistry) (id : Nat) : BaseIO (Option TaskCell) := do
  let some (shard, i) := registry.slot? id | return none
  StoreCounts.bump StoreCounts.registryLookups
  shard.atomically (return (← get)[i]?)

/--
The epoch of holds. Only a new hold link can make a finished cell count again, since `done` is never
cleared, so a cell found not counting stays so until a hold adds a link and raises the epoch.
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
    let some c ← TaskRegistry.lookup registry id
      | return ← TaskRegistry.countsLoop registry epoch (seen.insert id) walked rest
    if (← c.deadIn.get) == epoch then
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
  if (← c.deadIn.get) == epoch then return (false, dead.insert c.id)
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
    holders := ← IO.mkRef [], reachesJoin := ← IO.mkRef false, deadIn := ← IO.mkRef 0, snaps := ← IO.mkRef []}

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
A build key with its hash, the table's key: the table's maps hash at each lookup, so a key hashed
before the lock lets reserve and publish hash nothing while they hold it.
-/
public structure StoreKey where
  key : BuildKey
  hash : UInt64

public instance : Hashable StoreKey := ⟨StoreKey.hash⟩

public instance : BEq StoreKey := ⟨fun a b => a.hash == b.hash && a.key == b.key⟩

@[inline] public def StoreKey.of (key : BuildKey) : StoreKey := ⟨key, Hashable.hash key⟩

/--
A fetch edge, with the scope of the work that consed it and its mark: 0 once fetch checks count it,
1 while it is pending, 2 once a fetch check skipped it while pending. An edge added without the lock is
born pending, until the counter read after its cons finds no join or its own check ends.
-/
public inductive StoreEdge where
  | key (key : BuildKey) (scope : StoreScope) (mark : IO.Ref UInt8)
  | snapshot (snap : StoreSnap) (scope : StoreScope) (mark : IO.Ref UInt8)

def StoreEdge.target : StoreEdge → ReservationTable.Target StoreKey StoreSnap
  | .key k _ _ => .key (.of k)
  | .snapshot snap _ _ => .snapshot snap

def StoreEdge.mark : StoreEdge → IO.Ref UInt8
  | .key _ _ m | .snapshot _ _ m => m

/-- The edge as the table keeps it after its life ends, when a task's work consed it. -/
def StoreEdge.kept? : StoreEdge → Option (Nat × ReservationTable.Target StoreKey StoreSnap)
  | .key k (.task c) _ => some (c.id, .key (.of k))
  | .snapshot snap (.task c) _ => some (c.id, .snapshot snap)
  | _ => none

def sameKept (a b : Nat × ReservationTable.Target StoreKey StoreSnap) : Bool :=
  a.1 == b.1 && match a.2, b.2 with
    | .key k, .key k' => k == k'
    | .snapshot s, .snapshot s' => s.id == s'.id
    | _, _ => false

/--
An attempt's record. Its live count holds one share for the creation, one for each task that Lake's
job constructors start in its work, and one for each `toFn` lease; the created job's life is apart.
-/
public structure StoreWork where
  id : ReservationTable.RecId
  key : BuildKey
  /--
  The promise that the creation resolves when it ends, which every request that joins the record waits
  on. The first such request makes it, and the creation takes it in the section that publishes the job
  or records the failure, both under the table's lock; it is made only for a join, since each resolve
  takes the task manager's lock and most creations have no joiner.
  -/
  promise? : IO.Ref (Option (IO.Promise (StoreCreationOutcome key)))
  edges : IO.Ref (List StoreEdge)
  /--
  The `kept?` of `edges`' rows, newest first, so that a life's end takes them without walking every
  edge.
  -/
  keptEdges : IO.Ref (List (Nat × ReservationTable.Target StoreKey StoreSnap))
  job? : IO.Ref (Option OpaqueJob)
  /--
  The record's shares and lives, in one word that steps outside the lock change by one atomic update
  each, so that a step decides on its own update's result (`StoreWork.bLive` and its siblings). The
  lives ended so far count above the shares, so a later revival is a life of its own.
  -/
  state : IO.Ref Nat
  /-- Cleared under the table's lock when the creation returns or fails. -/
  creating : IO.Ref Bool

namespace StoreWork

/-- The record is in a life; changed under the table's lock, or by a settle admitted through the gate. -/
def bLive : Nat := 1
/-- An entrant may proceed without the lock: the life it joins is on and stays on while it holds a share. -/
def bJoinable : Nat := 2
/-- The job is published; set under the table's lock with `job?`. -/
def bPublished : Nat := 4
/-- The job's finish map ran. -/
def bDone : Nat := 8
/-- One share; the shares fill the bits above the flags, below `lifeUnit`. -/
def shareUnit : Nat := 16
/--
One ended life; the lives fill the bits above the shares, so the claim of a life's end raises the
count in the same update. No record holds `lifeUnit / shareUnit` shares at once.
-/
def lifeUnit : Nat := 2 ^ 40

/-- The shares in the word `w`. -/
public def sharesOf (w : Nat) : Nat := w % lifeUnit / shareUnit

def has (w b : Nat) : Bool := w &&& b != 0

def clear (w b : Nat) : Nat := if has w b then w - b else w

/-- No share is left, the life is on, and no published job is still waiting for its finish map. -/
def retireDue (w : Nat) : Bool :=
  sharesOf w == 0 && has w bLive && !(has w bPublished && !has w bDone)

/-- The new record holds its creation's share. -/
public def new (id : ReservationTable.RecId) (key : BuildKey) : BaseIO StoreWork := do
  return {
    id, key, promise? := ← IO.mkRef none, edges := ← IO.mkRef [], keptEdges := ← IO.mkRef [],
    job? := ← IO.mkRef none, state := ← IO.mkRef (shareUnit + bLive + bJoinable),
    creating := ← IO.mkRef true}

/-- The lives of the record that have ended, which numbers its present or next life. -/
public def life (work : StoreWork) : BaseIO Nat :=
  return (← work.state.get) / lifeUnit

/-- The creation's promise as a creation of `key`, made now if none was; callers hold the table's lock. -/
public def joinPromise? (work : StoreWork) (key : BuildKey) :
    BaseIO (Option (IO.Promise (StoreCreationOutcome key))) := do
  if h : work.key = key then
    let promise ← match ← work.promise?.get with
      | some promise => pure promise
      | none => do
        let promise ← IO.Promise.new
        work.promise?.set (some promise)
        pure promise
    return some (cast (congrArg (fun k => IO.Promise (StoreCreationOutcome k)) h) promise)
  else return none

/--
Takes the creation's promise as a creation of `key`, if a request that joined made it; callers hold
the table's lock in the section that ends the key's reservation, after which a request finds the job
stored or, after a failure, reserves a record of its own, and never joins this one.
-/
public def takePromise? (work : StoreWork) (key : BuildKey) :
    BaseIO (Option (IO.Promise (StoreCreationOutcome key))) := do
  if h : work.key = key then
    return (← work.promise?.swap none).map (cast (congrArg (fun k => IO.Promise (StoreCreationOutcome k)) h))
  else return none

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
Whether work of the record's present life runs, by its word `w`: its creation until it leaves, its
job, and each task or lease that entered that life and still holds its share. While the record is not
joinable, every share is an entrant's that waits for `settle` and belongs to no life yet.
-/
def presentWorkRunsIn (work : StoreWork) (w : Nat) : BaseIO Bool := do
  if !has w bLive then return false
  if sharesOf w > 0 && has w bJoinable then return true
  work.creationLive

def presentWorkRuns (work : StoreWork) : BaseIO Bool := do
  work.presentWorkRunsIn (← work.state.get)

/--
The life that a hold by a task of this record makes its links count with: the present life while its
work runs, else `none`, and the hold keeps its links (`holdM`'s `keep`) until its holder's entry
moves them. One read of the word gives both the life and whether it is on.
-/
def holdLife? (work : StoreWork) : BaseIO (Option Nat) := do
  let w ← work.state.get
  return if ← work.presentWorkRunsIn w then some (w / lifeUnit) else none

/--
Takes a share; true when the entrant may proceed at once. A share taken from none leaves the record
not joinable until `settle` has revived it.
-/
def enterUpdate (work : StoreWork) : BaseIO Bool :=
  work.state.modifyGet fun w =>
    let w := (if sharesOf w == 0 then clear w bJoinable else w) + shareUnit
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

/--
Claims the end of the record's life when `due` holds of its word, and counts that life as ended;
callers hold the table's lock or are admitted through the gate.
-/
def claimEnd (work : StoreWork) (due : Nat → Bool) : BaseIO Bool :=
  work.state.modifyGet fun w =>
    if due w then (true, clear (clear w bLive) bJoinable + lifeUnit) else (false, w)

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

/-- A change to the table that waits in the log until a section closes the gate and applies it. -/
public inductive StorePending where
  /--
  The tasks of the job that a record published, which only a check of a join that counts reads. It precedes the
  record's `finish`, since the creation holds its share until it has published.
  -/
  | job (id : ReservationTable.RecId) (tokens : List Nat)
  /-- A record's life ended: its finish, and its edges that carry a task token, for later holds. -/
  | finish (id : ReservationTable.RecId) (kept : List (Nat × ReservationTable.Target StoreKey StoreSnap))
  /--
  The links of the task `holder`, of the record `record`, to the held tasks and their records; `keep`
  when the record's present work had ended at the hold (`holdM`).
  -/
  | hold (holder : Nat) (record : ReservationTable.RecId) (links : List (Nat × ReservationTable.RecId))
      (keep : Bool)

/--
The reservation table and the records of this build change together under the mutex. The table keeps
each key, record and token in cells, and a record's runtime state is its `StoreWork`, which the
record's cells hold, so that an update under the mutex sets cells, not a map.
-/
public structure StoreReservationState where
  /--
  Every record of this build from its reservation on, with its work; `StoreWork.inLife` says which are in
  a life.
  -/
  table : ReservationTable.CellTable StoreKey StoreSnap StoreWork
  joinScopes : Std.TreeMap ReservationTable.JoinId JoinScope := {}
  /-- `StoreReservations.registry`, for the readers that get only this state. -/
  registry : TaskRegistry := {}
  /--
  Set by a close, and by a debit that brings the counter to zero: the section's end then opens the
  gate if no join counts.
  -/
  reopenDue : Bool := false

/-- The record `id` if it is in a life now. -/
public def StoreReservationState.inLife? (s : StoreReservationState) (id : ReservationTable.RecId) :
    BaseIO (Option StoreWork) := do
  let some work ← s.table.work? id | return none
  return if StoreWork.has (← work.state.get) StoreWork.bLive then some work else none

/--
The table is shared by a build's tasks. A creation runs with its own record as `work?`, so the jobs
it starts and the fetches they make carry that record in the context they capture.
-/
public structure StoreReservations where
  state : Std.Mutex StoreReservationState
  /-- At least the joins that count, so a fetch that reads zero needs no check. -/
  liveJoins : IO.Ref Nat
  /--
  Twice the number of operations admitted through the gate, plus one while it is closed. A record's
  end, a hold and an inner job's hold pass without the table's lock only while it is open, and a
  section whose transition they could change closes it first and waits until none is admitted.
  -/
  gate : IO.Ref Nat
  /--
  The table changes that admitted operations and publishes owe, newest first, until a section that closes applies
  them.
  -/
  log : IO.Ref (List StorePending)
  /-- This build's `.task` cells by id; foreign ids from earlier builds miss here. -/
  registry : TaskRegistry
  work? : Option StoreWork := none
  scope : StoreScope := .creation

/-- Kept jobs of an earlier build in the same process can meet this build's tokens. -/
builtin_initialize storeIds : IO.Ref Nat ← IO.mkRef 0

def nextId : BaseIO Nat :=
  storeIds.modifyGet fun n => (n, n + 1)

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
      if let some kept := edge.kept? then work.keptEdges.modify (·.eraseP (sameKept kept))
      return
    i := i + 1

/-- Adds `edge` to the record's edges. The record holds a share, so its life cannot end between the two. -/
public def StoreWork.addEdge (work : StoreWork) (edge : StoreEdge) : BaseIO Unit := do
  work.edges.modify (edge :: ·)
  if let some kept := edge.kept? then work.keptEdges.modify (kept :: ·)

namespace StoreReservations

public def new : BaseIO StoreReservations := do
  let registry : TaskRegistry := {
    base := ← storeIds.get
    shards := ← (Array.range registryShards).mapM fun _ => Std.Mutex.new {}}
  let state ← Std.Mutex.new ({table := ← ReservationTable.CellTable.empty, registry} : StoreReservationState)
  return {state, liveJoins := ← IO.mkRef 0, registry, gate := ← IO.mkRef 0, log := ← IO.mkRef []}

def register (self : StoreReservations) (id : Nat) (cell : TaskCell) : BaseIO Unit := do
  let some (shard, i) := self.registry.slot? id | return
  StoreCounts.bump StoreCounts.registryRegisters
  shard.atomically (modify (·.insert i cell))

/-- The slots of this build's registry, for tests: every id since its base, registered here or not. -/
public def registrySlots (self : StoreReservations) : BaseIO Nat :=
  self.registry.shards.foldlM (init := 0) fun n shard => return n + (← shard.atomically get).slots.size

def lookup (self : StoreReservations) (id : Nat) : BaseIO (Option TaskCell) :=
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
  let some c ← self.lookup id | return none
  return some {
    record := c.record, live := ← c.live self.registry, inputs := c.inputs.map (·.id),
    inner := ← c.innerIds, snapshots := ← c.snaps.get}

/-- `StoreScope.live`'s `own` for `work`, which reads its job's `tokenClosure` at the first call only. -/
def ownReader (self : StoreReservations) (work : StoreWork) : BaseIO (BaseIO (Std.HashSet Nat)) := do
  let ownRef ← IO.mkRef (none : Option (Std.HashSet Nat))
  return do
    if let some ids := (← ownRef.get) then return ids
    let ids ← match (← work.job?.get) with
      | some job => do
        let tokens ← self.tokenClosure job.token?
        pure (tokens.foldl (fun ids t => ids.insert t.id) {})
      | none => pure {}
    ownRef.set (some ids)
    return ids

/--
A reader for the table's cycle search; its callers hold the mutex. It omits edges that ended; for a
fetch check, which passes the mark of the edge it checks, other fetches' pending edges; and with
`settledOnly`, every pending edge.
-/
public def readEdges (self : StoreReservations) (s : StoreReservationState)
    (id : ReservationTable.RecId) (fetchCheck : Option (IO.Ref UInt8) := none) (settledOnly := false) :
    BaseIO (List (ReservationTable.Target StoreKey StoreSnap × Option Nat)) := do
  let some work ← s.inLife? id | return []
  let own ← self.ownReader work
  (← work.edges.get).filterMapM fun edge => do
    -- The flag makes the owner run the edge's own check, after this one, so that check sees what this
    -- one adds. The update is atomic because the owner settles the mark without the lock.
    if let some checked := fetchCheck then
      unless (← edge.mark.ptrEq settledMark) || (← edge.mark.ptrEq checked) do
        let m ← edge.mark.modifyGet fun m => (m, if m == 1 then 2 else m)
        if m == 1 then StoreCounts.bump StoreCounts.pendingSkipped
        if m != 0 then return none
    if settledOnly then
      if (← edge.mark.get) != 0 then return none
    let scope := match edge with | .key _ scope _ | .snapshot _ scope _ => scope
    if ← scope.live work own self.registry then return some (edge.target, scope.tokenId?) else return none

open StoreWork in
/--
The `ended` reader of the table's checks, which call it right before they retire a record: it claims
the end of the record's life, so a check retires only by its own update. Callers hold the mutex.
-/
public def claimEnded (s : StoreReservationState) (id : ReservationTable.RecId) : BaseIO Bool := do
  let some work ← s.table.work? id | return true
  -- A task only goes from running to finished, so this read stays true once it is.
  let taskFinished ← match ← work.job?.get with
    | some job => IO.hasFinished job.task
    | none => pure true
  work.claimEnd fun w =>
    sharesOf w == 0 && has w bLive && !(has w bPublished && !has w bDone && !taskFinished)

/--
A reader for the table's cycle search, which counts a record only while work of its present life
runs: whether that work ended, its tasks' and leases' included (`presentWorkRuns`).
-/
public def jobEnded (s : StoreReservationState) (id : ReservationTable.RecId) : BaseIO Bool := do
  let some work ← s.table.work? id | return true
  return !(← work.presentWorkRuns)

public def snapEnded (snap : StoreSnap) : BaseIO Bool :=
  IO.hasFinished snap.task

public def snapId (snap : StoreSnap) : Nat :=
  snap.id

public def snapTokens (snap : StoreSnap) : List Nat :=
  snap.tokens

/-- A reader for the table's cycle search; its callers hold the mutex. -/
public def joinLife (s : StoreReservationState) (id : ReservationTable.JoinId) :
    BaseIO ReservationTable.JoinLife := do
  match s.joinScopes[id]? with
  | none | some .root => return .live
  | some (.creation work) => return if (← work.creationLive) then .live else .ended
  | some (.task t) => return if (← t.live s.registry) then .live else .dormant
  | some (.lease t joined life) =>
    if ← t.live s.registry then return .live
    return if (← joined.life) == life then .fallback else .ended

/--
The scope of a join made from this context, accepted on the record `joined`; callers hold the table's
lock. A task scope's cell, and every cell that holds it, then reach a task-scoped join.
-/
public def joinScope (self : StoreReservations) (joined : StoreWork) : BaseIO JoinScope := do
  match self.scope, self.work? with
  | .lease t, _ => return .lease t joined (← joined.life)
  | .task t, _ =>
    self.markLoop [t]
    return .task t
  | .creation, some work => return .creation work
  | .creation, none => return .root

/-- What a snapshot hit of `job` reached in this build. -/
public def newSnap (self : StoreReservations) (job : OpaqueJob) : BaseIO StoreSnap := do
  StoreCounts.bump StoreCounts.newSnapCalls
  return {id := ← nextId, tokens := ← self.ownIds job.token?, task := job.task}

/-- The ids of the snapshot edges that name the cell `id`, newest first, for tests. -/
public def snapshotIds (self : StoreReservations) (id : Nat) : BaseIO (List Nat) := do
  let some c ← self.lookup id | return []
  return (← c.snaps.get).map (·.id)

/--
Keeps the lock-free counter in step with the table's debits, and makes the gate's reopen due when the
counter reaches zero; callers hold the table's lock.
-/
public def subtractEnded (self : StoreReservations) (n : Nat) :
    Std.AtomicT StoreReservationState BaseIO Unit := do
  if n == 0 then return
  if ← self.liveJoins.modifyGet fun c => (c - n == 0, c - n) then
    modify fun s => {s with reopenDue := true}

unsafe def sameTableUnsafe (a b : ReservationTable.CellTable StoreKey StoreSnap StoreWork) : Bool := ptrEq a b

/--
Whether `a` and `b` are one table object. The state is shared between threads, so a transition that
writes a table field returns a new object. Opaque: compiled code compares the pointers.
-/
@[implemented_by sameTableUnsafe]
opaque sameTable (a b : ReservationTable.CellTable StoreKey StoreSnap StoreWork) : Bool

/--
Puts `table`, which a transition made from `s.table`, into the state `s`; callers hold the table's lock.
A transition that only set cells returns the same table, which is not put back, since each write
copies the state.
-/
public def keepTable (s : StoreReservationState)
    (table : ReservationTable.CellTable StoreKey StoreSnap StoreWork) :
    Std.AtomicT StoreReservationState BaseIO Unit := do
  unless sameTable table s.table do set {s with table}

/-- Runs `x` on the table; callers hold the table's lock. -/
public def onTable (x : StateT (ReservationTable.CellTable StoreKey StoreSnap StoreWork) BaseIO α) :
    Std.AtomicT StoreReservationState BaseIO α := do
  let s ← get
  let (a, table) ← x.run s.table
  keepTable s table
  return a

/-- The end of a record's life takes its dormant task joins out of the counter; they stay for revival. -/
def suspendRecordJoins (self : StoreReservations) (id : ReservationTable.RecId) :
    Std.AtomicT StoreReservationState BaseIO Unit := do
  let s ← get
  if s.table.index.through ≥ s.table.nextJoin && (s.table.index.byOwner.getD id {}).isEmpty then return
  let u ← onTable (ReservationTable.suspendDormantM (fun j => joinLife s j) id)
  self.subtractEnded u.endedJoins

/-- The search for cycles through what `fresh` made count, with this build's readers, and the name it reports. -/
def searchJoins (self : StoreReservations) (s : StoreReservationState) (fresh : ReservationTable.Fresh) :
    StateT (ReservationTable.CellTable StoreKey StoreSnap StoreWork) BaseIO
      (ReservationTable.Outcome (Option (List BuildKey))) := do
  let o ← ReservationTable.checkJoinsM
    (fun r => do StoreCounts.bump StoreCounts.readEdgesSearchJoins; self.readEdges s r) (fun r => claimEnded s r)
    (fun r => jobEnded s r) (fun snap => snapEnded snap) snapId snapTokens (fun j => joinLife s j)
    (fun id => self.token id) (fresh? := some fresh)
    (settledEdges := fun r => do
      StoreCounts.bump StoreCounts.readEdgesSearchJoins
      self.readEdges s r (settledOnly := true))
  return {o with value := o.value.map (·.name.map (·.key))}

/--
Installs a transition's outcome under the lock. A search can finish records itself, so the runtime
half of each record the transition finished ends here too, once per life, since the claim of the
life's end counted it: its edges go, those that carry a token into the table's kept edges, where a
later hold of the token still reaches them.
-/
public def install (self : StoreReservations) (u : ReservationTable.Outcome α) :
    Std.AtomicT StoreReservationState BaseIO α := do
  self.subtractEnded u.endedJoins
  for id in u.finished do
    if let some work ← (← get).table.work? id then
      work.edges.set []
      let kept ← work.keptEdges.swap []
      onTable (ReservationTable.keepEdgesM id kept)
    self.suspendRecordJoins id
  return u.value

/-- Ends the record's present life, whose end the caller claimed; callers hold the table's lock. -/
def finishLife (self : StoreReservations) (work : StoreWork) :
    Std.AtomicT StoreReservationState BaseIO Unit := do
  let u ← onTable (ReservationTable.finishRecordM work.id)
  self.install {u with finished := work.id :: u.finished.erase work.id}

/--
Runs `act` as an operation admitted through the gate, or returns `none` at once when the gate is
closed. `act` only updates refs and takes no lock, so a closing section that waits for it to leave
waits on nothing that it holds itself.
-/
def admitted (self : StoreReservations) (site : Nat) (act : BaseIO α) : BaseIO (Option α) := do
  let admit ← StoreCounts.timed StoreCounts.refGate <|
    self.gate.modifyGet fun g => if g &&& 1 == 0 then (true, g + 2) else (false, g)
  unless admit do
    StoreCounts.bumpIn StoreCounts.refuseCells site
    if StoreCounts.on && (← self.liveJoins.get) == 0 then
      StoreCounts.bumpIn StoreCounts.gateCells StoreCounts.gateRefuseAtZero
    return none
  StoreCounts.bumpIn StoreCounts.admitCells site
  let a ← act
  StoreCounts.timed StoreCounts.refGate <| self.gate.modify (· - 2)
  return some a

/-- Waits until no operation is admitted; the gate is closed, so their count only falls. -/
partial def drain (self : StoreReservations) (polls : Nat := 0) : BaseIO Unit := do
  if (← self.gate.get) < 2 then return
  -- A poll takes the gate's slot, which a leaving operation needs too, so a long wait gives way.
  if polls ≥ 64 then IO.sleep 1
  self.drain (polls + 1)

/--
Applies the queued table changes in the order of their pushes: the table halves of `finishLife` and
`takeHolds`, and the published jobs' tasks. Callers hold the table's lock and have closed and drained
the gate, so the log no longer grows.
-/
def applyLog (self : StoreReservations) : Std.AtomicT StoreReservationState BaseIO Unit := do
  let entries ← StoreCounts.timed StoreCounts.refLog <| self.log.swap []
  let t0 ← IO.monoNanosNow
  for entry in entries.reverse do
    match entry with
    | .job id tokens => onTable (ReservationTable.setJobM id tokens)
    | .finish id kept =>
      let u ← onTable (ReservationTable.finishRecordM id)
      self.subtractEnded u.endedJoins
      onTable (ReservationTable.keepEdgesM id kept)
      self.suspendRecordJoins id
    | .hold holder record links keep =>
      discard <| self.install (← onTable (ReservationTable.holdM holder record links [] keep))
  unless entries.isEmpty do
    let ns := (← IO.monoNanosNow) - t0
    StoreCounts.bumpIn StoreCounts.gateCells StoreCounts.logApplies
    StoreCounts.bumpIn StoreCounts.gateCells StoreCounts.logEntriesApplied entries.length
    StoreCounts.raiseIn StoreCounts.gateCells StoreCounts.logApplyMaxEntries entries.length
    StoreCounts.bumpIn StoreCounts.gateCells StoreCounts.logApplyNs ns
    StoreCounts.raiseIn StoreCounts.gateCells StoreCounts.logApplyMaxNs ns

/--
Closes the gate, waits until no operation is admitted and applies the log, so that the section's
transition sees each admitted operation as if it had run whole under the lock before it. Callers
hold the table's lock and close before their first other step.
-/
public def close (self : StoreReservations) (cause : Nat) :
    Std.AtomicT StoreReservationState BaseIO Unit := do
  let t0 ← IO.monoNanosNow
  let g ← StoreCounts.timed StoreCounts.refGate <|
    self.gate.modifyGet fun g => (g, g ||| 1)
  self.drain
  StoreCounts.noteClose cause ((← IO.monoNanosNow) - t0) (g &&& 1 == 0)
  self.applyLog
  modify fun s => {s with reopenDue := true}

/--
Runs `x` under the table's lock. At its end the gate opens if a close or a debit made that due and
no join counts, so at every section's boundary the gate is closed exactly while the counter is above
zero.
-/
public def locked (self : StoreReservations) (site : Nat)
    (x : Std.AtomicT StoreReservationState BaseIO α) :
    BaseIO α :=
  StoreCounts.atomically self.state site do
    let a ← x
    if (← get).reopenDue then
      modify fun s => {s with reopenDue := false}
      if (← self.liveJoins.get) == 0 then
        StoreCounts.timed StoreCounts.refGate <|
          self.gate.modify fun g => g - g % 2
    return a

/-- The log's entries now, for tests. It takes no lock, so it closes nothing and applies nothing. -/
public def logLength (self : StoreReservations) : BaseIO Nat :=
  return (← self.log.get).length

open StoreWork in
/--
Does what the record's word says is owed, under the table's lock: the end of a life whose retire is
due, then the revival that an entrant who found no share waits for. A life whose creation and job
ended but whose finish map has not run yet is finished before that revival. A revival runs no check:
a later life brings back no edge of an earlier one, and each holder's links move into the revived
life in the holder's own section after its entry (`moveLinks`), the only place that can give the
holder the cycle error.
-/
def settle (self : StoreReservations) (work : StoreWork) :
    Std.AtomicT StoreReservationState BaseIO Unit := do
  if ← work.claimEnd retireDue then self.finishLife work
  let entry ← work.state.modifyGet fun w =>
    if sharesOf w > 0 && !has w bJoinable then (some (has w bLive), w) else (none, w)
  let some wasLive := entry | return
  StoreCounts.bumpIn StoreCounts.gateCells StoreCounts.settleRevivals
  if wasLive && !(← work.creationLive) then
    if ← work.claimEnd (has · bLive) then self.finishLife work
  onTable (ReservationTable.reviveM work.id)
  work.state.modify (· ||| bLive ||| bJoinable)

/-- `settle` in a section that closes the gate first, so a revival follows the previous life's finish. -/
def settleLocked (self : StoreReservations) (site cause : Nat) (work : StoreWork) : BaseIO Unit :=
  self.locked site do
    self.close cause
    self.settle work

/-- Takes the share of an entrant; callers hold the table's lock. -/
def enterLocked (self : StoreReservations) (work : StoreWork) :
    Std.AtomicT StoreReservationState BaseIO Unit := do
  unless ← work.enterUpdate do self.settle work

/-- Releases a share; callers hold the table's lock and have closed the gate. -/
def leaveLocked (self : StoreReservations) (work : StoreWork) :
    Std.AtomicT StoreReservationState BaseIO Unit := do
  if ← work.leaveUpdate false then self.settle work

public def enter (self : StoreReservations) (work : StoreWork) : BaseIO Unit := do
  unless ← work.enterUpdate do
    self.settleLocked StoreCounts.lockSettleEnter StoreCounts.closeRevival work

open StoreWork in
/--
The settle of a leave that made the retire due. Through the gate, the record's life ends in its own
words at once, and the table's finish waits in the log for the next section that closes. It revives
nothing, since an entrant that found no share settles under the lock itself.
-/
def settleFast (self : StoreReservations) (site lockSite : Nat) (work : StoreWork) : BaseIO Unit := do
  let passed ← self.admitted site do
    if ← work.claimEnd retireDue then
      work.edges.set []
      let kept ← work.keptEdges.swap []
      let entry := StorePending.finish work.id kept
      StoreCounts.timed StoreCounts.refLog <| self.log.modify (entry :: ·)
      StoreCounts.bumpIn StoreCounts.gateCells StoreCounts.logPushFinish
  if passed.isNone then self.settleLocked lockSite StoreCounts.closeRefusedSettle work

public def leave (self : StoreReservations) (work : StoreWork) : BaseIO Unit := do
  if ← work.leaveUpdate false then
    self.settleFast StoreCounts.siteSettleLeave StoreCounts.lockSettleLeave work

/-- The job's finish map. -/
public def jobFinished (self : StoreReservations) (work : StoreWork) : BaseIO Unit := do
  if ← work.doneUpdate then
    self.settleFast StoreCounts.siteSettleJobFinished StoreCounts.lockSettleJobFinished work

/--
The creation's `leave` after `publishJob` published the job `task`, then the job's finish map. A job
that has already finished has its finish map recorded in the same update as the leave.
-/
public def leavePublished (self : StoreReservations) (work : StoreWork) (task : Task α) :
    BaseIO Unit := do
  let finished ← IO.hasFinished task
  if ← work.leaveUpdate finished then
    self.settleFast StoreCounts.siteSettleLeavePublished StoreCounts.lockSettleLeavePublished work
  unless finished do
    StoreCounts.bump StoreCounts.tasksSpawned
    BaseIO.chainTask task fun _ => self.jobFinished work

/-- A last hold may end a join whose record already finished, so it leaves the counter here. -/
def suspendDeadLocked (self : StoreReservations) (dead : Array TaskCell) :
    Std.AtomicT StoreReservationState BaseIO Unit := do
  for c in dead do
    unless (← c.joins.get).isEmpty do self.suspendRecordJoins c.record

/--
Takes the holds of `holder`, a task of `work`, on the `.task` tokens `held`, recorded in the table as
links; `links` pairs each held id with its record. A held token that did not count revives with the
marked tokens below it that did not count either, and the counter rises for their task-scoped joins.
Returns what the holds changed, from which the table's check reads what they made count, and the life
that the links count with (`holdLife?`). Callers hold the table's lock.
-/
def takeHolds (self : StoreReservations) (work : StoreWork) (holder : TaskCell)
    (held : List TaskCell) (links : List (Nat × ReservationTable.RecId)) :
    Std.AtomicT StoreReservationState BaseIO (ReservationTable.Fresh × Option Nat) := do
  let mut marked : List TaskCell := []
  for c in held do
    if ← c.reachesJoin.get then marked := c :: marked
  let revived ← self.deadLoop false {} {} #[] marked
  let mut joins : List Nat := []
  for c in revived do
    joins := (← c.joins.get) ++ joins
  -- While a join counts, a revived cell's edges can close a cycle through it, joins below or not.
  let dead ← if (← self.liveJoins.get) != 0 then self.deadLoop true {} {} #[] held else pure #[]
  let records := (dead.foldl (init := (#[], ({} : Std.HashSet Nat))) fun (out, seen) c =>
    if seen.contains c.record then (out, seen) else (out.push c.record, seen.insert c.record)).1
  -- Before the holders are listed, so that a dead task's edges count here only through its record's work.
  let s ← get
  let mut liveEdges : List Nat := []
  for r in records do
    let some w ← s.inLife? r | continue
    let own ← self.ownReader w
    for c in dead do
      if c.record != r then continue
      if ← (StoreScope.task c).live w own self.registry then liveEdges := c.id :: liveEdges
  let holdLife? ← work.holdLife?
  let r ← self.install (← onTable
    (ReservationTable.holdM holder.id holder.record links joins (keep := holdLife?.isNone)))
  let live ← self.liveJoins.modifyGet fun n => (n + r.resumed, n + r.resumed)
  if r.resumed != 0 then
    StoreCounts.bump StoreCounts.liveJoinsRaised r.resumed
    StoreCounts.raiseTo StoreCounts.liveJoinsMax live
  for c in held do
    c.holders.modify (holder.id :: ·)
  -- After the links, so that the walks above, which read the cells without them, go stale.
  unless held.isEmpty do
    StoreCounts.timed StoreCounts.refEpoch <| holdEpoch.modify (· + 1)
    StoreCounts.noteHold links held
  unless marked.isEmpty do self.markLoop [holder]
  return ({
    tokens := held.map (·.id) ++ dead.toList.map (·.id)
    joins
    links := held.map fun c => (holder.id, c.id)
    revived := dead.toList.map (·.id)
    liveEdges}, holdLife?)

/--
Takes the holds of `holder` on `held` through the gate, then runs `publish`, all while admitted:
`some (some holdLife?)` when it did, with the life that the links count with; `some none`, with
nothing changed, when a held cell reaches a join; `none` when the gate is closed. The last two take
the lock. Each held cell lists the holder, and the table's links wait in the log. The marks are read
after the admission, since only sections that close write them.
-/
def holdAdmitted (self : StoreReservations) (site : Nat) (work : StoreWork) (holder : TaskCell)
    (held : List TaskCell) (links : List (Nat × ReservationTable.RecId))
    (publish : BaseIO Unit := pure ()) : BaseIO (Option (Option (Option Nat))) := do
  let took ← self.admitted site do
    if ← held.anyM (·.reachesJoin.get) then return none
    let holdLife? ← work.holdLife?
    for c in held do
      c.holders.modify (holder.id :: ·)
    unless held.isEmpty do
      StoreCounts.timed StoreCounts.refEpoch <| holdEpoch.modify (· + 1)
      let entry := StorePending.hold holder.id holder.record links holdLife?.isNone
      StoreCounts.timed StoreCounts.refLog <| self.log.modify (entry :: ·)
      StoreCounts.bumpIn StoreCounts.gateCells StoreCounts.logPushHold
      StoreCounts.noteHold links held
    publish
    return some holdLife?
  if took == some none then StoreCounts.bumpIn StoreCounts.markedCells site
  return took

def searchFresh (self : StoreReservations) (fresh : ReservationTable.Fresh) :
    Std.AtomicT StoreReservationState BaseIO (Option (List BuildKey)) := do
  let s ← get
  self.install (← onTable (self.searchJoins s fresh))

/--
A rejected hold stops counting in its section: its links, wherever they wait, the held cells' holder
lists, and the joins below them that only it kept counting. Its holder fails with the error and no
longer waits.
-/
def rejectHold (self : StoreReservations) (holder : TaskCell) (held : List TaskCell) :
    Std.AtomicT StoreReservationState BaseIO Unit := do
  StoreCounts.bump StoreCounts.rejectHoldCalls
  onTable (ReservationTable.unlinkM holder.id (held.map (·.id)))
  for c in held do
    c.holders.modify fun ids => ids.filter (· != holder.id)
  self.suspendDeadLocked (← self.deadLoop false {} {} #[] held)

/--
The holder's own section after its entry into `work`'s present life, when its hold's links count
with another life or were kept: they move into that life, and the hold's check follows, since the
move can make a join or an edge count again. A cycle rejects the hold and gives back the entry's
share. Callers hold the table's lock and have closed the gate, so no join's marks or scan can see a
link half moved.
-/
def moveLinks (self : StoreReservations) (work : StoreWork) (holder : TaskCell)
    (held : List TaskCell) : Std.AtomicT StoreReservationState BaseIO (Option (List BuildKey)) := do
  StoreCounts.bump StoreCounts.moveLinksCalls
  let moved := ((← onTable (ReservationTable.TableStore.keptLinks? holder.id)).getD []).map (holder.id, ·)
  unless moved.isEmpty do StoreCounts.bump StoreCounts.moveLinksMoved
  onTable (ReservationTable.reviveLinksM holder.id work.id)
  -- With no link moved, the move made nothing count, and a check without its links would report any cycle.
  if moved.isEmpty || (← self.liveJoins.get) == 0 then return none
  let cycle? ← self.searchFresh {tokens := held.map (·.id), moved}
  if cycle?.isSome then
    self.rejectHold holder held
    self.leaveLocked work
  return cycle?

/--
The returned job can come from another key without a fetch. Check its new token path before a
store hit or reservation waiter can observe a successful creation. Returns the cycle that the check
found, or else the promise that joiners wait on, if one was made, which the caller resolves after the
lock is released, since the promise's sync continuations may take the lock.
-/
public def publishJob (self : StoreReservations) (key : BuildKey) (work : StoreWork)
    (job : Job (BuildData key)) (store : IO.Ref BuildStore) :
    BaseIO (Except (List BuildKey) (Option (IO.Promise (StoreCreationOutcome key)))) := do
  -- The job's token names only cells registered before it existed, so this reads the same here.
  let jobIds ← self.ownIds job.token?
  let opaqueJob := job.toOpaque
  let storeKey := StoreKey.of key
  self.locked StoreCounts.lockPublish do
    let s ← get
    let mut checked : ReservationTable.Outcome (Option (List BuildKey)) := {value := none}
    -- `original` is put back only after a search's cycle, and a search runs only while a join counts.
    if (← self.liveJoins.get) != 0 then
      StoreCounts.bump StoreCounts.searchJoinsPublish
      let some original ← onTable (ReservationTable.TableStore.record? work.id)
        | return panic! "a reserved key has no record"
      onTable (ReservationTable.completeM storeKey work.id jobIds)
      checked ← onTable (self.searchJoins s {tokens := jobIds, job? := some (work.id, original.job)})
      if let some cycle := checked.value then
        -- Failure keeps its reservation until the normal error path publishes its outcome.
        onTable do
          ReservationTable.TableStore.setFinished work.id original.finished
          ReservationTable.setJobM work.id original.job
          ReservationTable.TableStore.setLinks work.id original.links
          ReservationTable.TableStore.setReservation storeKey (some work.id)
        discard <| self.install checked
        return .error cycle
    else
      -- The first join closes the gate before its check, so no check misses the queued tasks.
      onTable (ReservationTable.completeM storeKey work.id)
      unless jobIds.isEmpty do
        let entry := StorePending.job work.id jobIds
        StoreCounts.timed StoreCounts.refLog <| self.log.modify (entry :: ·)
        StoreCounts.bumpIn StoreCounts.gateCells StoreCounts.logPushJob
    work.job?.set (some opaqueJob)
    work.state.modify (· ||| StoreWork.bPublished)
    store.modify (·.insertHashed storeKey.hash key job)
    work.creating.set false
    discard <| self.install checked
    return .ok (← work.takePromise? key)

/--
The context for the body of a task that a job constructor makes, which holds `inputs` while it lives.
Outside any record no edge is kept, so no token is made. Returns the cycle that the hold closed. With
`enter`, it also takes the task's share of the record (`enterWork`) once the hold's own search found
no cycle, in that search's section when the hold takes the lock. The share keeps the life that the
entry joined present, so the life read after the entry is that life. When the hold's links count with
another life, or were kept, the holder's own section moves them into it (`moveLinks`); a cycle found
there also gives the share back.
-/
public def withToken (self : StoreReservations) (inputs : List WorkToken)
    (inner : Task (Option WorkToken) := .pure none) (enter := false) :
    BaseIO (StoreReservations × Option WorkToken × Option (List BuildKey)) := do
  let some work := self.work? | return (self, none, none)
  StoreCounts.bump StoreCounts.withTokenCalls
  let held ← self.ownCells (WorkToken.tasksIds inputs)
  let cell ← TaskCell.new (← nextId) work.id held inner
  self.register cell.id cell
  let links := held.map fun c => (c.id, c.record)
  let cycle? ← if held.isEmpty then do
      if enter then self.enter work
      pure none
    else do
      let took ← self.holdAdmitted StoreCounts.siteWithToken work cell held links
      match took.join with
      | some holdLife? =>
        if enter then
          self.enter work
          if holdLife? == some (← work.life) then pure none
          else self.locked StoreCounts.lockMoveLinks do
            self.close StoreCounts.closeMoveLinks
            self.moveLinks work cell held
        else pure none
      | none =>
        self.locked StoreCounts.lockWithToken do
          self.close (if took.isNone then StoreCounts.closeRefusedHold else StoreCounts.closeMarkedHold)
          let (made, holdLife?) ← self.takeHolds work cell held links
          -- With no join counting, no cycle through a join can close; a join made later searches itself.
          let live ← self.liveJoins.get
          if live != 0 then StoreCounts.bump StoreCounts.searchJoinsHold
          let cycle? ← if live != 0 then self.searchFresh made else pure none
          if cycle?.isSome then
            self.rejectHold cell held
            return cycle?
          unless enter do return none
          self.enterLocked work
          if holdLife? == some (← work.life) then return none
          self.moveLinks work cell held
  return ({self with scope := .task cell}, some (.task cell.id), cycle?)

/--
Ends a token's task. A token that reaches a task-scoped join ends under the table's lock: tokens
that only it kept counting stop counting, and their joins leave the counter.
-/
def releaseCell (self : StoreReservations) (cell : TaskCell) : BaseIO Unit := do
  if ← cell.reachesJoin.get then
    self.locked StoreCounts.lockReleaseCell do
      self.close StoreCounts.closeMarkedRelease
      cell.done.set true
      self.suspendDeadLocked (← self.deadLoop false {} {} #[] [cell])
  else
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

/--
The end of the task of a context that `withToken` returned, when its share is released. The context
holds the task's cell, which `withToken` made in this build.
-/
public def finishWork (self : StoreReservations) : BaseIO Unit := do
  if let .task cell := self.scope then self.releaseCell cell
  self.leaveWork

/--
Publishes the inner job's token that a `Job.bindM` callback returned, held by the task of this
context, which `withToken` made for the bind in this build, and checks for cycles through it: through
the new holds, and through every job's closure that reaches the bind's token and now goes on into the
inner job. The holds of tasks that its inputs already hold are not taken again, so undoing the inner
job's holds keeps them, and those tasks are already in every closure that reaches the bind's token.
-/
public def resolveInner (self : StoreReservations) (inner? : Option WorkToken) :
    BaseIO (Option (List BuildKey)) := do
  let .task holder := self.scope | return none
  let some work := self.work? | return none
  let innerCells ← self.ownCells (WorkToken.taskIds inner?)
  let innerIds := innerCells.map (·.id)
  if innerIds.isEmpty then return none
  let inputIds : Std.HashSet Nat := holder.inputs.foldl (·.insert ·.id) {}
  let fresh := innerCells.filter fun c => !inputIds.contains c.id
  let links := fresh.map fun c => (c.id, c.record)
  let published := Task.pure (some (.combine (innerIds.map .task)))
  let took ← self.holdAdmitted StoreCounts.siteResolveInner work holder fresh links
    (holder.inner.set published)
  if took.join.isSome then return none
  self.locked StoreCounts.lockResolveInner do
    self.close (if took.isNone then StoreCounts.closeRefusedInner else StoreCounts.closeMarkedInner)
    let (made, _) ← self.takeHolds work holder fresh links
    holder.inner.set published
    let live ← self.liveJoins.get
    if live != 0 then StoreCounts.bump StoreCounts.searchJoinsInner
    let cycle? ← if live != 0 then self.searchFresh made else pure none
    if cycle?.isSome then
      -- A rejected inner job is never awaited; undo its hold and inner publication atomically.
      holder.inner.set (.pure none)
      self.rejectHold holder fresh
    return cycle?

/--
Runs `act` with a lease on this context's record, so that a raw task's fetches stay in the graph. A
lease outside every record still scopes the run's joins.
-/
public def lease (self : StoreReservations) (act : StoreReservations → BaseIO α) : BaseIO α := do
  StoreCounts.bump StoreCounts.leaseCalls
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
  StoreCounts.bump StoreCounts.fetchCheck
  let s ← get
  let cycle? ← self.install (← onTable (ReservationTable.checkFetchM
    (fun r => do
      StoreCounts.bump StoreCounts.readEdgesFetchCheck
      self.readEdges s r (fetchCheck := some edge.mark))
    (fun r => claimEnded s r) (fun r => jobEnded s r) (fun snap => snapEnded snap) snapId snapTokens
    (fun j => joinLife s j) (fun id => self.token id) source.id edge.target))
  -- The request gets the error and no longer waits, so its edge stops counting in this step.
  if cycle?.isSome then source.dropEdge edge
  else edge.mark.set 0
  return cycle?.map (·.name.map (·.key))

/--
Adds a fetch edge from `source` and checks it. The edge is added without the lock and born pending, and
the counter is read after the cons; a join raises the counter before its search, so the join's search or
the edge's own check sees a closing edge. A fetch check skips other fetches' pending edges, since one that
a join's search missed can close a cycle whose check has not run yet. A snapshot edge is listed on each
cell of its snapshot before its cons, without the lock, as a cell lists its holders: a hold's check that
finds the edge there reads it as an entry point while the edge counts, and one that misses it leaves the
cycles through it to this edge's own check.
-/
public def recordEdge (self : StoreReservations) (source : StoreWork) (edge : IO.Ref UInt8 → StoreEdge) :
    BaseIO (Option (List BuildKey)) := do
  let edge := edge (← IO.mkRef (1 : UInt8))
  if let .snapshot snap scope _ := edge then
    let ref : ReservationTable.SnapRef := {id := snap.id, source := source.id, token? := scope.tokenId?}
    for c in ← self.ownCells snap.tokens do
      c.snaps.modify (ref :: ·)
      StoreCounts.bump StoreCounts.snapListed
  source.addEdge edge
  -- Both accesses are exchanges, so this one read stays ordered after the cons; a weaker read could let
  -- a join's scan and this read both miss the edge.
  let live ← self.liveJoins.get
  let snapshot := match edge with | .snapshot .. => true | .key .. => false
  if live == 0 then
    StoreCounts.bump (if snapshot then StoreCounts.edgeZeroSnapshot else StoreCounts.edgeZeroKey)
    let m ← edge.mark.modifyGet fun m => (m, if m == 1 then 0 else m)
    StoreCounts.bump (if m == 1 then StoreCounts.edgeFastExit else StoreCounts.edgeSkippedPendingCheck)
    if m == 1 then return none
  else
    StoreCounts.bump (if snapshot then StoreCounts.edgePositiveSnapshot else StoreCounts.edgePositiveKey)
  self.locked StoreCounts.lockRecordEdge (self.checkEdge source edge)

/--
Joins this context's request for `key` to `joined`, the record in a life that the key's reservation
names; `stack` is the request's call stack, the joined key first. The owner's edge into `key` is consed
before the join's check, so the check covers it too. Returns the join, or the cycle that its check
found, and then the request no longer waits. Callers hold the table's lock and have closed the gate.
-/
public def joinRecord (self : StoreReservations) (key : BuildKey) (joined : StoreWork)
    (stack : List BuildKey) :
    Std.AtomicT StoreReservationState BaseIO (Except (List BuildKey) ReservationTable.JoinId) := do
  let s ← get
  let scope ← self.joinScope joined
  let scopeTask? := match scope with
    | .task t => some t
    | _ => none
  let live ← self.liveJoins.modifyGet fun n => (n + 1, n + 1)
  StoreCounts.bump StoreCounts.liveJoinsRaised
  StoreCounts.raiseTo StoreCounts.liveJoinsMax live
  let owner? := self.work?
  if let some owner := owner? then owner.addEdge (self.keyEdge key)
  StoreCounts.bump StoreCounts.joinSearch
  let j ← onTable (ReservationTable.joinM
    (fun r => do StoreCounts.bump StoreCounts.readEdgesJoinSearch; self.readEdges s r)
    (fun r => claimEnded s r)
    (fun r => jobEnded s r) (fun snap => snapEnded snap) snapId snapTokens (fun j => joinLife s j)
    (fun id => self.token id) joined.id (stack.map .of) (owner?.map (·.id)) (scopeTask?.map (·.id))
    scope.outlivesOwner)
  match ← self.install j with
  | .error cycle =>
    -- The request gets the error and no longer waits, so its edge stops counting in this step.
    if let some owner := owner? then owner.dropEdge (self.keyEdge key)
    return .error (cycle.name.map (·.key))
  | .ok id =>
    if StoreCounts.on then
      let recorded := (← get).table.joins.contains id
      StoreCounts.bump <| if owner?.isNone then StoreCounts.joinRoot
        else if recorded then StoreCounts.joinCounted else StoreCounts.joinUncounted
    if let some t := scopeTask? then t.joins.modify (id :: ·)
    modify fun s => {s with joinScopes := s.joinScopes.insert id scope}
    return .ok id

end StoreReservations
end Lake
