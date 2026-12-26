import Init
import Std.Data.HashMap
import Std.Data.HashSet
import Std.Data.TreeMap
import Lake.Build.ReservationTable

/-!
LINUX-3839: enumerate finite fetch/await/spawn/fail systems through the runtime's reservation
transitions. Flat record, request, edge and join rows retain every shared counter and lifetime;
the independent oracle reads trace rows rather than the algorithm's filtered edges or join table.

Each step runs its transitions through the store's pure instance; `explore` reruns each of them
through the runtime instance (`CellTable`) from the same table and requires the same outcome and
table (property 5). Only the hold family's few systems hold tasks, so the API checks' hold sequences
are also run through both instances (`checkHoldSequences`).

A record's retire is decided by atomic updates outside the lock and by claims under it, and a check
that meets a record claims its retire too, so a lost update can leave a life that no verdict shows. At
each end, every record holds no share and is not live, unless property 2 exempts its unfinished work
(property 6).

A record's end, a hold and an inner job's hold leave the table's lock through a gate (`State.closed`,
`State.admitted`): an admission counts the step only while the gate is open, and the admitted step queues its
table change; every section that closes the gate waits until none is admitted and applies the queue first
(`applyQueued`). Property 0 checks invariant I at every check that can decide, the gate's boundary rule whenever
the lock is free, and the admitted count against the steps in their admitted phase; property 2 checks at each end
that every admitted step left. The hold family (`System.cells`), which runs outside the default tier (`fullOnly`),
adds task cells that hold one another, with their holds, inner jobs, releases and revivals, and an oracle that reads
only the hold rows of the trace: a task lives while a live task holds it (`oracleCellLive`), and a held task's joins
and edges also count from its live holders' keys (`joinChains`, `heldTasks`), so a hold gets a verdict of its own
(`oracleHold`). Its systems keep dead history (`System.prune`). A record can revive into a later life, so an edge
from a stack key, a holder's key or a task's own record counts only while the life that made it is the record's
present one and its work runs (`stackRecords`, `holderCounts`, `TrailEdge.life`); a holder's links move into the life
that its entry joins in its own locked step, with the hold's check (`moveLinks`).

A split system (`System.splitCheck`), which no tier searches, runs each fetch's locked check and each join's scan that
finds a cycle as two steps, its search and its report, and lets another fetch's mark be set, an unmarked continuation
end and a job end between them (`splitCheckMoves`). The recheck in `revalidate` then reads what they changed, and the
report's verdict is checked on the state that it reports on.

A fetch check's `countsBy` marks each cell it walked and found not counting (`CellRow.dead`), and a later walk in the
same epoch reads a marked cell as not counting; a hold's raise clears every mark. A fetch check that finds the counter
at zero holds the lock without closing the gate, so an admitted hold's commit takes two steps, its holder lists and its
raise (`holdFirst`), and that check can run between them. Property 7 checks the marks' assumption at every state: no
holder that counts lists a marked cell, outside an admitted hold's commit.

Property 3 judges each check's verdict, and also every state: each live join cycle that the oracle finds must pass the
own edge of a check still to come (`uncoveredCycle`), since a fetch never waits for its job and so every cycle dissolves
in time, named or not.

The default size bound keeps the CI test below five minutes; `STORE_ONCE_MODEL_FULL=1` preserves
the whole two-key universe and adds the bounded three-key universe and larger fixed cases.
`STORE_ONCE_MODEL_TRACE_SYSTEMS=1` records system indices and elapsed times so a timed-out sample's
unfinished system can be isolated without changing the checked programs, and the parallel search's states and end
states below each rank (`parallel-rank`).
`STORE_ONCE_MODEL_DECODE_CHECK=1` decodes the key of every state the memo stores and stops at a state whose
key does not decode to the fields that `BEq State` compares.
`STORE_ONCE_MODEL_SYSTEMS=a,b` searches only the named fixed systems and their controls, and fails unless
each name is exactly one fixed system.
`STORE_ONCE_MODEL_RANK_CHECK=1` stops at a move that does not raise `State.rank`.
`STORE_ONCE_MODEL_SET_ASIDE=2:26752,2:26816` sets sweep systems aside by key count and index in the sweep's order;
every Job of a sweep gives the same list, and its strided shards (`STORE_ONCE_MODEL_SHARD`) skip them.
`STORE_ONCE_MODEL_RUN=2:26752` makes a named Job: after the fixed phase it searches only these set-aside systems, one
after another, each across all tasks on the parallel search (`exploreParallel`); it takes no `STORE_ONCE_MODEL_SHARD`
and runs no `fullOnly` system. The named Jobs of a sweep run each set-aside system once. A malformed, out-of-universe
or repeated name, or a run name that is not set aside, stops the run, and every run checks that its strided shards and
the set-aside list hold each sweep system once (`checkSetAside`).
`STORE_ONCE_MODEL_SEARCH=layered` searches in rank order and holds only the ranks still open
(`exploreLayered`): it checks what the depth-first search checks, prints each rank's size, and traces a
violation from per-rank fingerprint files under `$TMPDIR`. A named Job, and with `STORE_ONCE_MODEL_SEARCH=parallel` a
shard whose only system after the fixed phase is one sweep system, search that system across all tasks in rank order
(`exploreParallel`), with the depth-first search's checks and counts; there the decode check also re-encodes each state
that it rebuilds from its key. Everything else keeps the depth-first search, except the model systems below. Every run
first replays `replayCases`, and fails after its search if a replay did not end as recorded;
`STORE_ONCE_MODEL_REPLAY=1` stops after the replays. The parallel search keeps a path count in three 64-bit limbs and a
larger one in a side table; `STORE_ONCE_MODEL_COUNT_LIMBS=1` or `2` keeps fewer limbs, so that small systems use the
side table too.
Sweep systems 26752 and 26756 are too large for a full search with their three root requests, all on key 0. Each has a
model system (`modelSystems`), the same system with one of those requests left out, which only its named Job
(`STORE_ONCE_MODEL_RUN`) searches, or `STORE_ONCE_MODEL_SYSTEMS` when it names that model system: in full, after the
other fixed systems, across all tasks (depth-first with one task). The named Job then searches the three-root form
bounded: up to the end of the rank at which 80,000 s have passed since the test started (`test.sh` sets
`STORE_ONCE_MODEL_TEST_START_MS`) or the highest memory charge that `monitor` read during that rank is at least 80% of
the limit (`boundedStop`). A `bounded` line and the PASS line give R, the highest rank all of whose states it checked,
the cause with its reading, its states and end states up to R, and which of properties 2 and 6, which only end states
judge, it judged on no three-root state; the run's count of interleavings leaves the bounded search out. For the small
cases alone, `STORE_ONCE_MODEL_TEST_STOP_SECONDS` and `STORE_ONCE_MODEL_TEST_STOP_PERCENT` lower the two thresholds.
-/

open Lake.ReservationTable

set_option maxRecDepth 100000
set_option maxHeartbeats 0

inductive Op where
  | fetch (key : Nat) | await (key : Nat) | spawn | spawnDetached | fail
  deriving BEq, Hashable, Repr, Inhabited

/--
A task cell of the hold family (`TaskCell`): a task in `key`'s record that holds the cells `inputs` from its start
(`withToken`) and, as a bind task, the cells `inner` once its inner job resolves (`resolveInner`); both name cells
by their index in `System.cells`. With `slot` 2 or 3 it is that key's continuation or detached continuation, whose
requests the system's programs give; with 0 it makes no request. `marked` starts it marked, as an earlier join of its
task that was rejected or ended leaves it, with no join that counts.
-/
structure CellSpec where
  key : Nat
  slot : Nat := 0
  inputs : List Nat := []
  inner : List Nat := []
  marked : Bool := false
  deriving Repr

structure System where
  name : String := "enumerated"
  programs : Array (Array Op)
  continuations : Array (Array Op)
  detached : Array (Array Op) := #[]
  roots : Array Nat
  cells : Array CellSpec := #[]
  /-- Whether each move drops the history that can no longer count (`canonicalize`); the hold family keeps it. -/
  prune : Bool := true
  /--
  Whether each fetch's locked check and each join's scan run as two steps, their search and their report
  (`splitCheckMoves`), with the steps of `betweenMoves` free to run between them, so that the recheck in `revalidate`
  reads what they changed. No tier searches a system with it, so that no tier's count depends on it: it runs where
  `STORE_ONCE_MODEL_SYSTEMS` names it.
  -/
  splitCheck : Bool := false
  deriving Repr

def System.detachedOf (s : System) (key : Nat) : Array Op := s.detached[key]?.getD #[]

def System.size (s : System) : Nat :=
  let count := fun (ps : Array (Array Op)) => ps.foldl (fun n p => n + p.size) 0
  count s.programs + count s.continuations + count s.detached

inductive Stage where
  | reserved | creating | inserted | success | aborting | failure
  deriving BEq, Hashable, Repr, Inhabited

/-- A continuation's task is `ended` after its end (`TaskCell.done`) and before its share's release. -/
inductive Cont where
  | absent | ready | busy | finishing | ended | done
  deriving BEq, Hashable, Repr, Inhabited

/--
A fetch records its key edge pending without the lock (`edge`), then reads the join counter once
(`counter`). Above 0 a locked `check` follows. At 0 the owner's compare-and-set clears the mark (`mark`),
or, finding it flagged, goes to `check` instead. A join closes the gate at `miss` and, holding the lock,
waits at `drain` until no step is admitted.
-/
inductive PC where
  | read | miss | counter | check | creating | joinCons | joinScan
  | promise | endJoin | waiting | earlyRelease | done | edge | mark | drain
  deriving BEq, Hashable, Repr, Inhabited

structure RecordRow where
  key : Nat
  parent : Nat := 0
  stack : Nat
  request : Nat
  stage : Stage := .reserved
  pos : Nat := 0
  child : Nat := 0
  cont : Cont := .absent
  contPos : Nat := 0
  contChild : Nat := 0
  contShare : Bool := false
  contError : Nat := 0
  /--
  The continuation task's joins: 1 once it reached one (`reachesJoin`), 2 once one was accepted
  (`TaskCell.joins`); its end then takes the lock, and with 2 suspends the record's dormant joins.
  -/
  contJoins : Nat := 0
  dcont : Cont := .absent
  dcontPos : Nat := 0
  dcontChild : Nat := 0
  dcontShare : Bool := false
  dcontJoins : Nat := 0
  count : Nat := 1
  creationLeft : Bool := false
  creationError : Nat := 0
  jobError : Nat := 0
  hasJob : Bool := false
  jobEnded : Bool := false
  jobDone : Bool := false
  published : Bool := false
  finished : Bool := false
  /-- The runtime word's `live`: the record is in a life; only a locked claim turns it off. -/
  live : Bool := true
  /-- The runtime word's `joinable`: an entrant may proceed without the lock. -/
  joinable : Bool := true
  /-- An unlocked update made the retire due, so its step still has to take the lock and settle. -/
  settle : Bool := false
  debit : Nat := 0
  /-- The settle's gate phase: 0 not tried, 1 admitted, 2 refused; 3 a control's phase of its own. -/
  fast : Nat := 0
  /-- In the swept systems, the record's claimed end waits in the queue for its table half. -/
  pending : Bool := false
  /-- The record's revivals. -/
  lives : Nat := 0
  /-- `lives` of the parent's record when it reserved this one: the parent key's stack edge counts only in that life. -/
  parentLife : Nat := 0
  deriving BEq, Hashable, Repr, Inhabited

/-- Request kinds: 0 a root, 1 a creation, 2 the job's continuation, 3 a detached continuation. -/
structure RequestRow where
  key : Nat
  stack : Nat := 0
  owner : Nat := 0
  kind : Nat := 0
  awaitJob : Bool := false
  pc : PC := .read
  target : Nat := 0
  newCreation : Bool := false
  joinId : Nat := 0
  result : Nat := 0
  /-- This request's own step added its edge row, so a check that finds a cycle removes it. -/
  edgeAdded : Bool := false
  /-- The owner's `lives` when the owner made the request: its stack edges count only in that life. -/
  life : Nat := 0
  deriving BEq, Hashable, Repr, Inhabited

structure EdgeRow where
  source : Nat
  key : Nat
  target : Nat
  kind : Nat
  present : Bool
  /--
  0 clear; 1 pending, added without the lock; 2 pending and flagged by a fetch check that skipped it.
  Fetch checks skip 1 and 2; joins count every mark.
  -/
  mark : Nat := 0
  deriving BEq, Hashable, Repr, Inhabited

structure JoinRow where
  request : Nat
  active : Bool := true
  deriving BEq, Hashable, Repr, Inhabited

/-- The oracle's copy of a join: request slots are reused, so it keeps the joining request's data. -/
structure FactRow where
  request : Nat
  key : Nat
  stack : Nat
  owner : Nat
  kind : Nat
  target : Nat
  life : Nat := 0
  deriving BEq, Hashable, Repr, Inhabited

def FactRow.code (f : FactRow) : List Nat := [f.request, f.key, f.stack, f.owner, f.kind, f.target, f.life]

/--
The oracle's own record of a key edge, made when it reads the step that records the edge. No model
step reads it, and only the oracle's verdicts remove an entry before its work ends. `pos` is the
recording work's position, so the entry names the request that recorded it.
-/
structure TrailEdge where
  source : Nat
  key : Nat
  target : Nat
  kind : Nat
  pos : Nat
  /-- Its record's `lives` when its work made it: from the record's key it counts only in that life. -/
  life : Nat := 0
  deriving BEq, Hashable, Repr, Inhabited

def TrailEdge.code (e : TrailEdge) : List Nat := [e.source, e.kind, e.key, e.target, e.pos, e.life]

abbrev ModelTable := Table Nat Nat

def encodeTarget : Target Nat Nat → Nat
  | .key k => 2 * k
  | .snapshot s => 2 * s + 1

def decodeTarget (n : Nat) : Target Nat Nat :=
  if n % 2 == 0 then .key (n / 2) else .snapshot (n / 2)

def encodeTable (t : ModelTable) : Array Nat := Id.run do
  let mut out := #[t.nextRecord, t.nextJoin, t.reservations.size]
  for (key, value) in t.reservations.toArray.qsort (fun a b => a.1 < b.1) do
    out := out.push key |>.push value
  out := out.push t.records.size
  for (record, value) in t.records.toArray.qsort (fun a b => a.1 < b.1) do
    out := out.push record |>.push value.key |>.push (value.parent?.map (· + 1) |>.getD 0)
      |>.push (if value.finished then 1 else 0) |>.push value.life |>.push value.parentLife
  out := out.push t.live.size
  for (key, records) in t.live.toArray.qsort (fun a b => a.1 < b.1) do
    out := out.push key |>.push records.length
    for record in records do out := out.push record
  out := out.push t.joins.size
  for (id, value) in t.joins.toArray.qsort (fun a b => a.1 < b.1) do
    out := out.push id |>.push value.target |>.push (value.owner?.map (· + 1) |>.getD 0)
      |>.push (value.scope?.map (· + 1) |>.getD 0)
      |>.push (if value.outlivesOwner then 1 else 0) |>.push (if value.counted then 1 else 0)
      |>.push (if value.ownerEnded then 1 else 0) |>.push value.stack.length
    for key in value.stack do out := out.push key
    out := out.push value.stackLives.length
    for (key, record, life) in value.stackLives do out := out.push key |>.push record |>.push life
  out := out.push t.kept.size
  for (token, targets) in t.kept.toArray.qsort (fun a b => a.1 < b.1) do
    out := out.push token |>.push targets.length
    for target in targets do out := out.push (encodeTarget target)
  return out

/-- Inlined, as are the key's code readers below, so that a decode makes no closure and no pair per number. -/
@[inline] def readNat (data : Array Nat) : StateM Nat Nat := do
  let position ← get
  set (position + 1)
  return data[position]!

def decodeTable (data : Array Nat) : ModelTable := Id.run do
  let decode : StateM Nat ModelTable := do
    let nextRecord ← readNat data
    let nextJoin ← readNat data
    let mut t : ModelTable := {nextRecord, nextJoin}
    let count ← readNat data
    for _ in [0:count] do
      let key ← readNat data
      let value ← readNat data
      t := {t with reservations := t.reservations.insert key value}
    let count ← readNat data
    for _ in [0:count] do
      let record ← readNat data
      let key ← readNat data
      let parent ← readNat data
      let finished ← readNat data
      let life ← readNat data
      let parentLife ← readNat data
      let row : WorkRecord Nat := {
        key := key
        parent? := if parent == 0 then none else some (parent - 1)
        finished := finished != 0
        life := life
        parentLife := parentLife}
      t := {t with records := t.records.insert record row}
    let count ← readNat data
    for _ in [0:count] do
      let key ← readNat data
      let length ← readNat data
      let mut records := #[]
      for _ in [0:length] do records := records.push (← readNat data)
      t := {t with live := t.live.insert key records.toList}
    let count ← readNat data
    for _ in [0:count] do
      let id ← readNat data
      let target ← readNat data
      let owner ← readNat data
      let scope ← readNat data
      let outlivesOwner ← readNat data
      let counted ← readNat data
      let ownerEnded ← readNat data
      let length ← readNat data
      let mut stack := #[]
      for _ in [0:length] do stack := stack.push (← readNat data)
      let count ← readNat data
      let mut stackLives := #[]
      for _ in [0:count] do
        let key ← readNat data
        let record ← readNat data
        let life ← readNat data
        stackLives := stackLives.push (key, record, life)
      let row : Join Nat := {
        target := target
        owner? := if owner == 0 then none else some (owner - 1)
        scope? := if scope == 0 then none else some (scope - 1)
        outlivesOwner := outlivesOwner != 0
        counted := counted != 0
        ownerEnded := ownerEnded != 0
        stack := stack.toList
        stackLives := stackLives.toList}
      t := {t with joins := t.joins.insert id row}
    let count ← readNat data
    for _ in [0:count] do
      let token ← readNat data
      let length ← readNat data
      let mut targets := #[]
      for _ in [0:length] do targets := targets.push (decodeTarget (← readNat data))
      t := {t with kept := t.kept.insert token targets.toList}
    return t
  return decode.run' 0

/-- The runtime instance's monad, in which Lake runs the transitions under the store's lock. -/
abbrev Cells := StateT (CellTable Nat Nat Unit) BaseIO

/--
The runtime table holding `t`, with one bucket for keys and for tokens and two records per chunk, so
that the systems' few keys, tokens and records rehash the buckets and cross chunks.
-/
def runtimeCells (t : ModelTable) : BaseIO (CellTable Nat Nat Unit) :=
  CellTable.ofTable t (buckets := 1) (chunk := 2)

/-- The writes of `TableStore`, in the order of `Counted`'s counts. -/
def setters : Array String := #["setNextRecord", "setNextJoin", "setJoins", "setIndex",
  "setReservation", "setLive", "setKeyHolders", "addRecord", "setFinished", "setJob", "setLinks",
  "setKept", "setKeptLinks", "setHolders", "setLife"]

/--
The runtime instance, counting the calls of each write in `setters`' order: every write must be
called by some sequence, so that no cell is left out of the comparison. It reads `Impl.rehashLosesKey`.
-/
abbrev Counted := StateT (Array Nat) (ReaderT Bool Cells)

def wrote (i : Nat) : Counted Unit := modifyThe (Array Nat) (·.modify i (· + 1))

/--
A write of a key's cells. Under `rehashLosesKey`, a write that rehashed the key cells, at a key's first
value, then empties the first bucket that holds a key, as a rehash that dropped that bucket would.
-/
def keyWrite (i : Nat) (write : Cells Unit) : Counted Unit := do
  wrote i
  let before := (← getThe (CellTable Nat Nat Unit)).keys.buckets.size
  write
  unless ← read do return
  let keys := (← getThe (CellTable Nat Nat Unit)).keys
  if keys.buckets.size != before then
    if let some bucket ← keys.buckets.findM? fun b => return !(← b.get).isEmpty then bucket.set []

def addWrites (a b : Array Nat) : Array Nat :=
  (Array.range setters.size).map fun i => a.getD i 0 + b.getD i 0

instance : TableStore Nat Nat Counted where
  nextRecord := monadLift (TableStore.nextRecord (m := Cells))
  setNextRecord r := do wrote 0; monadLift (TableStore.setNextRecord (m := Cells) r)
  nextJoin := monadLift (TableStore.nextJoin (m := Cells))
  setNextJoin id := do wrote 1; monadLift (TableStore.setNextJoin (m := Cells) id)
  joins := monadLift (TableStore.joins (m := Cells))
  setJoins joins := do wrote 2; monadLift (TableStore.setJoins (m := Cells) joins)
  index := monadLift (TableStore.index (m := Cells))
  setIndex index := do wrote 3; monadLift (TableStore.setIndex (m := Cells) index)
  reservation? k := monadLift (TableStore.reservation? (m := Cells) k)
  setReservation k v := keyWrite 4 (TableStore.setReservation (m := Cells) k v)
  live? k := monadLift (TableStore.live? (m := Cells) k)
  setLive k v := keyWrite 5 (TableStore.setLive (m := Cells) k v)
  keyHolders? k := monadLift (TableStore.keyHolders? (m := Cells) k)
  setKeyHolders k v := keyWrite 6 (TableStore.setKeyHolders (m := Cells) k v)
  record? r := monadLift (TableStore.record? (m := Cells) r)
  finished? r := monadLift (TableStore.finished? (m := Cells) r)
  key? r := monadLift (TableStore.key? (m := Cells) r)
  job r := monadLift (TableStore.job (m := Cells) r)
  links r := monadLift (TableStore.links (m := Cells) r)
  addRecord r w := do wrote 7; monadLift (TableStore.addRecord (m := Cells) r w)
  setFinished r v := do wrote 8; monadLift (TableStore.setFinished (m := Cells) r v)
  setJob r v := do wrote 9; monadLift (TableStore.setJob (m := Cells) r v)
  setLinks r v := do wrote 10; monadLift (TableStore.setLinks (m := Cells) r v)
  setLife r v := do wrote 14; monadLift (TableStore.setLife (m := Cells) r v)
  kept? t := monadLift (TableStore.kept? (m := Cells) t)
  setKept t v := do wrote 11; monadLift (TableStore.setKept (m := Cells) t v)
  keptLinks? t := monadLift (TableStore.keptLinks? (m := Cells) t)
  setKeptLinks t v := do wrote 12; monadLift (TableStore.setKeptLinks (m := Cells) t v)
  holders? t := monadLift (TableStore.holders? (m := Cells) t)
  setHolders t v := do wrote 13; monadLift (TableStore.setHolders (m := Cells) t v)
  jobRecords? t := monadLift (TableStore.jobRecords? (m := Cells) t)
  setJobRecords t v := monadLift (TableStore.setJobRecords (m := Cells) t v)

def pushSets (out : Array Nat) (sets : Array (Nat × Std.TreeSet Nat)) : Array Nat :=
  sets.foldl (init := out.push sets.size) fun out (key, set) =>
    set.toList.foldl (·.push ·) (out.push key |>.push set.size)

/-- The table's fields that `encodeTable` leaves out, for the differential check. -/
def encodeRest (t : ModelTable) : Array Nat := Id.run do
  let mut out := #[t.records.size]
  for (record, value) in t.records.toList do
    out := out.push record |>.push value.job.length
    for token in value.job do out := out.push token
    out := out.push value.links.length
    for (holder, held) in value.links do out := out.push holder |>.push held
  out := out.push t.keptLinks.size
  for (holder, held) in t.keptLinks.toList do
    out := out.push holder |>.push held.length
    for id in held do out := out.push id
  out := out.push t.holders.size
  for (id, up) in t.holders.toList do
    out := out.push id |>.push up.links.length
    for (holder, record) in up.links do out := out.push holder |>.push record
    out := out.push up.members.size
    for (holder, record) in up.members.toList do out := out.push holder |>.push record
  out := pushSets out (t.keyHolders.toArray.qsort (fun a b => a.1 < b.1))
  let index := t.index
  out := pushSets (out.push index.through) (index.byKey.toArray.qsort (fun a b => a.1 < b.1))
  out := pushSets out index.byTarget.toArray
  out := pushSets out index.byScope.toArray
  out := pushSets out index.byOwner.toArray
  return index.untasked.toList.foldl (·.push ·) (out.push index.untasked.size)

def readSets (data : Array Nat) : StateM Nat (Array (Nat × Std.TreeSet Nat)) := do
  let count ← readNat data
  let mut sets := #[]
  for _ in [0:count] do
    let key ← readNat data
    let size ← readNat data
    let mut ids : Std.TreeSet Nat := {}
    for _ in [0:size] do ids := ids.insert (← readNat data)
    sets := sets.push (key, ids)
  return sets

/-- `t` with the fields that `encodeRest` wrote into `data`, for a `t` that `decodeTable` made. -/
def decodeRest (t : ModelTable) (data : Array Nat) : ModelTable := Id.run do
  let decode : StateM Nat ModelTable := do
    let mut t := t
    let count ← readNat data
    for _ in [0:count] do
      let record ← readNat data
      let length ← readNat data
      let mut job := #[]
      for _ in [0:length] do job := job.push (← readNat data)
      let length ← readNat data
      let mut links := #[]
      for _ in [0:length] do
        let holder ← readNat data
        let held ← readNat data
        links := links.push (holder, held)
      t := {t with records := t.records.modify record fun r => {r with job := job.toList, links := links.toList}}
    let count ← readNat data
    for _ in [0:count] do
      let holder ← readNat data
      let length ← readNat data
      let mut held := #[]
      for _ in [0:length] do held := held.push (← readNat data)
      t := {t with keptLinks := t.keptLinks.insert holder held.toList}
    let count ← readNat data
    for _ in [0:count] do
      let id ← readNat data
      let length ← readNat data
      let mut links := #[]
      for _ in [0:length] do
        let holder ← readNat data
        let record ← readNat data
        links := links.push (holder, record)
      let size ← readNat data
      let mut members : Std.TreeSet (Nat × RecId) linkCmp := {}
      for _ in [0:size] do
        let holder ← readNat data
        let record ← readNat data
        members := members.insert (holder, record)
      t := {t with holders := t.holders.insert id {links := links.toList, members}}
    for (key, ids) in (← readSets data) do t := {t with keyHolders := t.keyHolders.insert key ids}
    let mut index : JoinIndex Nat := {through := (← readNat data)}
    for (key, ids) in (← readSets data) do index := {index with byKey := index.byKey.insert key ids}
    for (key, ids) in (← readSets data) do index := {index with byTarget := index.byTarget.insert key ids}
    for (key, ids) in (← readSets data) do index := {index with byScope := index.byScope.insert key ids}
    for (key, ids) in (← readSets data) do index := {index with byOwner := index.byOwner.insert key ids}
    let count ← readNat data
    for _ in [0:count] do index := {index with untasked := index.untasked.insert (← readNat data)}
    return {t with index}
  return decode.run' 0

def encodeOutcome (encode : α → List Nat) (o : Outcome α) : List Nat :=
  o.endedJoins :: o.finished.length :: o.finished ++ encode o.value

def encodeUnit (_ : Unit) : List Nat := []

def encodeReserve : ReserveResult → List Nat
  | .stored => [0]
  | .reserved r => [1, r]
  | .mustJoin r => [2, r]

def encodeNode (n : Node) : List Nat := [n.record, (n.token?.map (· + 1)).getD 0, if n.creation then 1 else 0]

def encodeWitness : Option (Witness Nat Nat) → List Nat
  | none => [0]
  | some (.edge source token? target) => [1, source, (token?.map (· + 1)).getD 0, encodeTarget target]
  | some (.kept token target) => [2, token, encodeTarget target]
  | some (.job record token) => [3, record, token]
  | some (.hold holder held) => [4, holder, held]

def Lake.ReservationTable.CheckKind.code : CheckKind → Nat
  | .fetch => 0
  | .join => 1
  | .joinOwnEdge => 2
  | .hold => 3
  | .publish => 4
  | .all => 5

def encodePlace : WalkPlace → List Nat
  | .life record life => [0, record, life]
  | .node n => 1 :: encodeNode n

/-- A verdict record's whole: its check, join, starts, kind and name, and each position of its judged walk. -/
def encodeVerdict (v : Verdict Nat Nat) : List Nat :=
  [v.check.code, v.join.target, (v.joinId?.map (· + 1)).getD 0, v.start, v.checkedFrom,
    if v.kind == .second then 1 else 0, v.name.length] ++ v.name ++ v.walk.length :: v.walk.flatMap fun p =>
      encodeNode p.node ++ encodePlace p.place ++
        [(p.key?.map (· + 1)).getD 0, if p.joinStep then 1 else 0, if p.checked then 1 else 0] ++ encodeWitness p.step

def encodeCycle : Option (Verdict Nat Nat) → List Nat
  | none => [0]
  | some v => 1 :: encodeVerdict v

def encodeJoin : Except (Verdict Nat Nat) JoinId → List Nat
  | .ok id => [0, id]
  | .error v => 1 :: encodeVerdict v

def encodeHold (h : HoldResult) : List Nat := [h.resumed]

/-- Compares the pure instance's outcome and table after a transition with the runtime instance's. -/
def divergence (outcome : List Nat) (table : ModelTable) (runtimeOutcome : List Nat)
    (runtimeTable : ModelTable) : Option String :=
  let expected := (outcome, encodeTable table, encodeRest table)
  let actual := (runtimeOutcome, encodeTable runtimeTable, encodeRest runtimeTable)
  if expected == actual then none else
    some s!"pure instance outcome={expected.1} table={expected.2.1} rest={expected.2.2}; runtime instance outcome={actual.1} table={actual.2.1} rest={actual.2.2}"

/--
A transition that a step ran through the pure instance from `before`, kept with the same transition
through the runtime instance until `explore` compares the two.
-/
structure Applied where
  name : String
  before : ModelTable
  after : ModelTable
  outcome : List Nat
  runtime : Counted (List Nat)

/-- Reruns the transition through the runtime instance, on fresh cells that hold `before`. -/
def Applied.check (a : Applied) (rehashLosesKey : Bool) (writes : Array Nat) :
    BaseIO (Option String × Array Nat) := do
  let ((outcome, writes), cells) ← ((a.runtime.run writes).run rehashLosesKey).run (← runtimeCells a.before)
  let diverged := (divergence a.outcome a.after outcome (← cells.toTable)).map
    (s!"{a.name} from table={encodeTable a.before} rest={encodeRest a.before}: " ++ ·)
  return (diverged, writes)

/-- A table change that an admitted step queued for the next section that closes the gate (`applyLog`). -/
inductive Pending where
  /-- A record's end: `finishRecordM`, `keepEdgesM` with its tasks' edges as token and key, `suspendRecordJoins`. -/
  | finish (record : Nat) (kept : List (Nat × Nat))
  /-- A hold: `holdM holder holderRecord links [] keep`, each link a held token and its record. -/
  | hold (holder holderRecord : Nat) (links : List (Nat × Nat)) (keep : Bool)
  deriving BEq, Hashable, Repr, Inhabited

/-- A hold family cell: the fields of its `CellSpec`, then the runtime cell's state. -/
structure CellRow where
  key : Nat
  slot : Nat := 0
  inputs : List Nat := []
  inner : List Nat := []
  /--
  A cell with no request: 0 not started, 1 holding its inputs, 2 entering its record, 3 waiting for its record's
  revival, 4 running, 5 ended (`done`), 6 its share released, 7 failed by its hold's cycle error, its release next,
  8 entered into a life that its hold's links do not count with, which its own locked step moves them into next.
  -/
  phase : Nat := 0
  /--
  Its hold's gate phase: 0 none, 1 admitted, 2 refused; 3 and 4 a control's saved read before admission, unmarked and
  marked; 5 a control's inner job committed and not yet published.
  -/
  hold : Nat := 0
  holders : List Nat := []
  mark : Bool := false
  published : Bool := false
  share : Bool := false
  /-- Its record's `lives` that its entry joined, from the entry or from the revival that the entry waited for. -/
  life : Nat := 0
  /-- One more than the `lives` that its hold put its links in; 0 when the hold kept them, its record's work ended. -/
  holdLife : Nat := 0
  /--
  `TaskCell.deadIn` equals the present `holdEpoch`: a check's walk found the cell not counting since the last hold's
  raise, so `countsBy` reads it as not counting without walking its holders. Only a raise clears it.
  -/
  dead : Bool := false
  deriving BEq, Hashable, Repr, Inhabited

/--
The table stays beside its canonical encoding so steps that touch it do not rebuild `HashMap`s on
every transition; `BEq` and `State.memoKey` read only the canonical flat arrays. The steps are pure, so
`log` carries the transitions of the step that made the state to `explore`, which runs in `IO`.
-/
structure State where
  fingerprint : UInt64 := 0
  records : Array RecordRow := #[]
  requests : Array RequestRow := #[]
  edges : Array EdgeRow := #[]
  joins : Array JoinRow := #[]
  facts : Array FactRow := #[]
  trail : Array TrailEdge := #[]
  store : Array Nat := #[]
  tableData : Array Nat := encodeTable ({nextRecord := 0} : ModelTable)
  table : ModelTable := {nextRecord := 0}
  counter : Nat := 0
  lock : Nat := 0
  closed : Bool := false
  admitted : Nat := 0
  /-- The hold family's queued table changes, oldest first; the swept systems queue only finishes (`pending`). -/
  queue : Array Pending := #[]
  cells : Array CellRow := #[]
  /-- The oracle's hold rows, holder cell and held cell, sorted. -/
  holdRows : Array (Nat × Nat) := #[]
  log : Array Applied := #[]
  /--
  Like `log`, carried only to `explore`: the refusals of the step that made the state that named a cycle of the
  naming rule's second kind while a node-simple cycle through a checked element was there to name.
  -/
  secondNames : Nat := 0
  /-- `System.prune`; `BEq` and the memo key leave it out, since every state of a system has the same. -/
  prune : Bool := true
  deriving Inhabited

instance : BEq State where
  beq a b :=
    a.fingerprint == b.fingerprint && a.counter == b.counter && a.lock == b.lock &&
    a.store == b.store && a.records == b.records && a.requests == b.requests &&
    a.edges == b.edges && a.joins == b.joins && a.facts == b.facts && a.trail == b.trail &&
    a.tableData == b.tableData && a.closed == b.closed && a.admitted == b.admitted && a.queue == b.queue &&
    a.cells == b.cells && a.holdRows == b.holdRows

instance : Repr State where
  reprPrec s p := reprPrec (s.records, s.requests, s.edges, s.joins, s.facts, s.trail, s.store, s.counter, s.lock,
    s.closed, s.admitted, s.queue, s.cells, s.holdRows) p

/-- The fields that no exchange of root requests renames, beside `counter`. -/
def gateHash (s : State) : UInt64 :=
  mixHash (hash (s.closed, s.admitted)) <| mixHash (hash s.queue) <| mixHash (hash s.cells) (hash s.holdRows)

def finalizeState (s : State) : State :=
  {s with
    fingerprint := mixHash (hash s.records) <| mixHash (hash s.requests) <|
      mixHash (hash s.edges) <| mixHash (hash s.joins) <| mixHash (hash s.facts) <| mixHash (hash s.trail) <|
      mixHash (hash s.store) <| mixHash (hash s.tableData) <| mixHash (gateHash s) <|
      mixHash (hash s.counter) (hash s.lock)}

partial def putRest (out : ByteArray) (n : Nat) : ByteArray :=
  if n < 8 then out.push n.toUInt8 else putRest (out.push (n % 8 + 8).toUInt8) (n / 8)

/--
A nibble code: 0 to 14 take one nibble, and 15 escapes `n - 15`, written three bits to a nibble from the
low end, each nibble's top bit saying that another follows. Most fields fit one nibble, and the escape keeps
masks, flag words and ids of any size exact. No number's code is a prefix of another's, so a run of codes
splits back into its numbers. The encoders push one nibble per byte; `packKey` packs two to a byte.
-/
def putNat (out : ByteArray) (n : Nat) : ByteArray :=
  if n < 15 then out.push n.toUInt8 else putRest (out.push 15) (n - 15)

/-- A field that its row's mask marks as 0 takes no nibbles. -/
def putSome (out : ByteArray) (n : Nat) : ByteArray := if n == 0 then out else putNat out n

def flag (b : Bool) (bit : Nat) : Nat := if b then bit else 0

def nonzero (n : Nat) (bit : Nat) : Nat := if n == 0 then 0 else bit

@[inline] def putArray (out : ByteArray) (a : Array α) (put : ByteArray → α → ByteArray) : ByteArray :=
  a.foldl put (putNat out a.size)

def RecordRow.encode (out : ByteArray) : RecordRow → ByteArray
  | ⟨key, parent, stack, request, stage, pos, child, cont, contPos, contChild, contShare, contError, contJoins,
      dcont, dcontPos, dcontChild, dcontShare, dcontJoins, count, creationLeft, creationError, jobError, hasJob,
      jobEnded, jobDone, published, finished, live, joinable, settle, debit, fast, pending, lives, parentLife⟩ =>
    let flags := flag contShare 1 + flag dcontShare 2 + flag creationLeft 4 + flag hasJob 8 + flag jobEnded 16 +
      flag jobDone 32 + flag published 64 + flag finished 128 + flag live 256 + flag joinable 512 + flag settle 1024 +
      flag pending 2048
    let mask := nonzero key 1 + nonzero parent 2 + nonzero stack 4 + nonzero request 8 + nonzero pos 16 +
      nonzero child 32 + nonzero contPos 64 + nonzero contChild 128 + nonzero contError 256 + nonzero contJoins 512 +
      nonzero dcontPos 1024 + nonzero dcontChild 2048 + nonzero dcontJoins 4096 + nonzero count 8192 +
      nonzero creationError 16384 + nonzero jobError 32768 + nonzero debit 65536 + nonzero fast 131072 +
      nonzero lives 262144 + nonzero parentLife 524288
    putNat out flags |> (putNat · stage.ctorIdx) |> (putNat · cont.ctorIdx) |> (putNat · dcont.ctorIdx) |>
      (putNat · mask) |> (putSome · key) |> (putSome · parent) |> (putSome · stack) |> (putSome · request) |>
      (putSome · pos) |> (putSome · child) |> (putSome · contPos) |> (putSome · contChild) |>
      (putSome · contError) |> (putSome · contJoins) |> (putSome · dcontPos) |> (putSome · dcontChild) |>
      (putSome · dcontJoins) |> (putSome · count) |> (putSome · creationError) |> (putSome · jobError) |>
      (putSome · debit) |> (putSome · fast) |> (putSome · lives) |> (putSome · parentLife)

def RequestRow.encode (out : ByteArray) : RequestRow → ByteArray
  | ⟨key, stack, owner, kind, awaitJob, pc, target, newCreation, joinId, result, edgeAdded, life⟩ =>
    let flags := flag awaitJob 1 + flag newCreation 2 + flag edgeAdded 4
    let mask := nonzero key 1 + nonzero stack 2 + nonzero owner 4 + nonzero kind 8 + nonzero target 16 +
      nonzero joinId 32 + nonzero result 64 + nonzero life 128
    putNat out flags |> (putNat · pc.ctorIdx) |> (putNat · mask) |> (putSome · key) |> (putSome · stack) |>
      (putSome · owner) |> (putSome · kind) |> (putSome · target) |> (putSome · joinId) |> (putSome · result) |>
      (putSome · life)

def EdgeRow.encode (out : ByteArray) : EdgeRow → ByteArray
  | ⟨source, key, target, kind, present, mark⟩ =>
    putNat out source |> (putNat · key) |> (putNat · target) |> (putNat · kind) |> (putNat · (flag present 1)) |>
      (putNat · mark)

def JoinRow.encode (out : ByteArray) : JoinRow → ByteArray
  | ⟨request, active⟩ => putNat (putNat out request) (flag active 1)

def FactRow.encode (out : ByteArray) : FactRow → ByteArray
  | ⟨request, key, stack, owner, kind, target, life⟩ =>
    putNat out request |> (putNat · key) |> (putNat · stack) |> (putNat · owner) |> (putNat · kind) |>
      (putNat · target) |> (putNat · life)

def TrailEdge.encode (out : ByteArray) : TrailEdge → ByteArray
  | ⟨source, key, target, kind, pos, life⟩ =>
    putNat out source |> (putNat · key) |> (putNat · target) |> (putNat · kind) |> (putNat · pos) |> (putNat · life)

def putList (out : ByteArray) (l : List Nat) : ByteArray := l.foldl putNat (putNat out l.length)

def putPairs (out : ByteArray) (l : List (Nat × Nat)) : ByteArray :=
  l.foldl (fun out (a, b) => putNat (putNat out a) b) (putNat out l.length)

def Pending.encode (out : ByteArray) : Pending → ByteArray
  | .finish record kept => putPairs (putNat (putNat out 0) record) kept
  | .hold holder holderRecord links keep =>
    putNat (putPairs (putNat (putNat (putNat out 1) holder) holderRecord) links) (flag keep 1)

def CellRow.encode (out : ByteArray) : CellRow → ByteArray
  | ⟨key, slot, inputs, inner, phase, hold, holders, mark, published, share, life, holdLife, dead⟩ =>
    putNat out key |> (putNat · slot) |> (putList · inputs) |> (putList · inner) |> (putNat · phase) |>
      (putNat · hold) |> (putList · holders) |>
      (putNat · (flag mark 1 + flag published 2 + flag share 4 + flag dead 8)) |> (putNat · life) |> (putNat · holdLife)

/--
A state's fingerprint in eight bytes, then the fields that `BEq State` compares as nibble codes, two to a
byte (`State.memoKey`).
-/
structure MemoKey where
  bytes : ByteArray

instance : BEq MemoKey := ⟨fun a b => a.bytes == b.bytes⟩

def readU64 (b : ByteArray) (pos : Nat) : UInt64 :=
  (b.get! pos).toUInt64 ||| (b.get! (pos + 1)).toUInt64 <<< 8 ||| (b.get! (pos + 2)).toUInt64 <<< 16 |||
    (b.get! (pos + 3)).toUInt64 <<< 24 ||| (b.get! (pos + 4)).toUInt64 <<< 32 |||
    (b.get! (pos + 5)).toUInt64 <<< 40 ||| (b.get! (pos + 6)).toUInt64 <<< 48 |||
    (b.get! (pos + 7)).toUInt64 <<< 56

def pushU64 (out : ByteArray) (n : UInt64) : ByteArray := Id.run do
  let mut out := out
  for i in [0:8] do out := out.push (n >>> (8 * i).toUInt64).toUInt8
  return out

def writeU64 (b : ByteArray) (pos : Nat) (n : UInt64) : ByteArray := Id.run do
  let mut b := b
  for i in [0:8] do b := b.set! (pos + i) (n >>> (8 * i).toUInt64).toUInt8
  return b

/-- A key's first eight bytes are its state's fingerprint (`State.memoKey`). -/
instance : Hashable MemoKey := ⟨fun k => readU64 k.bytes 0⟩

/--
`nibbles` holds one nibble per byte; the key holds two per byte, the earlier in the low half, and an odd
last nibble leaves the high half of the last byte 0.
-/
def packKey (fingerprint : UInt64) (nibbles : ByteArray) : MemoKey := Id.run do
  let n := nibbles.size
  let mut out := pushU64 (ByteArray.emptyWithCapacity (8 + (n + 1) / 2)) fingerprint
  for i in [0:n / 2] do out := out.push (nibbles.get! (2 * i) ||| nibbles.get! (2 * i + 1) <<< 4)
  if n % 2 == 1 then out := out.push (nibbles.get! (n - 1))
  return ⟨out⟩

/--
Two states must share a key exactly when `BEq State` holds, so the key encodes every field that `BEq`
compares and no other: a compared field left out merges states, and an ignored field put in splits them.
Each array's length precedes its rows and a row's flags and mask precede the fields they cover, so the codes
decode back (`MemoKey.decode`).
-/
def State.memoKey : State → MemoKey
  -- `BEq State` ignores `table` (it compares `tableData`), `log`, `secondNames` and `prune`.
  | ⟨fingerprint, records, requests, edges, joins, facts, trail, store, tableData, _table, counter, lock, closed,
      admitted, queue, cells, holdRows, _log, _secondNames, _prune⟩ =>
    Id.run do
      let mut out := ByteArray.emptyWithCapacity 512
      out := putNat (putNat out counter) lock
      out := putArray out store putNat
      out := putArray out tableData putNat
      out := putArray out records RecordRow.encode
      out := putArray out requests RequestRow.encode
      out := putArray out edges EdgeRow.encode
      out := putArray out joins JoinRow.encode
      out := putArray out facts FactRow.encode
      out := putArray out trail TrailEdge.encode
      out := putNat (putNat out (flag closed 1)) admitted
      out := putArray out queue Pending.encode
      out := putArray out cells CellRow.encode
      out := putArray out holdRows fun out (h, c) => putNat (putNat out h) c
      return packKey fingerprint out

/-- The fields that `BEq State` compares, as `MemoKey.decode` reads them back. -/
structure KeyFields where
  fingerprint : UInt64
  counter : Nat
  lock : Nat
  store : Array Nat
  tableData : Array Nat
  records : Array RecordRow
  requests : Array RequestRow
  edges : Array EdgeRow
  joins : Array JoinRow
  facts : Array FactRow
  trail : Array TrailEdge
  closed : Bool
  admitted : Nat
  queue : Array Pending
  cells : Array CellRow
  holdRows : Array (Nat × Nat)
  deriving BEq, Repr

def State.keyFields (s : State) : KeyFields :=
  {fingerprint := s.fingerprint, counter := s.counter, lock := s.lock, store := s.store, tableData := s.tableData,
   records := s.records, requests := s.requests, edges := s.edges, joins := s.joins, facts := s.facts,
   trail := s.trail, closed := s.closed, admitted := s.admitted, queue := s.queue, cells := s.cells,
   holdRows := s.holdRows}

/-- The nibble at `pos` among the codes after a key's fingerprint (`packKey`). -/
@[inline] def nibbleAt (b : ByteArray) (pos : Nat) : Nat :=
  let byte := b.get! (8 + pos / 2)
  (if pos % 2 == 0 then byte &&& 15 else byte >>> 4).toNat

partial def readRestAt (b : ByteArray) (pos shift acc : Nat) : Nat × Nat :=
  let nibble := nibbleAt b pos
  let acc := acc + nibble % 8 * 2 ^ shift
  if nibble < 8 then (acc, pos + 1) else readRestAt b (pos + 1) (shift + 3) acc

@[inline] def readCodeAt (b : ByteArray) (pos : Nat) : Nat × Nat :=
  let nibble := nibbleAt b pos
  if nibble < 15 then (nibble, pos + 1) else
    let (rest, pos) := readRestAt b (pos + 1) 0 0
    (rest + 15, pos)

@[inline] def readCode (b : ByteArray) : StateM Nat Nat := modifyGet fun pos => readCodeAt b pos

@[inline] def readSome (b : ByteArray) (mask bit : Nat) : StateM Nat Nat :=
  if mask / bit % 2 == 1 then readCode b else pure 0

@[inline] def bitSet (n bit : Nat) : Bool := n / bit % 2 == 1

@[inline] def readArray (b : ByteArray) (read : StateM Nat α) : StateM Nat (Array α) := do
  let n ← readCode b
  let mut out : Array α := #[]
  for _ in [0:n] do out := out.push (← read)
  return out

/-- Indexed by `ctorIdx`, which the encoders write. -/
def stages : Array Stage := #[.reserved, .creating, .inserted, .success, .aborting, .failure]

def conts : Array Cont := #[.absent, .ready, .busy, .finishing, .ended, .done]

def pcs : Array PC := #[.read, .miss, .counter, .check, .creating, .joinCons, .joinScan, .promise, .endJoin, .waiting,
  .earlyRelease, .done, .edge, .mark, .drain]

def RecordRow.decode (b : ByteArray) : StateM Nat RecordRow := do
  let flags ← readCode b
  let stage := stages[(← readCode b)]!
  let cont := conts[(← readCode b)]!
  let dcont := conts[(← readCode b)]!
  let mask ← readCode b
  let key ← readSome b mask 1
  let parent ← readSome b mask 2
  let stack ← readSome b mask 4
  let request ← readSome b mask 8
  let pos ← readSome b mask 16
  let child ← readSome b mask 32
  let contPos ← readSome b mask 64
  let contChild ← readSome b mask 128
  let contError ← readSome b mask 256
  let contJoins ← readSome b mask 512
  let dcontPos ← readSome b mask 1024
  let dcontChild ← readSome b mask 2048
  let dcontJoins ← readSome b mask 4096
  let count ← readSome b mask 8192
  let creationError ← readSome b mask 16384
  let jobError ← readSome b mask 32768
  let debit ← readSome b mask 65536
  let fast ← readSome b mask 131072
  let lives ← readSome b mask 262144
  let parentLife ← readSome b mask 524288
  return ⟨key, parent, stack, request, stage, pos, child, cont, contPos, contChild, bitSet flags 1, contError,
    contJoins, dcont, dcontPos, dcontChild, bitSet flags 2, dcontJoins, count, bitSet flags 4, creationError, jobError,
    bitSet flags 8, bitSet flags 16, bitSet flags 32, bitSet flags 64, bitSet flags 128, bitSet flags 256,
    bitSet flags 512, bitSet flags 1024, debit, fast, bitSet flags 2048, lives, parentLife⟩

def RequestRow.decode (b : ByteArray) : StateM Nat RequestRow := do
  let flags ← readCode b
  let pc := pcs[(← readCode b)]!
  let mask ← readCode b
  let key ← readSome b mask 1
  let stack ← readSome b mask 2
  let owner ← readSome b mask 4
  let kind ← readSome b mask 8
  let target ← readSome b mask 16
  let joinId ← readSome b mask 32
  let result ← readSome b mask 64
  let life ← readSome b mask 128
  return ⟨key, stack, owner, kind, bitSet flags 1, pc, target, bitSet flags 2, joinId, result, bitSet flags 4, life⟩

def EdgeRow.decode (b : ByteArray) : StateM Nat EdgeRow := do
  let source ← readCode b
  let key ← readCode b
  let target ← readCode b
  let kind ← readCode b
  let present ← readCode b
  let mark ← readCode b
  return ⟨source, key, target, kind, present == 1, mark⟩

def JoinRow.decode (b : ByteArray) : StateM Nat JoinRow := do
  let request ← readCode b
  let active ← readCode b
  return ⟨request, active == 1⟩

def FactRow.decode (b : ByteArray) : StateM Nat FactRow := do
  let request ← readCode b
  let key ← readCode b
  let stack ← readCode b
  let owner ← readCode b
  let kind ← readCode b
  let target ← readCode b
  let life ← readCode b
  return ⟨request, key, stack, owner, kind, target, life⟩

def TrailEdge.decode (b : ByteArray) : StateM Nat TrailEdge := do
  let source ← readCode b
  let key ← readCode b
  let target ← readCode b
  let kind ← readCode b
  let pos ← readCode b
  let life ← readCode b
  return ⟨source, key, target, kind, pos, life⟩

def readList (b : ByteArray) : StateM Nat (List Nat) := do
  let ids ← readArray b (readCode b)
  return ids.toList

def readPair (b : ByteArray) : StateM Nat (Nat × Nat) := do
  let first ← readCode b
  let second ← readCode b
  return (first, second)

def Pending.decode (b : ByteArray) : StateM Nat Pending := do
  let tag ← readCode b
  let a ← readCode b
  if tag == 0 then
    let kept ← readArray b (readPair b)
    return .finish a kept.toList
  let holderRecord ← readCode b
  let links ← readArray b (readPair b)
  let keep ← readCode b
  return .hold a holderRecord links.toList (bitSet keep 1)

def CellRow.decode (b : ByteArray) : StateM Nat CellRow := do
  let key ← readCode b
  let slot ← readCode b
  let inputs ← readList b
  let inner ← readList b
  let phase ← readCode b
  let hold ← readCode b
  let holders ← readList b
  let flags ← readCode b
  let life ← readCode b
  let holdLife ← readCode b
  return ⟨key, slot, inputs, inner, phase, hold, holders, bitSet flags 1, bitSet flags 2, bitSet flags 4, life,
    holdLife, bitSet flags 8⟩

/--
The fields a key encodes, read in `State.memoKey`'s order; `none` when nibbles are left over other than an
odd last one's padding.
-/
def MemoKey.decode (k : MemoKey) : Option KeyFields :=
  let b := k.bytes
  let read : StateM Nat KeyFields := do
    let counter ← readCode b
    let lock ← readCode b
    let store ← readArray b (readCode b)
    let tableData ← readArray b (readCode b)
    let records ← readArray b (RecordRow.decode b)
    let requests ← readArray b (RequestRow.decode b)
    let edges ← readArray b (EdgeRow.decode b)
    let joins ← readArray b (JoinRow.decode b)
    let facts ← readArray b (FactRow.decode b)
    let trail ← readArray b (TrailEdge.decode b)
    let closed := (← readCode b) == 1
    let admitted ← readCode b
    let queue ← readArray b (Pending.decode b)
    let cells ← readArray b (CellRow.decode b)
    let holdRows ← readArray b (readPair b)
    return {
      fingerprint := readU64 b 0, counter, lock, store, tableData, records, requests, edges, joins, facts, trail,
      closed, admitted, queue, cells, holdRows}
  let (fields, pos) := Id.run (read.run 0)
  let nibbles := 2 * (b.size - 8)
  if pos == nibbles || (pos + 1 == nibbles && nibbleAt b pos == 0) then some fields else none

/-- The eight 7-bit groups of `word`, each with its top bit set: the leading bytes of a longer LEB128 number. -/
def putWord (out : ByteArray) (word : Nat) : ByteArray := Id.run do
  let mut out := out
  for i in [0:8] do out := out.push ((word >>> (7 * i)) % 128 + 128).toUInt8
  return out

/--
LEB128: a byte's top bit says that another byte of the same number follows. A number from 2^56 up goes 56 bits
at a time, so that a path count above 2^63 costs a few `Nat` operations rather than two per byte.
-/
partial def putLEB (out : ByteArray) (n : Nat) : ByteArray :=
  if n < 128 then out.push n.toUInt8
  else if n < 2 ^ 56 then putLEB (out.push (n % 128 + 128).toUInt8) (n / 128)
  else putLEB (putWord out (n % 2 ^ 56)) (n >>> 56)

/-- Up to eight LEB128 bytes from `pos` as one number: it, the position after it, and whether more bytes follow. -/
partial def lebWord (b : ByteArray) (pos i word : Nat) : Nat × Nat × Bool :=
  let byte := (b.get! pos).toNat
  let word := word + ((byte % 128) <<< (7 * i))
  if byte < 128 then (word, pos + 1, false)
  else if i == 7 then (word, pos + 1, true)
  else lebWord b (pos + 1) (i + 1) word

/-- The LEB128 number at `pos` and the position after it, read 56 bits at a time as `putLEB` writes them. -/
partial def readLEBAt (b : ByteArray) (pos shift acc : Nat) : Nat × Nat :=
  let (word, pos, more) := lebWord b pos 0 0
  let acc := acc ||| (word <<< shift)
  if more then readLEBAt b pos (shift + 56) acc else (acc, pos)

def zeroBlock : ByteArray := ⟨Array.replicate 4096 0⟩

/-- Pads with zero bytes to size `n` a block at a time, since an `Array UInt8` would take 8 bytes per byte. -/
partial def padZeros (out : ByteArray) (n : Nat) : ByteArray :=
  if out.size ≥ n then out
  else padZeros (zeroBlock.copySlice 0 out out.size (min zeroBlock.size (n - out.size))) n

def zeroSlots (bits : Nat) : ByteArray := padZeros (.emptyWithCapacity (16 * 2 ^ bits)) (16 * 2 ^ bits)

/--
The home slot of fingerprint `fp` among `2 ^ bits`: the high bits of a product, which depend on every bit of
`fp`, so that fingerprints that differ only in high bits do not pile up in one run of slots.
-/
def homeSlot (bits : Nat) (fp : UInt64) : Nat :=
  ((fp * 0x9E3779B97F4A7C15) >>> (64 - bits).toUInt64).toNat

partial def sameBytes (a : ByteArray) (i : Nat) (b : ByteArray) (j n : Nat) : Bool :=
  if n == 0 then true
  else if a.get! i != b.get! j then false
  else sameBytes a (i + 1) b (j + 1) (n - 1)

/--
`explore`'s visited set. Each key goes into chunks of `chunkBytes` as the length of its codes, the codes after its
fingerprint, then its path count, both numbers LEB128, since in an `Array Nat` a count above 2^63 would be an
object of its own. A key that does not fit starts a new chunk, so no growth copies keys. Each of the `2 ^ bits`
slots holds a fingerprint, then 1 + its key's place (0 when empty): the chunk's index times `chunkBytes` plus the
offset. Slots are raw bytes, since an `Array UInt64` boxes its elements; growth rehashes only them.
-/
structure Memo where
  slots : ByteArray := zeroSlots 4
  bits : Nat := 4
  size : Nat := 0
  chunks : Array ByteArray := #[]
  chunkBytes : Nat := 1048576

/-- The path count of the key at `place` when its codes are those of `k`. -/
def Memo.countAt (m : Memo) (place : Nat) (k : ByteArray) : Option Nat :=
  let chunk := m.chunks[place / m.chunkBytes]!
  let (length, pos) := readLEBAt chunk (place % m.chunkBytes) 0 0
  if length + 8 == k.size && sameBytes chunk pos k 8 length then some (readLEBAt chunk (pos + length) 0 0).1
  else none

/-- From `slot` on, the slot that holds key `k` of fingerprint `fp` with its path count, or else the first empty slot. -/
partial def Memo.probe (m : Memo) (fp : UInt64) (k : ByteArray) (slot : Nat) : Nat × Option Nat :=
  let place := readU64 m.slots (16 * slot + 8)
  if place == 0 then (slot, none)
  else
    let found? := if readU64 m.slots (16 * slot) == fp then m.countAt (place.toNat - 1) k else none
    match found? with
    | some n => (slot, some n)
    | none => m.probe fp k ((slot + 1) % 2 ^ m.bits)

def Memo.find? (m : Memo) (k : MemoKey) : Option Nat :=
  let fp := readU64 k.bytes 0
  (m.probe fp k.bytes (homeSlot m.bits fp)).2

partial def freeSlot (slots : ByteArray) (slot : Nat) : Nat :=
  if readU64 slots (16 * slot + 8) == 0 then slot else freeSlot slots ((slot + 1) % (slots.size / 16))

/-- Moves the occupied slots of `old` from `i` on into `slots`, which has `2 ^ bits` slots. -/
partial def rehash (old : ByteArray) (bits i : Nat) (slots : ByteArray) : ByteArray :=
  if 16 * i ≥ old.size then slots
  else
    let place := readU64 old (16 * i + 8)
    if place == 0 then rehash old bits (i + 1) slots
    else
      let fp := readU64 old (16 * i)
      let slot := freeSlot slots (homeSlot bits fp)
      rehash old bits (i + 1) (writeU64 (writeU64 slots (16 * slot) fp) (16 * slot + 8) place)

def Memo.grow : Memo → Memo
  | ⟨slots, bits, size, chunks, chunkBytes⟩ =>
    ⟨rehash slots (bits + 1) 0 (zeroSlots (bits + 1)), bits + 1, size, chunks, chunkBytes⟩

/--
Inserts `k` with path count `n`; a key already present gets a new record, which its slot then names. The table
is taken apart before any write so that each array stays unshared and is written in place.
-/
def Memo.insert (m : Memo) (k : MemoKey) (n : Nat) : Memo :=
  let m := if 4 * (m.size + 1) > 3 * 2 ^ m.bits then m.grow else m
  let fp := readU64 k.bytes 0
  let (slot, found?) := m.probe fp k.bytes (homeSlot m.bits fp)
  match m with
  | ⟨slots, bits, size, chunks, chunkBytes⟩ =>
    let length := k.bytes.size - 8
    let header := putLEB (.emptyWithCapacity 16) length
    let count := putLEB (.emptyWithCapacity 16) n
    let need := header.size + length + count.size
    let chunks := if chunks.size > 0 && chunks[chunks.size - 1]!.size + need ≤ chunkBytes then chunks
      else chunks.push (.emptyWithCapacity (max chunkBytes need))
    let last := chunks.size - 1
    let place := last * chunkBytes + chunks[last]!.size
    let chunks := chunks.modify last fun chunk =>
      let chunk := header.copySlice 0 chunk chunk.size header.size
      let chunk := k.bytes.copySlice 8 chunk chunk.size length
      count.copySlice 0 chunk chunk.size count.size
    let slots := writeU64 (writeU64 slots (16 * slot) fp) (16 * slot + 8) (place.toUInt64 + 1)
    ⟨slots, bits, if found?.isSome then size else size + 1, chunks, chunkBytes⟩

structure Impl where
  name : String := "repaired"
  old : Bool := false
  releaseJoins : Bool := false
  releaseKeys : Bool := false
  omitEarly : Bool := false
  retain : Bool := false
  publishFailure : Bool := true
  retainFailure : Bool := false
  onlyWithJoin : Bool := false
  mapEnded : Bool := false
  doubleFinish : Bool := false
  ignoreCount : Bool := false
  aggregateScope : Bool := false
  countOnlyEnd : Bool := false
  allStackKeys : Bool := false
  earlyShare : Bool := false
  attemptsAsKeys : Bool := false
  extraKey : Bool := false
  swapKey : Bool := false
  /-- A name goes round its cycle twice, so each key repeats at one node and every key pair stays a step. -/
  repeatKey : Bool := false
  lostRetire : Bool := false
  countPending : Bool := false
  edgeKept : Bool := false
  /-- The settle's admission reads the closed bit, and a later step counts it without reading it again. -/
  splitAdmit : Bool := false
  /-- A join takes the lock without closing the gate, and closes it only in the step after its drain. -/
  closeAfterDrain : Bool := false
  /-- A join's drain does not wait for the admitted steps. -/
  noDrain : Bool := false
  /-- A join's drain applies no queued finish. -/
  noApply : Bool := false
  /-- The settle's claim leaves the gate before it queues its finish, which a later step queues. -/
  endBeforePush : Bool := false
  /-- No step reopens the gate. -/
  noReopen : Bool := false
  /-- Every locked step reopens the gate, whatever the counter. -/
  reopenEarly : Bool := false
  /-- An admitted settle never claims. -/
  startNeverEnds : Bool := false
  /-- A refused settle never takes the lock. -/
  refusedLost : Bool := false
  /-- A join's counter share falls at the end of its scan, not when its joining work ends. -/
  debitAtScan : Bool := false
  /-- A locked hold or inner job neither closes the gate nor waits for the admitted steps. -/
  markNoClose : Bool := false
  /-- A hold reads the held cells' marks before its admission, which decides on that read. -/
  markReadBeforeAdmit : Bool := false
  /-- A locked hold that revives a join applies the queue after its resume and before its holder lists. -/
  applyInsideHold : Bool := false
  /-- A revival neither closes the gate nor waits for the admitted steps nor applies the queue. -/
  revivalNoClose : Bool := false
  /-- The apply takes each queued hold off the queue without its `holdM`. -/
  dropHoldEntry : Bool := false
  /-- A join marks its task and that task's holders in its reservation step, before its drain's wait and apply. -/
  markBeforeDrain : Bool := false
  /-- An admitted inner job publishes its inner job in a step of its own after its commit's leave. -/
  publishAfterLeave : Bool := false
  /-- A holder's move of its links into the life it entered has no check after it. -/
  reviveNoSearch : Bool := false
  /-- A record counts while its life is unfinished, after its work ended: `jobEnded` reads every job as running. -/
  countByLife : Bool := false
  /-- A record counts only while its job runs or from a revival: the work of a task entered into its life does not. -/
  countByJob : Bool := false
  /-- A join's stack edges count by their key, from any record of it in any life. -/
  stackAcrossLives : Bool := false
  /-- A join's stack edges never count: its joins take no stamps, so only its joined key and holder keys close. -/
  noStackKeys : Bool := false
  /-- A join stamps its stack records with their lives at the join, not with the lives that made its stack edges. -/
  stampAtJoin : Bool := false
  /-- A holder key counts by its key, through any life of its record that counts. -/
  holderAcrossLives : Bool := false
  /-- A holder's entry leaves its hold's links in the life they counted with: no `reviveLinksM`. -/
  keptLinksStay : Bool := false
  /--
  The settle that revives a record moves the links of the waiting holders that it admits and runs their hold's check;
  a holder's own section after its entry moves and checks nothing.
  -/
  holdCheckInSettle : Bool := false
  /-- A hold's check reports a cycle that passes no link that the hold made count. -/
  holdForeignCycle : Bool := false
  /-- A hold's check skips other fetches' pending edges. -/
  holdSkipsPending : Bool := false
  /-- A fetch's check also skips settled edges: every edge but its own. -/
  fetchSkipsSettled : Bool := false
  /-- The runtime table's rehash of its key cells loses a bucket (`keyWrite`). -/
  rehashLosesKey : Bool := false
  /-- A split check's recheck in `revalidate` reads what its search read, so that it finds every witness present. -/
  noSecondRead : Bool := false
  /-- `holdAdmitted` raises the epoch before it lists the holder on the held cells. -/
  epochFirst : Bool := false
  /-- Property 7 also holds inside an admitted hold's commit, between its two writes. -/
  strictEpoch : Bool := false
  /-- `none` checks every property; a control checks the one it must fail. -/
  propertyOnly : Option Nat := none
  deriving Repr

def repaired : Impl := {}

def checking (impl : Impl) (property : Nat) : Bool :=
  impl.propertyOnly.all (· == property)

def controls : Array (Impl × String × List Nat) := #[
  ({name := "old-lookup-create-insert", old := true}, "oneCreation", [1]),
  ({name := "joins-end-with-reserved-creation", releaseJoins := true}, "shape4", [2, 3]),
  ({name := "key-edges-end-with-creation", releaseKeys := true}, "shape5", [3]),
  ({name := "key-edges-end-with-creation", releaseKeys := true}, "shape2", [3]),
  ({name := "omit-continuation-during-creation", omitEarly := true}, "shape6", [3]),
  ({name := "edges-until-build-end", retain := true}, "joinerEnds", [3]),
  ({name := "failure-never-published", publishFailure := false}, "failShared", [2]),
  ({name := "failed-reservation-retained", retainFailure := true}, "failShared", [4]),
  ({name := "fetch-edges-only-with-live-join", onlyWithJoin := true}, "cycleAfterCreation", [3]),
  ({name := "ended-only-at-finish-map", mapEnded := true}, "finishMapOrder", [3]),
  ({name := "ignore-started-work-count", ignoreCount := true}, "endedChild", [3]),
  ({name := "joins-kept-while-record-live", aggregateScope := true}, "siblingJoin", [3]),
  ({name := "joins-kept-while-record-live", aggregateScope := true}, "siblingJoinTwoRoots", [3]),
  ({name := "job-end-read-through-count", countOnlyEnd := true}, "jobEndedLag", [3]),
  ({name := "every-stack-key-counts", allStackKeys := true}, "outerEnded", [3]),
  ({name := "no-stack-key-counts", noStackKeys := true}, "outerEnded", [3]),
  ({name := "release-before-inner-await", earlyShare := true}, "boundWork", [3]),
  ({name := "attempts-in-place-of-keys", attemptsAsKeys := true}, "retryAlias", [3]),
  ({name := "attempts-in-place-of-keys", attemptsAsKeys := true}, "cycleAfterCreation", [3]),
  ({name := "extraKey", extraKey := true}, "doubleFinish", [3]),
  ({name := "extraKey", extraKey := true}, "siblingJoinTwoRoots", [3]),
  ({name := "swapKey", swapKey := true}, "doubleFinish", [3]),
  ({name := "swapKey", swapKey := true}, "siblingJoinTwoRoots", [3]),
  ({name := "repeatKey", repeatKey := true}, "doubleFinish", [3]),
  ({name := "repeatKey", repeatKey := true}, "siblingJoinTwoRoots", [3]),
  ({name := "lostRetire", lostRetire := true}, "oneCreation", [6]),
  ({name := "count-pending", countPending := true}, "reentry", [3]),
  ({name := "edge-kept", edgeKept := true}, "reentry", [3]),
  ({name := "count-pending", countPending := true}, "reNoRoot2", [3]),
  ({name := "edge-kept", edgeKept := true}, "reNoRoot2", [3]),
  ({name := "splitAdmit", splitAdmit := true}, "outerEnded", [0]),
  ({name := "closeAfterDrain", closeAfterDrain := true}, "outerEnded", [0]),
  ({name := "noDrain", noDrain := true}, "outerEnded", [0]),
  ({name := "noApply", noApply := true}, "outerEnded", [0]),
  ({name := "endBeforePush", endBeforePush := true}, "outerEnded", [0]),
  ({name := "noReopen", noReopen := true}, "outerEnded", [0]),
  ({name := "reopenEarly", reopenEarly := true}, "outerEnded", [0]),
  ({name := "startNeverEnds", startNeverEnds := true}, "oneCreation", [2]),
  ({name := "refusedLost", refusedLost := true}, "oneCreation", [6]),
  ({name := "debitAtScan", debitAtScan := true}, "shape4", [3]),
  ({name := "markNoClose", markNoClose := true}, "holdMarkKey0", [3]),
  ({name := "markReadBeforeAdmit", markReadBeforeAdmit := true}, "holdReadMark", [3]),
  ({name := "markReadBeforeAdmit", markReadBeforeAdmit := true}, "holdRevive", [3]),
  ({name := "markBeforeDrain", markBeforeDrain := true}, "holdDrainMark", [3]),
  ({name := "applyInsideHold", applyInsideHold := true}, "holdRevive", [3]),
  ({name := "revivalNoClose", revivalNoClose := true}, "holdKey", [3]),
  ({name := "dropHoldEntry", dropHoldEntry := true}, "holdKey", [3]),
  ({name := "reviveNoSearch", reviveNoSearch := true}, "holdRevive", [3]),
  ({name := "stackAcrossLives", stackAcrossLives := true}, "holdRelive", [3]),
  ({name := "stampAtJoin", stampAtJoin := true}, "holdRelive", [3]),
  ({name := "holderAcrossLives", holderAcrossLives := true}, "holdOtherRevive", [3]),
  ({name := "countByLife", countByLife := true}, "holdRevive", [3]),
  ({name := "countByJob", countByJob := true}, "holdMark", [3]),
  ({name := "keptLinksStay", keptLinksStay := true}, "holdKey", [3]),
  ({name := "keptLinksStay", keptLinksStay := true}, "holdOtherRevive", [3]),
  ({name := "holdCheckInSettle", holdCheckInSettle := true}, "holdOtherRevive", [3]),
  ({name := "holdForeignCycle", holdForeignCycle := true}, "holdMark", [3]),
  ({name := "holdSkipsPending", holdSkipsPending := true}, "holdKey", [3]),
  -- No control drops a locked hold's search for kept links: the hold searches whenever a join counts, and rule 1 in
  -- the table reads the held cells' kept links through its traversal, which a matrix row mutates in the runtime.
  ({name := "fetchSkipsSettled", fetchSkipsSettled := true}, "shape3", [3]),
  ({name := "rehashLosesKey", rehashLosesKey := true}, "differentKeys", [5]),
  ({name := "noSecondRead", noSecondRead := true}, "joinerEndsSplit", [3]),
  ({name := "epochBeforeHolderLists", epochFirst := true}, "epochHold", [7, 3])]

/--
Controls that run for their outcome only. No system can fail the first: an inner job published after its leave
shows only through a job's closure, and no system's records carry job tokens. The second shows the head's own window:
a cell marked before an admitted hold lists its holder reads as not counting until that hold's raise.
-/
def contextControls : Array (Impl × String) :=
  #[({name := "publishAfterLeave", publishAfterLeave := true}, "holdMark"),
    ({name := "epochInsideCommit", strictEpoch := true}, "epochHold")]

partial def stackValues (base code : Nat) : List Nat :=
  if code == 0 then [] else (code % base - 1) :: stackValues base (code / base)

def stackOf (s : State) (q : RequestRow) : List Nat :=
  q.key :: stackValues (s.store.size + 1) q.stack

def creationRunning (r : RecordRow) : Bool := r.stage == .reserved || r.stage == .creating

def contLive (r : RecordRow) : Bool := r.cont != .absent && r.cont != .ended && r.cont != .done

def dcontLive (r : RecordRow) : Bool := r.dcont != .absent && r.dcont != .ended && r.dcont != .done

def ownLive (r : RecordRow) : Bool := creationRunning r || (r.hasJob && !r.jobEnded)

def State.family (s : State) : Bool := !s.cells.isEmpty

/-- The record of `key`: the hold family's systems make one per key. -/
def recordOf? (s : State) (key : Nat) : Option Nat := s.records.findIdx? (·.key == key)

/-- A continuation cell's task, once its record exists. -/
def cellCont? (s : State) (c : CellRow) : Option Cont :=
  (recordOf? s c.key).map fun r => if c.slot == 3 then s.records[r]!.dcont else s.records[r]!.cont

/-- `TaskCell.new` has registered the cell: a continuation once spawned, another cell at its start. -/
def cellStarted (s : State) (c : CellRow) : Bool :=
  if c.slot >= 2 then (cellCont? s c).any (· != .absent) else c.phase != 0

/-- `TaskCell.done`. -/
def cellDone (s : State) (c : CellRow) : Bool :=
  if c.slot >= 2 then (cellCont? s c).any fun t => t == .ended || t == .done else c.phase == 5 || c.phase == 6

/--
The cell's task runs, as `TaskCell.done` is false: a continuation's task, or another cell from its start to its end.
A holder counts from its start, since it holds its inputs before it enters its record.
-/
def cellRuns (s : State) (c : CellRow) : Bool :=
  if c.slot >= 2 then (cellCont? s c).any fun t => t != .absent && t != .ended && t != .done
  else c.phase != 0 && !cellDone s c

/-- The least set that holds `live` and each cell that one in it holds by a pair (holder, held) of `pairs`. -/
partial def holdClosure (pairs : Array (Nat × Nat)) (live : Array Bool) : Array Bool :=
  let next := pairs.foldl (fun l (h, c) => if l[h]! && !l[c]! then l.set! c true else l) live
  if next == live then live else holdClosure pairs next

/-- The holder lists as pairs (holder, held), without the pairs into a cell marked `dead` when `memo`. -/
def holderPairs (s : State) (memo : Bool) : Array (Nat × Nat) :=
  (Array.range s.cells.size).foldl (init := (#[] : Array (Nat × Nat))) fun ps i =>
    if memo && s.cells[i]!.dead then ps else s.cells[i]!.holders.foldl (fun ps h => ps.push (h, i)) ps

/-- The hold rule on the holder lists alone, as if no walk had marked a cell. -/
def listCounts (s : State) : Array Bool :=
  holdClosure (holderPairs s false) (s.cells.map fun c => cellStarted s c && !cellDone s c)

/--
`TaskCell.countsBy`: a cell counts while its task runs or a cell that counts holds it, by the holder lists. A cell
marked `dead` does not count, and no walk passes it to the cells above.
-/
def cellCounts (s : State) : Array Bool :=
  holdClosure (holderPairs s true) (s.cells.map fun c => cellStarted s c && !cellDone s c)

/-- The cells that `countsLoop` walks from `todo` up the holder lists, each once; a marked cell stops the walk. -/
partial def walkedCells (s : State) (seen : List Nat) : List Nat → List Nat
  | [] => seen
  | i :: rest =>
    if seen.contains i || s.cells[i]!.dead then walkedCells s seen rest
    else walkedCells s (i :: seen) (s.cells[i]!.holders ++ rest)

/--
The oracle's task liveness: a cell's own work runs or a live cell holds it by a hold row. It reads no holder
list, mark or table link, so it shares nothing with the walks it checks.
-/
def oracleCellLive (s : State) : Array Bool := holdClosure s.holdRows (s.cells.map (cellRuns s))

/-- Whether the oracle finds `key`'s continuation task `slot` live, by its own work or a live holder. -/
def taskLive (s : State) (key slot : Nat) : Bool :=
  s.family && (oracleCellLive s).toList.zipIdx.any fun (live, i) =>
    live && s.cells[i]!.key == key && s.cells[i]!.slot == slot

/--
A cell with no request keeps its record's work live from its entry into the record's life to its share's release. A
held task does not: its edges and joins count from its holders' keys instead.
-/
def keptWork (s : State) (key : Nat) : Bool :=
  s.family && s.cells.any fun c => c.key == key && c.slot == 0 && c.share && c.phase != 3

/-- The cell of `record`'s continuation task `kind`, where the hold family gives it one. -/
def contCell? (s : State) (record kind : Nat) : Option Nat :=
  s.records[record]?.bind fun r => s.cells.findIdx? fun c => c.slot == kind && c.key == r.key

/-- The tokens of cells with no request, apart from the continuations' `taskToken`s. -/
def cellBase : Nat := 1000

def cellToken? (s : State) (i : Nat) : Option Nat := do
  let c ← s.cells[i]?
  let r ← recordOf? s c.key
  return if c.slot >= 2 then 2 * r + c.slot else cellBase + i

/--
A record's work runs: its creation, job or continuations, or in the hold family a cell that keeps it. A continuation's
work runs until its task gives back its share (`releaseCont`), after the task's end, as a cell's does; the joins and
edges that the task made end with the task (`contLive`).
-/
def actualLive (s : State) (r : RecordRow) : Bool :=
  !r.creationLeft || (r.hasJob && !r.jobEnded) || (r.cont != .absent && r.cont != .done) ||
    (r.dcont != .absent && r.dcont != .done) || keptWork s r.key

def keyLive (s : State) (key : Nat) : Bool :=
  s.records.any fun r => r.key == key && actualLive s r

/--
The records that made `q`'s stack edges, each with the life that made its edge: the owner in the life that made the
request, then each record's parent in the life that reserved that record.
-/
def stackRecords (s : State) (q : RequestRow) : List (Nat × Nat) := Id.run do
  if q.owner == 0 then return []
  let mut out : Array (Nat × Nat) := #[]
  let mut r := q.owner - 1
  let mut life := q.life
  for _ in [0:s.records.size] do
    let some row := s.records[r]? | break
    out := out.push (r, life)
    if row.parent == 0 then break
    life := row.parentLife
    r := row.parent - 1
  return out.toList

/-- Whether record `r`'s edge made in `life` counts: `r` is still in that life and its work runs. -/
def lifeLive (s : State) (r life : Nat) : Bool := s.records[r]!.lives == life && actualLive s s.records[r]!

/-- The reserved key, then each stack key whose edge counts: through the record and life that made it. -/
def oracleStack (s : State) (q : RequestRow) : List Nat :=
  q.key :: ((stackRecords s q).filter fun (r, life) => s.records[r]!.key != q.key && lifeLive s r life).map
    (s.records[·.1]!.key)

/--
Whether holder cell `i`'s key counts: its links count with the life that its hold put them in until its entry, then,
once its own step moved them (phase 8 to 4), with the life that its entry joined; only while that life is present and
its work runs.
-/
def holderCounts (s : State) (i : Nat) : Bool :=
  let c := s.cells[i]!
  match recordOf? s c.key with
  | none => false
  | some r =>
    let life := if c.phase == 8 then 0 else if c.phase >= 4 then c.life + 1 else c.holdLife
    life == s.records[r]!.lives + 1 && actualLive s s.records[r]!

/-- The cells below `todo` through hold rows, each once: a live holder makes every cell that it holds live. -/
partial def heldBelow (rows : Array (Nat × Nat)) (seen : List Nat) : List Nat → List Nat
  | [] => seen
  | i :: rest =>
    let next := rows.toList.filterMap fun (h, d) => if h == i && !seen.contains d then some d else none
    heldBelow rows (seen ++ next) (next ++ rest)

/--
The continuation tasks that live cells of `key` hold through chains of holds, each as its record and kind: while held,
their edges also count from `key`.
-/
def heldTasks (s : State) (live : Array Bool) (key : Nat) : List (Nat × Nat) :=
  let tops := (List.range s.cells.size).filter fun i => live[i]! && s.cells[i]!.key == key && holderCounts s i
  (heldBelow s.holdRows [] tops).filterMap fun d =>
    let c := s.cells[d]!
    if c.slot < 2 then none else (recordOf? s c.key).map (·, c.slot)

/-- The chains of holds above cell `i` that count, each from the nearest holder up: a hold counts while its holder is live. -/
partial def holdChains (s : State) (live : Array Bool) (visited : List Nat) (i : Nat) : List (List Nat) :=
  s.holdRows.toList.foldr (init := []) fun (h, d) chains =>
    if d != i || !live[h]! || visited.contains h then chains
    else match holdChains s live (h :: visited) h with
      | [] => [h] :: chains
      | above => above.map (h :: ·) ++ chains

/--
A join's chains as key lists from its reserved key outward, each key whose edge does not count left out so that its
neighbours meet: its stack chain, and in the hold family a hold chain for each chain of holds above its task, from the
joining work's key up through each holder's key that counts.
-/
def joinChains (s : State) (q : RequestRow) : List (List Nat) :=
  let stack := oracleStack s q
  if !s.family || q.owner == 0 || q.kind < 2 then [stack] else
  match contCell? s (q.owner - 1) q.kind with
  | none => [stack]
  | some c =>
    let owner := if lifeLive s (q.owner - 1) q.life then [s.records[q.owner - 1]!.key] else []
    stack :: (holdChains s (oracleCellLive s) [c] c).map fun chain =>
      q.key :: (owner ++ (chain.filter (holderCounts s)).map (s.cells[·]!.key)).eraseReps

/-- The keys after the reserved key on `q`'s hold chains: the joining work's key and its live holders' keys. -/
def holdChainKeys (s : State) (q : RequestRow) : List Nat :=
  if !s.family then [] else ((joinChains s q).tail.flatMap (·.tail)).eraseDups

def scopeLive (s : State) (q : RequestRow) : Bool :=
  if q.owner == 0 then q.pc != .done
  else
    let r := s.records[q.owner - 1]!
    match q.kind with
    | 2 => contLive r || taskLive s r.key 2
    | 3 => dcontLive r || taskLive s r.key 3
    | _ => ownLive r

def kindLive (s : State) (source kind : Nat) : Bool :=
  let r := s.records[source]!
  match kind with
  | 3 => creationRunning r || dcontLive r || taskLive s r.key 3
  | 2 => contLive r || taskLive s r.key 2 || ownLive r
  | _ => ownLive r

def edgeLive (s : State) (e : EdgeRow) : Bool := kindLive s e.source e.kind

def trailLive (s : State) (e : TrailEdge) : Bool := kindLive s e.source e.kind

/-- A trail edge that counts from its own record's key: live, in the life that made it. -/
def trailOwnLive (s : State) (e : TrailEdge) : Bool := trailLive s e && s.records[e.source]!.lives == e.life

/-- A work's position stays fixed while one of its requests runs and moves on before the next one. -/
def workPos (s : State) (source kind : Nat) : Nat :=
  let r := s.records[source]!
  match kind with
  | 2 => r.contPos
  | 3 => r.dcontPos
  | _ => r.pos

def sameEdge (q : RequestRow) (e : TrailEdge) : Bool :=
  e.source + 1 == q.owner && e.kind == q.kind && e.key == q.key && e.target == q.target

def recordedBy (s : State) (q : RequestRow) (e : TrailEdge) : Bool :=
  q.owner != 0 && sameEdge q e && e.pos == workPos s e.source e.kind

/-- A fetch whose work already recorded the same edge adds none: that entry counted from its own verdict. -/
def recordTrail (s : State) (q : RequestRow) : State :=
  if q.owner == 0 || s.trail.any (sameEdge q) then s else
    let e : TrailEdge := {
      source := q.owner - 1, key := q.key, target := q.target, kind := q.kind, pos := workPos s (q.owner - 1) q.kind,
      life := s.records[q.owner - 1]!.lives}
    let i := (s.trail.findIdx? (e.code < ·.code)).getD s.trail.size
    {s with trail := s.trail.insertIdx! i e}

/--
At a check whose verdict found a cycle, the edge this request recorded stops counting; one that an
earlier fetch of the same work recorded stays.
-/
def stopTrail (s : State) (q : RequestRow) : State :=
  {s with trail := s.trail.filter (!recordedBy s q ·)}

/-- Whether trail edge `e` is another fetch's, whose own verdict, at `mark` or `check`, is still to come. -/
def pendingOther (s : State) (q : RequestRow) (e : TrailEdge) : Bool :=
  s.requests.any fun r =>
    (r.pc == .counter || r.pc == .mark || r.pc == .check) && !(r.owner == q.owner && r.kind == q.kind) &&
      recordedBy s r e

/--
A fetch's verdict leaves out each other fetch that has recorded its edge and whose own verdict, at
`mark` or `check`, is still to come: that verdict counts this fetch's edge.
-/
def fetchView (s : State) (q : RequestRow) : State :=
  {s with trail := s.trail.filter (!pendingOther s q ·)}

def recordEnded (impl : Impl) (r : RecordRow) : Bool :=
  if impl.retain then false
  else if impl.ignoreCount then r.creationLeft && (!r.hasJob || r.jobEnded)
  else r.count == 0 && (!r.hasJob || (if impl.mapEnded then r.jobDone else r.jobEnded))

/--
The retire is due on the runtime's word: no share, in a life, and no published job whose finish map
has not run.
-/
def retireDue (impl : Impl) (r : RecordRow) : Bool :=
  r.live && (r.count == 0 || impl.ignoreCount && r.jobDone) && (!r.hasJob || r.jobDone)

def algorithmOwnLive (impl : Impl) (r : RecordRow) : Bool :=
  if impl.countOnlyEnd then !recordEnded impl r
  else creationRunning r || (r.hasJob && !(if impl.mapEnded then r.jobDone else r.jobEnded))

/-- The runtime's liveness of `record`'s continuation task `kind`: its cell's `countsBy` where it has a cell. -/
def taskCounts (s : State) (record kind : Nat) : Bool :=
  let r := s.records[record]!
  match contCell? s record kind with
  | some i => (cellCounts s)[i]!
  | none => if kind == 3 then dcontLive r else contLive r

def algorithmScopeLive (impl : Impl) (s : State) (q : RequestRow) : Bool :=
  if impl.retain then true
  else if q.owner == 0 then q.pc != .done
  else
    let r := s.records[q.owner - 1]!
    if impl.aggregateScope then actualLive s r
    else match q.kind with
      | 2 => taskCounts s (q.owner - 1) 2 && (!impl.earlyShare || r.contShare)
      | 3 => taskCounts s (q.owner - 1) 3 && (!impl.earlyShare || r.dcontShare)
      | _ => algorithmOwnLive impl r

def algorithmEdgeLive (impl : Impl) (s : State) (e : EdgeRow) : Bool :=
  let r := s.records[e.source]!
  e.present && !r.finished && (impl.retain || match e.kind with
    | 3 => creationRunning r || (taskCounts s e.source 3 && (!impl.earlyShare || r.dcontShare))
    | 2 => (taskCounts s e.source 2 && (!impl.earlyShare || r.contShare)) || algorithmOwnLive impl r
    | _ => algorithmOwnLive impl r)

partial def ancestors (s : State) (owner : Nat) : List Nat :=
  if owner == 0 then [] else (owner - 1) :: ancestors s s.records[owner - 1]!.parent

def searchStack (impl : Impl) (s : State) (q : RequestRow) : List Nat :=
  if impl.attemptsAsKeys then q.target :: ancestors s q.owner else stackOf s q

def dummyBase : Nat := 1000

/--
Stamps under which each key of `stack` after the joined key counts while any record of it on the live list counts,
in that record's present life: the by-key rule, which the runtime's stamps replaced and two controls restore.
-/
def byKeyStamps (t : ModelTable) (stack : List Nat) : List (Nat × Nat × Nat) :=
  (stack.drop 1).flatMap fun k => (t.live.getD k []).map fun r => (k, r, (t.records[r]?.map (·.life)).getD 0)

/--
The table that the runtime's checks read under a control. Under `every-stack-key-counts` each key gets a record that
counts; under it and `stackAcrossLives` every join is restamped at each check, so that its stack keys count by key.
-/
def makeTable (impl : Impl) (s : State) : ModelTable := Id.run do
  let t := s.table
  if impl.attemptsAsKeys then
    let live := t.live.fold (fun m _ records => records.foldl (fun m r => m.insert r [r]) m)
      ({} : PersistentMap Nat (List Nat))
    return {t with live := live, records := t.records.map fun id r => {r with key := id}}
  let mut t := t
  if impl.allStackKeys then
    for key in [0:s.store.size] do
      if !(t.live.getD key []).any (fun r => t.records[r]?.any (!·.finished)) then
        let id := dummyBase + key
        t := {t with
          records := t.records.insert id {key := key}
          live := t.live.insert key (id :: t.live.getD key [])}
  if impl.allStackKeys || impl.stackAcrossLives then
    t := {t with joins := t.joins.map fun _ j => {j with stackLives := byKeyStamps t j.stack}}
  return t

def restoreTable (impl : Impl) (s : State) (t : ModelTable) : ModelTable := Id.run do
  let t := if impl.allStackKeys || impl.stackAcrossLives then
      {t with joins := t.joins.map fun id j =>
        {j with stackLives := (s.table.joins[id]?.map (·.stackLives)).getD []}}
    else t
  if !impl.attemptsAsKeys && !impl.allStackKeys then return t
  let n := s.records.size
  let records := t.records.filter fun id _ => id < n
  let records := if impl.attemptsAsKeys then
      records.map fun id r => {r with key := s.records[id]!.key}
    else records
  let members := t.live.fold (fun members _ ids => ids.foldl (fun m id => m.insert id) members)
    ({} : Std.HashSet Nat)
  let mut live : PersistentMap Nat (List Nat) := {}
  for id in [0:n] do
    if members.contains id then
      let key := s.records[id]!.key
      live := live.insert key (id :: live.getD key [])
  return {t with records := records, live := live}

/-- A continuation's task token, which the runtime's `.task` scope gives its edges and its joins. -/
def taskToken (source kind : Nat) : Option Nat := if kind >= 2 then some (2 * source + kind) else none

/-- A fetch's own edge while its check runs: the edge of a request at `check` that added it. -/
def checkingEdge (s : State) (e : EdgeRow) : Bool :=
  s.requests.any fun r => r.pc == .check && r.edgeAdded && e.source + 1 == r.owner && e.key == r.key &&
    e.target == r.target && e.kind == r.kind

def modelEdges (impl : Impl) (s : State) (fetch : Bool) (source : Nat) : Id (List (Target Nat Nat × Option Nat)) :=
  pure <| s.edges.foldl (fun es e =>
    if e.source == source && algorithmEdgeLive impl s e &&
        !(fetch && (e.mark != 0 || impl.fetchSkipsSettled && !checkingEdge s e)) then
      let target : Target Nat Nat := .key (if impl.attemptsAsKeys then e.target else e.key)
      (target, taskToken source e.kind) :: es
    else es) []

/-- The runtime's settled edges of `source`, mark 0, through which a hold's (d) test reads what counted before. -/
def modelSettledEdges (impl : Impl) (s : State) (source : Nat) : Id (List (Target Nat Nat × Option Nat)) :=
  pure <| s.edges.foldl (fun es e =>
    if e.source == source && algorithmEdgeLive impl s e && e.mark == 0 then
      (.key (if impl.attemptsAsKeys then e.target else e.key), taskToken source e.kind) :: es
    else es) []

/--
The runtime's `ended` reader is its retire claim: the check finishes each life it answers true for, and
`claimRetired` turns that record's `live` off in the same step.
-/
def modelEnded (impl : Impl) (s : State) (id : Nat) : Id Bool :=
  pure <| (s.records[id]?.map fun r => r.live && recordEnded impl r).getD false

/--
The runtime's `jobEnded`, which a check reads as the end of the present life's work: the creation until it leaves, the
job, the continuations (detached included) and the tasks entered into that life (`actualLive`). A record counts only
while that work runs (`recordCounts`), whatever its life or shares.
-/
def modelJobEnded (impl : Impl) (s : State) (id : Nat) : Id Bool :=
  pure <| match s.records[id]? with
    | none => false
    | some r =>
      if impl.countByLife then false
      else if impl.countOnlyEnd then recordEnded impl r
      else
        let jobEnded := !creationRunning r && (!r.hasJob || (if impl.mapEnded then r.jobDone else r.jobEnded))
        if impl.countByJob then jobEnded && !(r.lives > 0 && r.live && r.joinable && r.count > 0)
        else jobEnded && !actualLive s r

/-- A root's or a creation's join ends with its scope; a continuation task's goes `.dormant`. -/
def modelJoinLife (impl : Impl) (s : State) (id : Nat) : Id JoinLife :=
  pure <| match s.joins[id]? with
    | some j =>
      let q := s.requests[j.request]!
      if algorithmScopeLive impl s q then .live
      else if q.owner != 0 && q.kind >= 2 then .dormant
      else .ended
    | none => .live

/-- The runtime's view of cell `i` (`StoreReservations.token`), with every cell's `countsBy` in `counts`. -/
def cellView (s : State) (counts : Array Bool) (i : Nat) : Option TokenView := do
  let c ← s.cells[i]?
  guard (cellStarted s c)
  let r ← recordOf? s c.key
  let tokens := fun (ids : List Nat) => ids.filterMap fun j =>
    if s.cells[j]?.any (cellStarted s) then cellToken? s j else none
  return {record := r, live := counts[i]!, inputs := tokens c.inputs, inner := if c.published then tokens c.inner else []}

/-- The token reader of the hold family: a cell, or a continuation without one, by its token. -/
def modelToken (s : State) (id : Nat) : Id (Option TokenView) := pure <|
  if !s.family then none
  else if id ≥ cellBase then cellView s (cellCounts s) (id - cellBase)
  else if id < 2 then none
  else
    let kind := 2 + id % 2
    let record := (id - kind) / 2
    match contCell? s record kind with
    | some i => cellView s (cellCounts s) i
    | none => s.records[record]?.bind fun r =>
      let t := if kind == 3 then r.dcont else r.cont
      if t == .absent then none else some {record := record, live := t != .ended && t != .done}

def never (_ : Nat) : Id Bool := pure false

def allLive (_ : Nat) : Id JoinLife := pure .live

def noSnapTokens (_ : Nat) : List Nat := []

def noToken (_ : Nat) : Id (Option TokenView) := pure none

def snapIdentity (snapshot : Nat) : Nat := snapshot

def viaId {n : Type → Type} [Monad n] (f : α → Id β) (a : α) : n β := pure (f a).run

/-- A check's readers as the model and the API checks write them, in `Id`, with `σ := Nat`. -/
structure IdReaders where
  edges : Nat → Id (List (Target Nat Nat × Option Nat)) := fun _ => pure []
  ended : Nat → Id Bool := never
  jobEnded : Nat → Id Bool := never
  snapEnded : Nat → Id Bool := never
  snapTokens : Nat → List Nat := noSnapTokens
  joinLife : Nat → Id JoinLife := allLive
  token : Nat → Id (Option TokenView) := noToken
  holdersByLife : Bool := true
  /-- The settled edges, through which a hold's (d) test reads what counted before; `none` reads `edges`. -/
  settledEdges? : Option (Nat → Id (List (Target Nat Nat × Option Nat))) := none

def IdReaders.checkFetch {n : Type → Type} [Monad n] [TableStore Nat Nat n] (R : IdReaders)
    (source : Nat) (target : Target Nat Nat) : n (Outcome (Option (Verdict Nat Nat))) :=
  checkFetchM (viaId R.edges) (viaId R.ended) (viaId R.jobEnded) (viaId R.snapEnded) snapIdentity
    R.snapTokens (viaId R.joinLife) (viaId R.token) source target R.holdersByLife

def IdReaders.checkJoins {n : Type → Type} [Monad n] [TableStore Nat Nat n] (R : IdReaders)
    (fresh? : Option Fresh := none) : n (Outcome (Option (Verdict Nat Nat))) :=
  checkJoinsM (viaId R.edges) (viaId R.ended) (viaId R.jobEnded) (viaId R.snapEnded) snapIdentity
    R.snapTokens (viaId R.joinLife) (viaId R.token) (fresh? := fresh?) (holdersByLife := R.holdersByLife)
    (settledEdges := viaId (R.settledEdges?.getD R.edges))

def IdReaders.join {n : Type → Type} [Monad n] [TableStore Nat Nat n] (R : IdReaders)
    (target : Nat) (stack : List Nat) (owner? : Option Nat) (scope? : Option Nat := none)
    (outlivesOwner : Bool := false) (stackLives? : Option (List (Nat × Nat × Nat)) := none) :
    n (Outcome (Except (Verdict Nat Nat) JoinId)) :=
  joinM (viaId R.edges) (viaId R.ended) (viaId R.jobEnded) (viaId R.snapEnded) snapIdentity
    R.snapTokens (viaId R.joinLife) (viaId R.token) target stack owner? scope? outlivesOwner stackLives?
    R.holdersByLife

/--
What a split check (`System.splitCheck`) has read: each record whose edges and each token it read, and whether it
reads the report step's state yet. It reads the search step's state until it reads a record's edges or a token again,
as `revalidate`'s recheck through `edgesNow` and `tokenNow` does, and the report step's state from then on; no step
between the two changes the table. `searched` and `reported` are the records whose edges it read from each state.
-/
structure SplitReads where
  report : Bool := false
  edgesRead : List Nat := []
  tokensRead : List Nat := []
  searched : List Nat := []
  reported : List Nat := []

instance {n : Type → Type} [Monad n] [TableStore Nat Nat n] : TableStore Nat Nat (StateT SplitReads n) where
  nextRecord := monadLift (TableStore.nextRecord (m := n))
  setNextRecord r := monadLift (TableStore.setNextRecord (m := n) r)
  nextJoin := monadLift (TableStore.nextJoin (m := n))
  setNextJoin id := monadLift (TableStore.setNextJoin (m := n) id)
  joins := monadLift (TableStore.joins (m := n))
  setJoins joins := monadLift (TableStore.setJoins (m := n) joins)
  index := monadLift (TableStore.index (m := n))
  setIndex index := monadLift (TableStore.setIndex (m := n) index)
  reservation? k := monadLift (TableStore.reservation? (m := n) k)
  setReservation k v := monadLift (TableStore.setReservation (m := n) k v)
  live? k := monadLift (TableStore.live? (m := n) k)
  setLive k v := monadLift (TableStore.setLive (m := n) k v)
  keyHolders? k := monadLift (TableStore.keyHolders? (m := n) k)
  setKeyHolders k v := monadLift (TableStore.setKeyHolders (m := n) k v)
  record? r := monadLift (TableStore.record? (m := n) r)
  finished? r := monadLift (TableStore.finished? (m := n) r)
  key? r := monadLift (TableStore.key? (m := n) r)
  job r := monadLift (TableStore.job (m := n) r)
  links r := monadLift (TableStore.links (m := n) r)
  addRecord r w := monadLift (TableStore.addRecord (m := n) r w)
  setFinished r v := monadLift (TableStore.setFinished (m := n) r v)
  setJob r v := monadLift (TableStore.setJob (m := n) r v)
  setLinks r v := monadLift (TableStore.setLinks (m := n) r v)
  setLife r v := monadLift (TableStore.setLife (m := n) r v)
  kept? t := monadLift (TableStore.kept? (m := n) t)
  setKept t v := monadLift (TableStore.setKept (m := n) t v)
  keptLinks? t := monadLift (TableStore.keptLinks? (m := n) t)
  setKeptLinks t v := monadLift (TableStore.setKeptLinks (m := n) t v)
  holders? t := monadLift (TableStore.holders? (m := n) t)
  setHolders t v := monadLift (TableStore.setHolders (m := n) t v)
  jobRecords? t := monadLift (TableStore.jobRecords? (m := n) t)
  setJobRecords t v := monadLift (TableStore.setJobRecords (m := n) t v)

/-- `read` of `before` until the split check reads the report step's state, and of `after` from then on. -/
def splitRead {n : Type → Type} [Monad n] {α β : Type} (before after : IdReaders)
    (read : IdReaders → α → Id β) (a : α) : StateT SplitReads n β := do
  let reads ← get
  return (read (if reads.report then after else before) a).run

/--
The edges of `r` for a split check (`SplitReads`): `before`'s until the check reads a record's edges again, which
switches it to `after`'s; without `recheck`, a read again is `before`'s and switches nothing (`Impl.noSecondRead`).
-/
def splitEdges {n : Type → Type} [Monad n] (before after : IdReaders) (recheck : Bool) (r : Nat) :
    StateT SplitReads n (List (Target Nat Nat × Option Nat)) := do
  let reads ← get
  let report := reads.report || recheck && reads.edgesRead.contains r
  set {reads with
    report := report
    edgesRead := r :: reads.edgesRead
    searched := if report then reads.searched else r :: reads.searched
    reported := if report then r :: reads.reported else reads.reported}
  return ((if report then after else before).edges r).run

/-- The token `id` for a split check, read as `splitEdges` reads edges. -/
def splitToken {n : Type → Type} [Monad n] (before after : IdReaders) (recheck : Bool) (id : Nat) :
    StateT SplitReads n (Option TokenView) := do
  let reads ← get
  let report := reads.report || recheck && reads.tokensRead.contains id
  set {reads with report := report, tokensRead := id :: reads.tokensRead}
  return ((if report then after else before).token id).run

/-- `checkFetchM` on a split check's readers. -/
def IdReaders.splitCheckFetch {n : Type → Type} [Monad n] [TableStore Nat Nat n] (before after : IdReaders)
    (source : Nat) (target : Target Nat Nat) (recheck : Bool) :
    StateT SplitReads n (Outcome (Option (Verdict Nat Nat))) :=
  checkFetchM (splitEdges before after recheck) (splitRead before after (·.ended))
    (splitRead before after (·.jobEnded)) (splitRead before after (·.snapEnded)) snapIdentity before.snapTokens
    (splitRead before after (·.joinLife)) (splitToken before after recheck) source target before.holdersByLife

/-- `joinM` on a split scan's readers. -/
def IdReaders.splitJoin {n : Type → Type} [Monad n] [TableStore Nat Nat n] (before after : IdReaders)
    (recheck : Bool) (target : Nat) (stack : List Nat) (owner? scope? : Option Nat) (outlivesOwner : Bool)
    (stackLives? : Option (List (Nat × Nat × Nat))) :
    StateT SplitReads n (Outcome (Except (Verdict Nat Nat) JoinId)) :=
  joinM (splitEdges before after recheck) (splitRead before after (·.ended)) (splitRead before after (·.jobEnded))
    (splitRead before after (·.snapEnded)) snapIdentity before.snapTokens (splitRead before after (·.joinLife))
    (splitToken before after recheck) target stack owner? scope? outlivesOwner stackLives? before.holdersByLife

/-- `R`'s check, or with `before?` a split check's report, which reads `before` until its recheck. -/
def IdReaders.checkFetchAfter {n : Type → Type} [Monad n] [TableStore Nat Nat n] (R : IdReaders)
    (before? : Option IdReaders) (source : Nat) (target : Target Nat Nat) (recheck : Bool) :
    n (Outcome (Option (Verdict Nat Nat))) :=
  match before? with
  | none => R.checkFetch source target
  | some before => (before.splitCheckFetch R source target recheck).run' {}

/-- `R`'s join, or with `before?` a split scan's report, which reads `before` until its recheck. -/
def IdReaders.joinAfter {n : Type → Type} [Monad n] [TableStore Nat Nat n] (R : IdReaders)
    (before? : Option IdReaders) (recheck : Bool) (target : Nat) (stack : List Nat) (owner? scope? : Option Nat)
    (outlivesOwner : Bool) (stackLives? : Option (List (Nat × Nat × Nat))) :
    n (Outcome (Except (Verdict Nat Nat) JoinId)) :=
  match before? with
  | none => R.join target stack owner? scope? outlivesOwner stackLives?
  | some before => (before.splitJoin R recheck target stack owner? scope? outlivesOwner stackLives?).run' {}

/-- A split check's outcome and reads, from `before` to `after`, on `table`. -/
def splitReads (before after : IdReaders) (source : Nat) (target : Target Nat Nat) (recheck : Bool)
    (table : ModelTable) : Outcome (Option (Verdict Nat Nat)) × SplitReads :=
  (((IdReaders.splitCheckFetch (n := StateT ModelTable Id) before after source target recheck).run {}).run' table).run

/-- The readers of a fetch check (`fetch`) skip marked edges; a join's count them. -/
def modelReaders (impl : Impl) (s : State) (fetch := false) : IdReaders :=
  {edges := modelEdges impl s fetch, ended := modelEnded impl s, jobEnded := modelJobEnded impl s,
   joinLife := modelJoinLife impl s, token := modelToken s, holdersByLife := !impl.holderAcrossLives,
   settledEdges? := some (modelSettledEdges impl s)}

/-- A transition whose generic form returns only the table, with an empty outcome. -/
def tableOnly {n : Type → Type} [Monad n] (step : n Unit) : n (Outcome Unit) := do
  step
  return {value := ()}

/--
Runs a step's transition from `t` through the pure instance, and logs it with the same transition
through the runtime instance for `explore`.
-/
def State.apply (s : State) (name : String) (t : ModelTable) (encode : α → List Nat)
    (step : ∀ {n : Type → Type} [Monad n] [TableStore Nat Nat n], n (Outcome α)) :
    State × Outcome α × ModelTable :=
  let (o, after) := Id.run ((@step (StateT ModelTable Id) _ _).run t)
  let entry : Applied := {
    name, before := t, after, outcome := encodeOutcome encode o
    runtime := encodeOutcome encode <$> @step Counted _ _}
  ({s with log := s.log.push entry}, o, after)

def applyTable (impl : Impl) (s : State) (t : ModelTable) (debit : Nat) (newRequest : Nat := 0) : State := Id.run do
  let t := restoreTable impl s t
  let mut records := s.records
  for id in [0:records.size] do
    let r := records[id]!
    let finished := t.records[id]?.any (·.finished)
    let removed := if impl.doubleFinish && !r.finished && finished then
      s.joins.foldl (fun n j => n + if j.active && s.requests[j.request]!.owner == id + 1 then 1 else 0) 0
      else 0
    records := records.set! id {r with finished := finished, debit := max r.debit removed}
  let joins := (Array.range t.nextJoin).map fun id =>
    ({request := if t.joins.contains id then s.joins[id]?.map (·.request) |>.getD newRequest else 0,
      active := t.joins.contains id} : JoinRow)
  return {
    s with
    records := records
    counter := s.counter - debit
    -- The hold family's checks read the links, holders and kept links that `encodeTable` leaves out, and a lost
    -- queued hold differs from the locked one only there.
    tableData := if s.family then encodeTable t ++ encodeRest t else encodeTable t
    table := t
    joins := joins}

/-- The runtime's `suspendRecordJoins`, with its guard for a record that owns no join. -/
def suspendRecordJoins (impl : Impl) (s : State) (id : Nat) : State :=
  let t := makeTable impl s
  if t.index.through ≥ t.nextJoin && (t.index.byOwner.getD id {}).isEmpty then s else
    let (s, u, t) := s.apply "suspendDormant" t encodeUnit (suspendDormantM (viaId (modelJoinLife impl s)) id)
    applyTable impl s t u.endedJoins

/-- The runtime's `install` suspends the dormant joins of each record that the transition finished. -/
def suspendFinished (impl : Impl) (s : State) (finished : List Nat) : State :=
  finished.foldl (suspendRecordJoins impl) s

def finish (impl : Impl) (s : State) (id : Nat) : State :=
  if impl.retain then s else
    let extra := if impl.doubleFinish && s.records[id]!.finished then s.records[id]!.debit else 0
    let (s, u, t) := s.apply "finishRecord" (makeTable impl s) encodeUnit (finishRecordM id)
    let s := suspendFinished impl (applyTable impl s t u.endedJoins) (id :: u.finished.erase id)
    {s with counter := s.counter - extra}

/-- `keepEdgesM` of `kept`, each a task's token and a key: a later hold of a token makes its edges count again. -/
def keepEdges (impl : Impl) (s : State) (id : Nat) (kept : List (Nat × Nat)) : State :=
  if kept.isEmpty then s else
    let (s, _, t) := s.apply "keepEdges" s.table encodeUnit
      (tableOnly (keepEdgesM id (kept.map fun (token, key) => (token, Target.key key))))
    applyTable impl s t 0

/--
The runtime half of a record's end in the hold family, whose records can revive: its edges go, and those of its
tasks stay with their tokens, newest first as the runtime's list holds them.
-/
def dropRecordEdges (s : State) (id : Nat) : State × List (Nat × Nat) :=
  ({s with edges := s.edges.filter (·.source != id)},
    s.edges.foldl (init := ([] : List (Nat × Nat))) fun kept e =>
      if e.source == id && e.kind >= 2 then (2 * id + e.kind, e.key) :: kept else kept)

/-- `install`'s end of each record that a transition finished. -/
def installFinished (impl : Impl) (s : State) (finished : List Nat) : State :=
  if !s.family then suspendFinished impl s finished else
    finished.foldl (init := s) fun s id =>
      let (s, kept) := dropRecordEdges s id
      suspendRecordJoins impl (keepEdges impl s id kept) id

/-- `finishLife` of a life that its caller claimed. -/
def finishLife (impl : Impl) (s : State) (id : Nat) : State :=
  if !s.family then finish impl s id else
    let (s, u, t) := s.apply "finishRecord" s.table encodeUnit (finishRecordM id)
    installFinished impl (applyTable impl s t u.endedJoins) (id :: u.finished.erase id)

/-- A queued change's apply under the lock: the table half of `finishLife` and `install`, or `install (holdM ..)`. -/
def applyEntry (impl : Impl) (s : State) : Pending → State
  | .finish id kept =>
    let (s, u, t) := s.apply "finishRecord" s.table encodeUnit (finishRecordM id)
    suspendRecordJoins impl (keepEdges impl (applyTable impl s t u.endedJoins) id kept) id
  | .hold holder holderRecord links keep =>
    if impl.dropHoldEntry then s else
      let (s, u, t) := s.apply "hold" s.table encodeHold (holdM holder holderRecord links [] keep)
      applyTable impl s t u.endedJoins

/--
`applyLog`: the queued changes in the order of their pushes. In the swept systems the queue holds only finishes of
records that hold no token, which commute in the table, so each record's pending finish runs in record order.
-/
def applyQueued (impl : Impl) (s : State) : State :=
  if s.family then s.queue.foldl (applyEntry impl) {s with queue := #[]}
  else (Array.range s.records.size).foldl (init := s) fun s id =>
    if s.records[id]!.pending then finish impl {s with records := s.records.modify id ({· with pending := false})} id
    else s

structure Violation where
  property : Nat
  message : String
  deriving Repr

structure Step where
  actor : Nat
  kind : Nat
  pc : PC := .read
  deriving BEq, Repr

abbrev Move := Step × State


def broken (property : Nat) (message : String) : Except Violation α := .error {property, message}

def FactRow.joiner (f : FactRow) : RequestRow :=
  {key := f.key, stack := f.stack, owner := f.owner, kind := f.kind, life := f.life, target := f.target}

/--
A root's fact is removed when its join ends; another request's lives with its scope. The step that
fails a creation ends every join of it, so no fact of a failed record counts.
-/
def factLive (s : State) (f : FactRow) : Bool :=
  s.records[f.target]!.stage != .failure &&
    (f.owner == 0 || scopeLive s f.joiner)

/--
A non-root join closes a cycle only through a stack link, so reaching its innermost joined key
passes no join edge; a root join has only its joined key, and a cycle through it closes there.
-/
def oracleClosers (root : Bool) (stack : List Nat) : List Nat :=
  if root then stack else stack.tail

/-- The keys at which a walk from the join's reserved record closes a cycle through one of its chains. -/
def joinClosers (s : State) (q : RequestRow) : List Nat :=
  (oracleClosers (q.owner == 0) (oracleStack s q) ++ (holdChainKeys s q).filter (· != q.key)).eraseDups

/-- A held join with a live holder of its own reserved key closes a cycle down that chain of holds alone. -/
def selfCycle (s : State) (q : RequestRow) : Bool := (holdChainKeys s q).contains q.key

/--
In the swept systems no step restarts a record's work or holds a task, so a dead edge or fact never lives again;
dropping them merges states that differ only in history. The hold family keeps them (`System.prune`), since a
later hold makes a task's joins and kept edges count again.
-/
def canonicalize (impl : Impl) (s : State) : State :=
  {s with
    edges := s.edges.filter fun e => edgeLive s e || algorithmEdgeLive impl s e
    facts := s.facts.filter (factLive s)
    trail := s.trail.filter (trailLive s)}

def good (impl : Impl) (actor kind : Nat) (pc : PC) (s : State) : Option Move :=
  some (⟨actor, kind, pc⟩, finalizeState (if s.prune then canonicalize impl s else s))

/-- A key edge through a hold: a live cell of `source` whose links count holds a task that has a live fetch edge. -/
def heldFetchEdge (s : State) (source target : Nat) : Bool :=
  s.family &&
    (let held := heldTasks s (oracleCellLive s) source
     s.trail.any fun e => e.key == target && held.contains (e.source, e.kind))

/--
A key edge that counts: a live record of `source` has a live fetch edge to `target` from the life that made it, or
one counts through a hold (`heldFetchEdge`).
-/
def oracleFetchEdge (s : State) (source target : Nat) : Bool :=
  s.trail.any (fun e => e.key == target && s.records[e.source]!.key == source &&
    actualLive s s.records[e.source]! && trailOwnLive s e) ||
  heldFetchEdge s source target

/-- Whether trail edge `e` counts from `key`: from its own live record of that key, or through a hold (`heldTasks`). -/
def edgeFrom (s : State) (key : Nat) (e : TrailEdge) : Bool :=
  s.records[e.source]!.key == key && actualLive s s.records[e.source]! && trailOwnLive s e ||
    s.family && (heldTasks s (oracleCellLive s) key).contains (e.source, e.kind)

def chainLinks (chain : List Nat) : List (Nat × Nat) := chain.tail.zip chain

/--
A node of the oracle's own graph, read from its trace facts: a record, or a hold family cell's task, whose node is
apart from its record's as the store's token node is.
-/
inductive ONode where
  | record (r : Nat)
  | cell (i : Nat)
  deriving BEq, Repr, Inhabited

/-- A step of the oracle's graph, from the node that reads it: a trail edge, or a hold row (holder, held). -/
inductive OStep where
  | edge (node : ONode) (e : TrailEdge)
  | hold (node : ONode) (holder held : Nat)
  deriving BEq, Repr

/-- The oracle's graph at a state, with the cells' liveness read once. -/
structure OGraph where
  s : State
  live : Array Bool

def OGraph.of (s : State) : OGraph := {s, live := if s.family then oracleCellLive s else #[]}

/-- A record's node counts while its record's work runs, and a cell's while the cell is live. -/
def OGraph.nodeLive (g : OGraph) : ONode → Bool
  | .record r => g.s.records[r]?.any (actualLive g.s)
  | .cell i => g.live[i]?.getD false

/--
The trail edges that a node reads: a record's from its present life, and a continuation cell's task's from any life,
since a held task's edges, kept ones too, count while it is live.
-/
def OGraph.edges (g : OGraph) : ONode → List TrailEdge
  | .record r => g.s.trail.toList.filter fun e => e.source == r && trailOwnLive g.s e
  | .cell i => Id.run do
    let some c := g.s.cells[i]? | return []
    let some r := recordOf? g.s c.key | return []
    if c.slot < 2 then return []
    return g.s.trail.toList.filter fun e => e.source == r && e.kind == c.slot

/--
The hold rows that a node reads: a record's are those of its key's live holders whose links count with its present
life (`holderCounts`), and a cell's are its own, kept ones too.
-/
def OGraph.holds (g : OGraph) : ONode → List (Nat × Nat)
  | .record r => g.s.holdRows.toList.filter fun (h, _) =>
    g.live[h]! && recordOf? g.s g.s.cells[h]!.key == some r && holderCounts g.s h
  | .cell i => g.s.holdRows.toList.filter (·.1 == i)

def OGraph.counts (g : OGraph) : OStep → Bool
  | .edge node e => g.nodeLive node && (g.edges node).contains e
  | .hold node h d => g.nodeLive node && g.live[d]! && (g.holds node).contains (h, d)

/-- Whether trail edge `e` has its own fetch's check due: a request that recorded it waits at `counter`, `mark` or
`check`. -/
def trailPending (s : State) (e : TrailEdge) : Bool :=
  s.requests.any fun r => (r.pc == .counter || r.pc == .mark || r.pc == .check) && recordedBy s r e

/--
Whether the step's (source node, target) step counts: by the same edge, or by another of the node's edges into the same
key that is settled, or by any hold row into the same cell (a record node's step to a held cell counts through any of
its key's holders whose link counts). An edge whose own check is due is no other edge's "before": when that check
refuses, it drops only its own edge.
-/
def OGraph.countsAt (g : OGraph) : OStep → Bool
  | .edge node e => g.nodeLive node &&
    (g.edges node).any fun e' => e' == e || e'.key == e.key && !trailPending g.s e'
  | .hold node _ d => g.nodeLive node && g.live[d]! && (g.holds node).any (·.2 == d)

/-- The nodes of the records of `key` that count, where an edge into `key` leads. -/
def OGraph.keyNodes (g : OGraph) (key : Nat) : List ONode :=
  (List.range g.s.records.size).filterMap fun r =>
    if g.s.records[r]!.key == key && actualLive g.s g.s.records[r]! then some (.record r) else none

/--
A join as the oracle closes its cycles: from its joined record, by an edge into a key of its stack whose edge counts,
the chain then passing that key's stack record and each one inside it; by its own edge into the joined key, read at any
node; and for a root join by an edge into its joined key. A chain of holds above its task needs no closer of its own:
the walk goes down the holds, a holder's record then the held cells, and closes by the task's own edge.
-/
structure OJoin where
  q : RequestRow
  target : Nat
  /-- The records of `oracleStack`'s keys after the joined key, from the owner outward. -/
  stack : List Nat

def OJoin.of (s : State) (q : RequestRow) (target : Nat) : OJoin :=
  {q := {q with target := target}, target := target
   stack := ((stackRecords s q).filter fun (r, life) => s.records[r]!.key != q.key && lifeLive s r life).map (·.1)}

/-- The joins of the facts that count. -/
def countedJoins (s : State) : List OJoin :=
  (s.facts.filter (factLive s)).toList.map fun f => OJoin.of s f.joiner f.target

/-- Whether edge `e`, read at the last node of a walk through `path`, closes `j`'s cycle with no node twice. -/
def OJoin.closes (s : State) (j : OJoin) (path : List ONode) (e : TrailEdge) : Bool := Id.run do
  if j.q.owner == 0 then return e.key == j.q.key
  if sameEdge j.q e then return true
  let mut free := true
  for r in j.stack do
    free := free && !path.contains (.record r)
    if s.records[r]!.key == e.key then return free
  return false

/-- `OGraph.instance`'s walk on from `node`, the newest node of `path`. -/
partial def OGraph.instanceFrom (g : OGraph) (j : OJoin) (through : OStep → Bool) (path : List ONode)
    (node : ONode) (passed : Bool) : Bool :=
  (g.edges node).any (fun e =>
    let passed := passed || through (.edge node e)
    passed && j.closes g.s path e ||
      (g.keyNodes e.key).any fun next => !path.contains next && g.instanceFrom j through (next :: path) next passed) ||
  (g.holds node).any fun (h, d) =>
    let next := ONode.cell d
    g.live[d]! && !path.contains next && g.instanceFrom j through (next :: path) next (passed || through (.hold node h d))

/--
Whether `j` has a node-simple instance through a step that `through` accepts: a walk from its joined record that passes
no node twice, record and cell nodes apart, and closes `j`'s cycle after such a step.
-/
def OGraph.instance (g : OGraph) (j : OJoin) (through : OStep → Bool) : Bool :=
  let start := ONode.record j.target
  g.nodeLive start && g.instanceFrom j through [start] start false

/-- The nodes that walks from `todo` reach, each once. -/
partial def OGraph.reach (g : OGraph) (seen : List ONode) : List ONode → List ONode
  | [] => seen
  | node :: rest =>
    if seen.contains node || !g.nodeLive node then g.reach seen rest
    else g.reach (node :: seen)
      ((g.edges node).flatMap (g.keyNodes ·.key) ++ (g.holds node).map (fun (_, d) => ONode.cell d) ++ rest)

/--
Whether a closed walk, which may pass a node twice, passes a step that `through` accepts and closes `j`'s cycle: from
`j`'s joined record to that step, then on to an edge that closes. Erasing its loops gives a node-simple instance, so
with every step accepted this is `OGraph.instance`'s answer.
-/
def OGraph.walk (g : OGraph) (j : OJoin) (through : OStep → Bool) : Bool :=
  let closesFrom := fun (todo : List ONode) => (g.reach [] todo).any fun n => (g.edges n).any (j.closes g.s [])
  (g.reach [] [.record j.target]).any fun node =>
    (g.edges node).any (fun e => through (.edge node e) && (j.closes g.s [] e || closesFrom (g.keyNodes e.key))) ||
    (g.holds node).any fun (h, d) => through (.hold node h d) && closesFrom [.cell d]

/-- A request's own edge, the fetch's or the joining owner's, as a step of the oracle's graph. -/
def ownStep (q : RequestRow) : OStep → Bool
  | .edge _ e => sameEdge q e
  | .hold .. => false

/-- A fetch's verdict: a counted join's node-simple instance through the fetch's edge demands a cycle error. -/
def oracleFetch (s : State) (q : RequestRow) : Bool :=
  let g := OGraph.of s
  q.owner != 0 && (countedJoins s).any (g.instance · (ownStep q))

/-- A closed walk through the fetch's edge and a counted join's step permits one. -/
def oracleFetchWalk (s : State) (q : RequestRow) : Bool :=
  let g := OGraph.of s
  q.owner != 0 && (countedJoins s).any (g.walk · (ownStep q))

/--
A join scan's verdict: an instance of the scanned join, which counts at its own scan, or a counted join's instance
through the scanned join's own edge demands a cycle error.
-/
def oracleJoin (s : State) (q : RequestRow) : Bool :=
  let g := OGraph.of s
  g.instance (OJoin.of s q q.target) (fun _ => true) || q.owner != 0 && (countedJoins s).any (g.instance · (ownStep q))

/-- The closed walks that permit a join scan's cycle error. -/
def oracleJoinWalk (s : State) (q : RequestRow) : Bool :=
  let g := OGraph.of s
  g.walk (OJoin.of s q q.target) (fun _ => true) || q.owner != 0 && (countedJoins s).any (g.walk · (ownStep q))

/--
The oracle's reading of a hold or a move that turns `before` into `after`. Its gate is rule 1: the step makes a join or
an edge of started work count from a key that it did not count from (`newEdge`, `newJoinKey`); any other step expects
no error. Its elements, what it made count, are each (source node, target) step of the graph that counts after it and
not before, record and cell nodes apart, and each step of a join that counts only since it.
-/
structure HoldJudgement where
  gate : Bool
  before : OGraph
  after : OGraph
  /-- The counted joins after the step, each with its fact and whether that fact counted before. -/
  joins : List (OJoin × FactRow × Bool)

/--
Whether a step of `after`'s graph is an element: its (source node, target) step did not count before, so a second
holder's row into a cell that its key's record already reached is none. An edge is an element only at its record's node:
a cell's edges newly count only with the cell, whose hold step into it is then the element.
-/
def HoldJudgement.made (h : HoldJudgement) : OStep → Bool
  | .edge (.cell _) _ => false
  | step => !h.before.countsAt step

def HoldJudgement.through (h : HoldJudgement) (counted : Bool) : OStep → Bool :=
  if counted then h.made else fun _ => true

/-- A node-simple instance through an element demands the refusal. -/
def HoldJudgement.expected (h : HoldJudgement) : Bool :=
  h.gate && h.joins.any fun (j, _, counted) => h.after.instance j (h.through counted)

/-- A closed walk through an element and a counted join's step permits it. -/
def HoldJudgement.allowed (h : HoldJudgement) : Bool :=
  h.gate && h.joins.any fun (j, _, counted) => h.after.walk j (h.through counted)

def oracleHold (before after : State) : HoldJudgement :=
  let keys := List.range after.store.size
  let newEdge := keys.any fun a => after.trail.any fun e => edgeFrom after a e && !edgeFrom before a e
  let newJoinKey := after.facts.any fun f => factLive after f &&
    (!factLive before f || (joinClosers after f.joiner).any (!(joinClosers before f.joiner).contains ·) ||
      selfCycle after f.joiner && !selfCycle before f.joiner)
  {gate := newEdge || newJoinKey, before := OGraph.of before, after := OGraph.of after
   joins := (after.facts.filter (factLive after)).toList.map fun f =>
     (OJoin.of after f.joiner f.target, f, factLive before f)}

/--
The named-key controls: a live key off the named cycle, added before the closing key or put in
place of the second key, keeps the list closed and free of duplicates; `repeatKey` goes round the named
cycle twice, so its keys repeat at one node while every key pair stays a step: only the walk test rejects it.
-/
def nameKeys (impl : Impl) (s : State) (keys : List Nat) : List Nat :=
  if impl.repeatKey then keys ++ keys.tail
  else if !impl.extraKey && !impl.swapKey then keys else
  match (List.range s.store.size).find? (fun k => !keys.contains k && keyLive s k) with
  | none => keys
  | some other => if impl.extraKey then keys.dropLast ++ other :: keys.getLast?.toList else keys.set 1 other

/-- The named-key controls replace a check's `cycleKeys` result inside its step, in both instances. -/
def nameKeysIn {n : Type → Type} [Monad n] (rename : α → α) (step : n (Outcome α)) : n (Outcome α) := do
  let o ← step
  return {o with value := rename o.value}

/-- What a check checked: a fetch its own edge, a join scan its join's chains, and a hold what it made count. -/
inductive CheckedItem where
  | edge (q : RequestRow)
  | join (q : RequestRow)
  | hold (h : HoldJudgement)

/-- A scanned join is not a fact yet, but it counts at its own scan. A root join has only its joined key. -/
def CheckedItem.joins (s : State) : CheckedItem → List (List Nat × Bool)
  | .edge _ | .hold _ => []
  | .join q => if q.owner == 0 then [([q.key], true)] else (joinChains s q).map (·, false)

/-- A node of a judged walk, as the verdict record names it: a record's node, or a token's. -/
inductive WNode where
  | record (r : Nat)
  | token (t : Nat) (creation : Bool)
  deriving BEq, Repr, Inhabited

/-- A step of a judged walk: a step of the store's search, or a step of its join's chain (`chain`). -/
inductive WStep where
  | edge (source : Nat) (token? : Option Nat) (key : Nat)
  | kept (token key : Nat)
  | hold (holder held : Nat)
  | chain
  /-- A job closure's step, or an edge into a snapshot: the model makes neither. -/
  | other
  deriving BEq, Repr, Inhabited

/-- What the naming rule's erasure compares: a record in one life, or a token's node as itself. -/
inductive WPlace where
  | life (record life : Nat)
  | node (node : WNode)
  deriving BEq, Repr, Inhabited

/--
A position of a judged walk: its node and place, the key that the name lists there, and its step to the next
position.
-/
structure WPos where
  node : WNode
  place : WPlace
  key? : Option Nat
  step : WStep
  deriving Repr, Inhabited

/--
A refusal as its check reports it: the name, the walk that the check judged as a cycle from the joined record of the
join that it closes (joined record, owner, task token), the checked position from which the check searched, and the
name's kind and the position its erasure started from. The oracle takes it only as a claim, checked against its own
trace facts.
-/
structure Claim where
  name : List Nat
  join : Nat × Option Nat × Option Nat
  /-- A join's second check, of the owner's own edge against the other joins. -/
  ownEdge : Bool := false
  walk : Array WPos
  checkedFrom : Nat
  start : Nat
  second : Bool

def Claim.ofVerdict (v : Verdict Nat Nat) : Claim :=
  let node (n : Node) : WNode := match n.token? with
    | none => .record n.record
    | some t => .token t n.creation
  let step : Option (Witness Nat Nat) → WStep := fun
    | none => .chain
    | some (.edge source token? (.key k)) => .edge source token? k
    | some (.kept token (.key k)) => .kept token k
    | some (.hold holder held) => .hold holder held
    | some _ => .other
  {name := v.name, join := (v.join.target, v.join.owner?, v.join.scope?), ownEdge := v.check == .joinOwnEdge
   walk := v.walk.toArray.map fun p => {
     node := node p.node, key? := p.key?, step := step p.step
     place := match p.place with
       | .life r l => .life r l
       | .node n => .node (node n)}
   checkedFrom := v.checkedFrom, start := v.start, second := v.kind == .second}

/-- The cell whose task a `.task` token names. -/
def cellOfToken? (s : State) (t : Nat) : Option Nat := (List.range s.cells.size).find? (cellToken? s · == some t)

/--
The naming rule's erasure of a walk from position `start`, by its places: each kept position with the position whose
step it now leaves by. The first return to the start's place closes the cycle, and a place met again cuts the walk back
to its first visit, which then leaves by the later step.
-/
def eraseWalk (places : Array WPlace) (start : Nat) : Array (Nat × Nat) := Id.run do
  let mut kept : Array (Nat × Nat) := #[(start, start)]
  for k in [1:places.size] do
    let t := (start + k) % places.size
    if places[t]! == places[start]! then break
    match kept.findIdx? (places[·.1]! == places[t]!) with
    | some i => kept := (kept.extract 0 (i + 1)).modify i fun (p, _) => (p, t)
    | none => kept := kept.push (t, t)
  return kept

/--
O2: a refusal's claim against the oracle's trace facts. The walk must start at the joined record of a join that counts
and close by steps that each count at this state, read at their nodes as the oracle's graph reads them; it must pass a
step that the check checked and a counted join's step, both as the oracle judges them, not by the store's flags. The
name, its kind and its start must be the naming rule's erasure of that walk: from the position that the check searched
from when that keeps a counted join's step, else from the first counted join's step whose erasure keeps a checked step,
or failing one the first. Returns whether the name is of the second kind.
-/
def checkClaim (s : State) (checked : CheckedItem) (c : Claim) : Except String Bool := do
  let g := OGraph.of s
  let (target, owner?, scope?) := c.join
  let scanned? := match checked with
    | .join q => if c.ownEdge then none else some q
    | _ => none
  let (q, fact?) ← match scanned? with
    | some q =>
      unless q.target == target do throw s!"the walk closes record {target}'s join, not the scanned join's"
      pure (q, none)
    | none =>
      let match? := s.facts.find? fun f => factLive s f && f.target == target &&
        if f.owner == 0 then owner?.isNone else owner? == some (f.owner - 1) && scope? == taskToken (f.owner - 1) f.kind
      match match? with
      | some f => pure (f.joiner, some f)
      | none => throw s!"no counted join of record {target} with owner {owner?} and task {scope?}"
  let walk := c.walk
  let n := walk.size
  unless walk[0]?.any (·.node == .record target) do throw s!"the walk does not start at the joined record {target}"
  let nodes ← walk.mapM fun p => match p.node with
    | .record r => if r < s.records.size then pure (ONode.record r) else throw s!"no record {r}"
    | .token t false => match cellOfToken? s t with
      | some i => pure (ONode.cell i)
      | none => throw s!"no cell has token {t}"
    | .token t true => throw s!"token {t}'s creation node: the model makes no closure"
  -- A record's node is its present life, as is a stack key's or the top holder's chain position; token nodes, which
  -- holds entered or which stand for inner holders in the closing segment, are themselves.
  let places := walk.map fun p => match p.node with
    | .record r => WPlace.life r s.records[r]!.lives
    | .token t creation => .node (.token t creation)
  if let some i := (List.range n).find? fun i => walk[i]!.place != places[i]! then
    throw s!"position {i}: its place {repr walk[i]!.place} is not {repr places[i]!}"
  let ownerKey? := if q.owner == 0 then none else some s.records[q.owner - 1]!.key
  let joiningCell? := if q.owner == 0 then none else contCell? s (q.owner - 1) q.kind
  -- A hold-entered token node is credited to its holder. In a hold chain's closing segment, an inner holder lists its
  -- key only while its link counts, and the joining cell lists the owner's key only while the owner's stack edge
  -- counts and no other position lists that key.
  let keyAt := fun (i : Nat) => match walk[i]!.node with
    | .record r => some s.records[r]!.key
    | .token t _ =>
      if walk[i]!.step != .chain then none else match cellOfToken? s t with
      | none => none
      | some cell =>
        if joiningCell? == some cell then
          ownerKey?.filter fun k => lifeLive s (q.owner - 1) q.life &&
            !(List.range n).any fun j => j != i && walk[j]!.key? == some k
        else if holderCounts s cell then some s.cells[cell]!.key else none
  if let some i := (List.range n).find? fun i => walk[i]!.key? != keyAt i then
    throw s!"position {i}: it lists key {walk[i]!.key?}, not {keyAt i}"
  let links := (joinChains s q).flatMap chainLinks
  -- A chain step whose next keyed position is the joined key may pass the joining cell, keyless where the walk
  -- already lists the owner's key.
  let chainStep := fun (a b : Nat) => a == b || links.contains (a, b) ||
    ownerKey?.any fun o => b == q.key && links.contains (a, o) && links.contains (o, b)
  -- A hold's elements: the graph's steps that it made count, and every step of a join that counts only since it.
  let (countedBefore, oldLinks) := match checked, fact? with
    | .hold h, some f => (factLive h.before.s f, (joinChains h.before.s f.joiner).flatMap chainLinks)
    | _, _ => (true, [])
  let made := fun (st : OStep) => match checked with
    | .edge fq => ownStep fq st
    | .join sq => c.ownEdge && ownStep sq st
    | .hold h => h.made st
  let mut joinSteps : Array Bool := #[]
  let mut checks : Array Bool := #[]
  for i in [0:n] do
    let p := walk[i]!
    let next := walk[(i + 1) % n]!
    let node := nodes[i]!
    let wraps := i + 1 == n
    match p.step with
    | .edge _ _ k | .kept _ k =>
      let reads := fun (e : TrailEdge) => match p.step, node with
        | .edge source token? _, .record _ => e.source == source && taskToken e.source e.kind == token?
        | .edge source token? _, .cell i' => e.source == source && token? == cellToken? s i'
        | .kept token _, .cell i' => cellToken? s i' == some token
        | _, _ => false
      let es := (g.edges node).filter fun e => e.key == k && reads e
      let some e0 := es.head? | throw s!"position {i}: no edge into key {k} counts at {repr node}"
      let own := q.owner != 0 && es.any (sameEdge q)
      let e := (es.find? (sameEdge q)).getD e0
      -- An edge into the joined key closes a root's cycle, or a held join's down a holder of its own key.
      let closesHere := own || k == q.key && (q.owner == 0 || selfCycle s q)
      if wraps then
        unless closesHere do throw s!"position {i}: the edge into key {k} returns to the joined record without closing"
      else if next.step == .chain then
        -- A closer's chain position follows, or, where the walk closed by the own edge, the owner's; the joined key is
        -- a closer of a held join that a holder of its own key holds.
        let closer := (joinClosers s q).contains k || k == q.key && selfCycle s q
        unless closesHere && next.key? == ownerKey? || next.key? == some k && closer do
          throw s!"position {i}: the edge into key {k} closes at no closer of the join"
      else
        unless next.key? == some k && (g.keyNodes k).contains nodes[i + 1]! do
          throw s!"position {i}: the edge into key {k} leads to no counting record of it"
      let closes := closesHere && (wraps || next.step == .chain && next.key? == ownerKey?)
      joinSteps := joinSteps.push closes
      checks := checks.push (made (.edge node e) || closes && !countedBefore)
    | .hold holder held =>
      let some h := cellOfToken? s holder | throw s!"position {i}: no cell has token {holder}"
      let some d := cellOfToken? s held | throw s!"position {i}: no cell has token {held}"
      unless g.counts (.hold node h d) do throw s!"position {i}: no hold row ({h}, {d}) counts at {repr node}"
      unless !wraps && nodes[i + 1]! == .cell d && next.key?.isNone do
        throw s!"position {i}: the hold does not lead to its held cell's node"
      joinSteps := joinSteps.push false
      checks := checks.push (made (.hold node h d))
    | .chain =>
      unless wraps || next.step == .chain do
        throw s!"position {i}: the chain step does not go on along the chain"
      -- The next key along the chain, past keyless token positions, else the joined key.
      let b := (((List.range n).filter (· > i)).findSome? (walk[·]!.key?)).getD q.key
      if let some a := p.key? then
        unless chainStep a b do throw s!"position {i}: {a} -> {b} is no step of the join's chains"
      joinSteps := joinSteps.push true
      -- As the runtime marks it: a hold checked a chain step whose key pair with the next listed key is new.
      let pair? := p.key?.map (·, b)
      checks := checks.push (match checked with
        | .edge _ => false
        | .join _ => !c.ownEdge
        | .hold _ => !countedBefore || pair?.any (!oldLinks.contains ·))
    | .other => throw s!"position {i}: a step that the model makes none of"
  -- A join scan checked its own join: each of that join's steps.
  if scanned?.isSome then checks := joinSteps
  unless checks.any id do throw "the walk passes nothing that the check checked"
  unless joinSteps.any id do throw "the walk passes no counted join's step"
  unless checks[c.checkedFrom]?.getD false do
    throw s!"position {c.checkedFrom}, from which the check searched, is nothing that it checked"
  let keeps := fun (flags : Array Bool) (kept : Array (Nat × Nat)) => kept.any (flags[·.2]!)
  let fromChecked := eraseWalk places c.checkedFrom
  let (second, start, kept) ← if keeps joinSteps fromChecked then pure (false, c.checkedFrom, fromChecked) else
    let tries := ((List.range n).filter (joinSteps[·]!)).map fun p => (p, eraseWalk places p)
    match tries.find? (keeps checks ·.2) <|> tries.head? with
    | some (p, kept) => pure (true, p, kept)
    | none => throw "the walk passes no counted join's step"
  let keys := kept.toList.filterMap (walk[·.1]!.key?)
  let named := match keys.findIdx? (· == q.key) with
    | some i => keys.drop i ++ keys.take i
    | none => keys
  let name := named ++ named.head?.toList
  let kind := fun (second : Bool) => if second then "second" else "first"
  unless c.name == name && c.second == second && c.start == start do
    throw s!"the naming rule's erasure of the judged walk is {name}, of the {kind second} kind from position {start}, not {c.name}, of the {kind c.second} kind from position {c.start}"
  return second

/--
`s` is the view in which the oracle decided the verdict, so a named step counts only where that verdict counts it.
`expected` demands a cycle error, and `allowed`, which it implies, permits one; a cycle error's claim must then hold
(`checkClaim`). Returns whether a second-kind name was given while a node-simple cycle through a checked element was
there to name.
-/
def checkVerdict (impl : Impl) (s : State) (checked : CheckedItem) (expected : Unit → Bool) (claim? : Option Claim)
    (allowed : Unit → Bool := expected) : Except Violation Bool := do
  if !checking impl 3 then return false
  match claim? with
  | none =>
    if expected () then broken 3 "a closing join or fetch missed its live join cycle"
    return false
  | some c =>
    let keys := c.name
    unless allowed () do broken 3 s!"false cycle error {keys}"
    unless keys.length >= 2 && keys.head? == keys.getLast? do broken 3 s!"cycle keys are not a closed cycle: {keys}"
    let joins := (s.facts.filter (factLive s)).toList.flatMap (fun f =>
        (joinChains s f.joiner).map (·, f.owner == 0)) ++ checked.joins s
    let joinEdges := joins.flatMap fun (chain, _) => chainLinks chain
    let pairs := keys.zip keys.tail
    if let some (a, b) := pairs.find? (fun (a, b) => !joinEdges.contains (a, b) && !oracleFetchEdge s a b) then
      broken 3 s!"named keys {keys}: {a} -> {b} is neither a live fetch edge nor a step of a counted join's chains"
    unless pairs.any joinEdges.contains || joins.any (fun (chain, root) => root && chain.head? == keys.head?) do
      broken 3 s!"named keys {keys} pass through no counted join"
    match checkClaim s checked c with
    | .error fault =>
      let walk := c.walk.toList.map fun p => s!"{reprStr p.node}/{p.key?}/{reprStr p.step}"
      broken 3 s!"named keys {keys}: {fault}; join {c.join}, walk {walk}, checked from {c.checkedFrom}"
    | .ok second => return second && expected ()

def noteSecond (s : State) (second : Bool) : State :=
  if second then {s with secondNames := s.secondNames + 1} else s

def setRequest (s : State) (id : Nat) (q : RequestRow) : State :=
  {s with requests := s.requests.set! id q}

def setRecord (s : State) (id : Nat) (r : RecordRow) : State :=
  {s with records := s.records.set! id r}

/-- A check's retire claims each life it finished: its step turns `live` and `joinable` off. -/
def claimRetired (s : State) (finished : List Nat) : State :=
  finished.foldl (init := s) fun s id =>
    if id < s.records.size then setRecord s id {s.records[id]! with live := false, joinable := false}
    else s

/-- An unlocked atomic update whose own result has the retire due leaves a `settle` to its step. -/
def markDue (impl : Impl) (s : State) (id : Nat) : State :=
  let r := s.records[id]!
  if retireDue impl r then setRecord s id {r with settle := true} else s

def setCell (s : State) (i : Nat) (c : CellRow) : State :=
  {s with cells := s.cells.set! i c}

/-- A hold's raise of `holdEpoch`: every mark that a walk left goes stale. -/
def raiseEpoch (s : State) : State :=
  {s with cells := s.cells.map ({· with dead := false})}

/--
The cells that a check's `countsBy` calls on the cells `asked` mark: each asked cell that does not count, with every
cell that its walk passed, none of which counts either.
-/
def walkedMarks (s : State) (asked : Array Nat) : List Nat :=
  let counts := cellCounts s
  walkedCells s [] (asked.toList.filter fun i => !counts[i]!)

def setDead (s : State) (cells : List Nat) : State :=
  cells.foldl (init := s) fun s i => setCell s i {s.cells[i]! with dead := true}

/-- `reopen`, the end of every locked step: the gate opens once no join counts. -/
def reopen (impl : Impl) (s : State) : State :=
  if !impl.noReopen && (impl.reopenEarly || s.counter == 0) then {s with closed := false} else s

/-- The start of a section that closes the gate, once none is admitted: its close and its apply (`close`). -/
def closeGate (impl : Impl) (s : State) : State := applyQueued impl {s with closed := true}

/-- The settles and holds in their admitted phase, which `State.admitted` must count. -/
def admittedSteps (s : State) : Nat :=
  s.records.foldl (fun n r => n + if r.fast == 1 then 1 else 0) 0 +
    s.cells.foldl (fun n c => n + if c.hold == 1 || c.hold == 6 then 1 else 0) 0

/--
Invariant I, where a check can decide and where a closer's transition runs: the gate is closed, no step is
admitted, nothing is queued, and each record whose life a claim ended is finished in the table.
-/
def invariantI (impl : Impl) (s : State) (site : String) : Except Violation Unit := do
  if !checking impl 0 then return
  unless s.closed do broken 0 s!"invariant I at {site}: the gate is open"
  unless s.admitted == 0 do broken 0 s!"invariant I at {site}: {s.admitted} steps are admitted"
  if !s.queue.isEmpty || s.records.any (·.pending) then broken 0 s!"invariant I at {site}: a change is queued"
  if let some id := (List.range s.records.size).find? (fun id => !s.records[id]!.live && !s.records[id]!.finished) then
    broken 0 s!"invariant I at {site}: record {id}'s claim ended its life, and its table record is unfinished"

/--
Property 0 at each state: the boundary rule while the lock is free, the admitted count against the phases, and the
counter's bound: at least the joins that count by the oracle's facts (`factLive`), so a join that counts only through a
hold keeps its share.
-/
def gateChecks (impl : Impl) (s : State) : Except Violation Unit := do
  if !checking impl 0 then return
  if s.lock == 0 && s.closed != (s.counter > 0) then
    broken 0 s!"the gate is {if s.closed then "closed" else "open"} while the lock is free and the counter is {s.counter}"
  unless s.admitted == admittedSteps s do
    broken 0 s!"the gate counts {s.admitted} admitted steps, and {admittedSteps s} are in their admitted phase"
  -- Only a state with fewer shares than facts needs the facts' liveness.
  if s.counter < s.facts.size then
    let counted := (s.facts.filter (factLive s)).size
    if s.counter < counted then broken 0 s!"the counter is {s.counter} while {counted} joins count"

/--
Property 7 at each state, `TaskCell.deadIn`'s assumption: a cell marked in the present epoch does not count by the
holder lists. A hold lists its holder before its raise, so only inside an admitted hold's commit can a holder that
counts list a marked cell, until the raise.
-/
def epochChecks (impl : Impl) (s : State) : Except Violation Unit := do
  if !checking impl 7 || (!impl.strictEpoch && s.cells.any (·.hold == 6)) then return
  let counts := listCounts s
  if let some i := (List.range s.cells.size).find? fun i => s.cells[i]!.dead && counts[i]! then
    broken 7 s!"cell {i} is marked in the present epoch while a holder that counts lists it"

/-- `settleFast`'s queued finish: in the hold family its record's edges go, and the queue takes its `.finish`. -/
def queueFinish (s : State) (id : Nat) : State :=
  if s.family then
    let (s, kept) := dropRecordEdges s id
    {s with queue := s.queue.push (.finish id kept)}
  else setRecord s id {s.records[id]! with pending := true}

/--
`settleFast`'s claim with its edges, its life, its queued finish and its leave, in one step: every section that
reads the queue or the table waits until none is admitted, so none runs inside it.
-/
def settleClaim (impl : Impl) (s : State) (id : Nat) : State :=
  let r := s.records[id]!
  let s := {s with admitted := s.admitted - 1}
  if !retireDue impl r then setRecord s id {r with settle := false, fast := 0}
  else
    let s := setRecord s id
      {r with live := false, joinable := false, settle := false, fast := if impl.endBeforePush then 3 else 0}
    if impl.endBeforePush then s else queueFinish s id

/--
`settleFast` (kinds 6 and 7): its admission, one update of the gate that counts the settle only while the gate is
open, then its claim. The controls split the admission's read of the closed bit from its count (kind 9), and the
claim's leave from its queued finish (kind 10).
-/
def settleSteps (impl : Impl) (s : State) (id : Nat) : Option Move := Id.run do
  let r := s.records[id]!
  if r.settle && r.fast == 0 then
    let fast := if s.closed then 2 else if impl.splitAdmit then 3 else 1
    return good impl id 6 .read {setRecord s id {r with fast := fast} with admitted := s.admitted + if fast == 1 then 1 else 0}
  if r.settle && r.fast == 3 then
    return good impl id 9 .read {setRecord s id {r with fast := 1} with admitted := s.admitted + 1}
  if r.fast == 1 && !impl.startNeverEnds then return good impl id 7 .read (settleClaim impl s id)
  if !r.settle && r.fast == 3 then return good impl id 10 .read (queueFinish (setRecord s id {r with fast := 0}) id)
  return none

/-- A locked check through what `fresh?` names, or through every counted join, and the cycle that it found. -/
def searchJoins (impl : Impl) (s : State) (fresh? : Option Fresh) (skipPending := false) : State × Option Claim :=
  let (s, u, t) := s.apply "checkJoins" s.table encodeCycle
    ((modelReaders impl s (fetch := skipPending)).checkJoins (fresh? := fresh?))
  (installFinished impl (claimRetired (applyTable impl s t u.endedJoins) u.finished) u.finished, u.value.map .ofVerdict)

/-- `markLoop`: marks the cells in `todo` and every cell that holds one of them, through chains of holds. -/
partial def markCells (s : State) : List Nat → State
  | [] => s
  | i :: rest =>
    let c := s.cells[i]!
    if c.mark then markCells s rest else markCells (setCell s i {c with mark := true}) (c.holders ++ rest)

/--
`deadLoop`: the cells at and below `todo`, through inputs and published inner jobs, that do not count by
`counts`; only the marked ones unless `everyCell`, and below a cell only when it does not count.
-/
partial def deadCells (s : State) (counts : Array Bool) (everyCell : Bool) (visited : List Nat) (acc : Array Nat) :
    List Nat → Array Nat
  | [] => acc
  | i :: rest =>
    let c := s.cells[i]!
    if visited.contains i || !(everyCell || c.mark) then deadCells s counts everyCell visited acc rest
    else if counts[i]! then deadCells s counts everyCell (i :: visited) acc rest
    else
      let below := (c.inputs ++ if c.published then c.inner else []).filter fun j => cellStarted s s.cells[j]!
      deadCells s counts everyCell (i :: visited) (acc.push i) (below ++ rest)

/-- `suspendDeadLocked`: each dead cell whose task accepted a join leaves its record's dormant joins uncounted. -/
def suspendDead (impl : Impl) (s : State) (dead : Array Nat) : State :=
  dead.foldl (init := s) fun s i =>
    let c := s.cells[i]!
    match recordOf? s c.key with
    | some r =>
      let joins := if c.slot == 3 then s.records[r]!.dcontJoins else if c.slot == 2 then s.records[r]!.contJoins else 0
      if joins == 2 then suspendRecordJoins impl s r else s
    | none => s

/-- `TaskCell.joins`: the joins that cell `i`'s task accepted, by their scope. -/
def cellJoins (s : State) (i : Nat) : List Nat :=
  match cellToken? s i with
  | some token => s.table.joins.foldl (fun ids id j => if j.scope? == some token then ids ++ [id] else ids) []
  | none => []

/-- The cells of a hold: the cell's inputs at its start, else those of its inner job that it does not hold yet. -/
def heldCells (c : CellRow) (start : Bool) : List Nat :=
  if start then c.inputs else c.inner.filter (!c.inputs.contains ·)

/-- A hold's links: each held cell's token and record. -/
def holdLinks (s : State) (held : List Nat) : List (Nat × Nat) :=
  held.filterMap fun j => do return (← cellToken? s j, ← recordOf? s s.cells[j]!.key)

/-- The runtime's holder lists: cell `i` goes in front of each held cell's. -/
def consHolder (s : State) (i : Nat) (held : List Nat) : State :=
  held.foldl (init := s) fun s j => setCell s j {s.cells[j]! with holders := i :: s.cells[j]!.holders}

/-- The oracle's rows of cell `i`'s holds, read from the step that takes them, whatever path it takes. -/
def recordHolds (s : State) (i : Nat) (held : List Nat) : State :=
  {s with holdRows := held.foldl (init := s.holdRows) fun rows j =>
    if rows.contains (i, j) then rows else (rows.push (i, j)).qsort fun a b => a.1 < b.1 || a.1 == b.1 && a.2 < b.2}

/-- `holdM`'s `keep` for a hold now: the runtime reads that its record's present life's work ended. -/
def holdKeeps (impl : Impl) (s : State) (r : Nat) : Bool := (modelJobEnded impl s r).run

/-- The oracle's `holdLife` for a start hold now: the present life while it is unfinished and its work runs. -/
def holdLifeNow (s : State) (r : Nat) : Nat :=
  let record := s.records[r]!
  if record.live && actualLive s record then record.lives + 1 else 0

/--
An admitted hold's first write (kind 21): the holder in the held cells' holder lists, or under `epochFirst` the raise.
A fetch check that finds the counter at zero holds the lock without closing the gate, so it can run between the two
writes; every other section that reads a holder list or a `dead` flag waits until none is admitted.
-/
def holdFirst (impl : Impl) (s : State) (i : Nat) (start : Bool) : State :=
  let held := heldCells s.cells[i]! start
  let s := if held.isEmpty then s else if impl.epochFirst then raiseEpoch s else consHolder s i held
  setCell s i {s.cells[i]! with hold := 6}

/--
An admitted hold's commit (kind 13): its second write, the raise or under `epochFirst` the holder lists, with its
queued `.hold` and its leave, and an inner job's publish, in one step.
-/
def holdCommit (impl : Impl) (s : State) (i : Nat) (start : Bool) : State :=
  let c := s.cells[i]!
  let held := heldCells c start
  let s := if held.isEmpty then s else if impl.epochFirst then consHolder s i held else raiseEpoch s
  let s := recordHolds {s with admitted := s.admitted - 1} i held
  let links := holdLinks s held
  let s := match cellToken? s i, recordOf? s c.key with
    | some token, some r =>
      let s := if links.isEmpty then s else {s with queue := s.queue.push (.hold token r links (holdKeeps impl s r))}
      if start then setCell s i {s.cells[i]! with holdLife := holdLifeNow s r} else s
    | _, _ => s
  let late := !start && impl.publishAfterLeave
  setCell s i {s.cells[i]! with
    hold := if late then 5 else 0
    phase := if start then 2 else c.phase
    published := c.published || (!start && !late)}

/-- `searchFresh` after a locked hold: the search for cycles through what the hold made count, and the cycle found. -/
def searchHolds (impl : Impl) (s : State) (holder : Nat) (links : List (Nat × Nat)) (dead : Array Nat) (joins : List Nat) :
    State × Option Claim :=
  -- `takeHolds`'s `liveEdges`: the dead tasks whose edges `algorithmEdgeLive` counts without the task itself.
  let liveEdges := dead.toList.filterMap fun j => do
    let c := s.cells[j]!
    let row := s.records[← recordOf? s c.key]!
    guard (c.slot >= 2 && (impl.retain || (if c.slot == 3 then creationRunning row else algorithmOwnLive impl row)))
    cellToken? s j
  let fresh : Fresh := {
    tokens := links.map (·.1) ++ dead.toList.filterMap (cellToken? s), joins := joins
    links := if impl.holdForeignCycle then [] else links.map fun (t, _) => (holder, t)
    revived := dead.toList.filterMap (cellToken? s), liveEdges}
  searchJoins impl s (some fresh) impl.holdSkipsPending

/--
A hold whose own check found a cycle stops counting in that step: its links (`unlinkM`), the holder lists, the joins
below it that only it kept counting, and the oracle's rows of it. Its task fails at once, so its release is next
(phase 7), and a rejected inner job is not published.
-/
def rejectHold (impl : Impl) (s : State) (i holder : Nat) (held : List Nat) (links : List (Nat × Nat)) : State :=
  let (s, _, t) := s.apply "unlink" s.table encodeUnit (tableOnly (unlinkM holder (links.map (·.1))))
  let s := applyTable impl s t 0
  let s := held.foldl (init := s) fun s j => setCell s j {s.cells[j]! with holders := s.cells[j]!.holders.filter (· != i)}
  let s := {s with holdRows := s.holdRows.filter fun (h, d) => !(h == i && held.contains d)}
  let s := suspendDead impl s (deadCells s (cellCounts s) false [] #[] held)
  setCell s i {s.cells[i]! with phase := 7, published := false}

/-- A hold that the check after its move rejects also gives back the share that its entry took. -/
def rejectEntered (impl : Impl) (s : State) (i : Nat) : State :=
  let c := s.cells[i]!
  let held := heldCells c true
  match cellToken? s i, recordOf? s c.key with
  | some holder, some r =>
    let s := rejectHold impl s i holder held (holdLinks s held)
    let record := s.records[r]!
    markDue impl (setCell (setRecord s r {record with count := record.count - 1}) i {s.cells[i]! with share := false}) r
  | _, _ => s

/-- Cell `i`'s phase on its entry into `life`: a holder whose hold's links count with another life moves them first. -/
def enteredPhase (s : State) (i life : Nat) : Nat :=
  let c := s.cells[i]!
  if !c.inputs.isEmpty && c.holdLife != life + 1 then 8 else 4

/--
A holder's own locked step after its entry into a life that its hold's links do not count with (kind 20): its kept
links move into that life (`reviveLinksM`), and when it had any the hold's check follows, since the move can make a
join or an edge count again. A cycle rejects the hold, which gives back the share that its entry took.
-/
def moveLinks (impl : Impl) (s : State) (i : Nat) : Except Violation (Option Move) := do
  if s.lock != 0 || s.admitted != 0 then return none
  let c := s.cells[i]!
  let some holder := cellToken? s i | return none
  let some r := recordOf? s c.key | return none
  let s := closeGate impl s
  invariantI impl s "a holder's move of its links"
  let before := s
  let moved := s.table.keptLinks.getD holder []
  let s := if impl.keptLinksStay || impl.holdCheckInSettle then s else
    let (s, _, t) := s.apply "reviveLinks" s.table encodeUnit (tableOnly (reviveLinksM holder r))
    applyTable impl s t 0
  let s := setCell s i {s.cells[i]! with phase := 4}
  let judged := oracleHold before s
  let fresh : Fresh := {
    tokens := (holdLinks s (heldCells c true)).map (·.1)
    moved := if impl.holdForeignCycle then [] else moved.map (holder, ·)}
  let search := !moved.isEmpty && s.counter != 0 && !impl.reviveNoSearch && !impl.holdCheckInSettle
  let (after, claim?) := if search then searchJoins impl s (some fresh) impl.holdSkipsPending else (s, none)
  let second ← checkVerdict impl s (.hold judged) (fun _ => judged.expected) claim? (fun _ => judged.allowed)
  return good impl i 20 .read
    (noteSecond (reopen impl (if claim?.isSome then rejectEntered impl after i else after)) second)

/--
The locked `settle`: the end of a life whose retire is due, then the revival that an entrant who found no share
waits for, which first ends a life whose creation and job ended. The swept systems hold no revival. The entrants that
waited, and `entrant?`, enter the revived life. A revival makes nothing count again, judged against `before`: a later
life brings back no edge of an earlier one, and each holder moves its links into the life in its own step.
-/
def lockedSettle (impl : Impl) (before s : State) (id : Nat) (entrant? : Option Nat := none) :
    Except Violation State := do
  let r := s.records[id]!
  let due := retireDue impl r
  let s := if due then finishLife impl (setRecord s id {r with live := false, joinable := false}) id else s
  let r := s.records[id]!
  if !(r.count > 0 && !r.joinable) then return s
  if !s.family then
    -- Only a control that ignores the count retires a life with shares left, and the swept systems take no revival.
    if due then return s
    broken 0 s!"record {id} needs a revival, which the swept systems do not take"
  let s := if r.live && !algorithmOwnLive repaired r then
      finishLife impl (setRecord s id {r with live := false, joinable := false}) id
    else s
  let (s, _, t) := s.apply "revive" s.table encodeUnit (tableOnly (reviveM id))
  let s := applyTable impl s t 0
  let r := s.records[id]!
  let lives := r.lives + if r.live then 0 else 1
  let s := setRecord s id {r with live := true, joinable := true, lives := lives}
  let waiting := (List.range s.cells.size).filter fun i => s.cells[i]!.key == r.key && s.cells[i]!.phase == 3
  let entrants := entrant?.toList ++ waiting
  let s := entrants.foldl (init := s) fun s i =>
    setCell s i {s.cells[i]! with phase := enteredPhase s i lives, life := lives}
  if checking impl 3 && (oracleHold before s).expected then broken 3 "a revival closes a cycle"
  let holds := if impl.holdCheckInSettle then entrants.filter (s.cells[·]!.phase == 8) else []
  if holds.isEmpty then return s
  let before := s
  let s := holds.foldl (init := s) fun s i => match cellToken? s i with
    | some holder =>
      let (s, _, t) := s.apply "reviveLinks" s.table encodeUnit (tableOnly (reviveLinksM holder id))
      let s := applyTable impl s t 0
      setCell s i {s.cells[i]! with phase := 4}
    | none => s
  let judged := oracleHold before s
  let fresh : Fresh := {
    tokens := holds.flatMap fun i => (holdLinks s (heldCells s.cells[i]! true)).map (·.1)
    moved := holds.flatMap fun i => match cellToken? s i with
      | some holder => (holdLinks s (heldCells s.cells[i]! true)).map fun (t, _) => (holder, t)
      | none => []}
  let (after, claim?) := if s.counter != 0 then searchJoins impl s (some fresh) else (s, none)
  let second ← checkVerdict impl s (.hold judged) (fun _ => judged.expected) claim? (fun _ => judged.allowed)
  return noteSecond (if claim?.isSome then holds.foldl (rejectEntered impl) after else after) second

/-- A refused settle's locked section (kind 8), which closes the gate. -/
def settleStep (impl : Impl) (s : State) (id : Nat) : Except Violation (Option Move) := do
  let r := s.records[id]!
  if !r.settle || r.fast != 2 || impl.refusedLost || s.lock != 0 || s.admitted != 0 then return none
  let s := closeGate impl s
  invariantI impl s "a refused settle"
  let s ← lockedSettle impl s (setRecord s id {s.records[id]! with settle := false, fast := 0}) id
  return good impl id 8 .read (reopen impl s)

/--
A refused hold's or inner job's locked section (kind 14), which closes the gate: its apply, then the whole
`takeHolds`, its search, and for a hold its entry into its record (`enterLocked`) with the revival it may need. The
search runs whenever a join counts; rule 1 in the table decides whether the hold made anything count from a new key.
-/
def holdLocked (impl : Impl) (s : State) (i : Nat) (start : Bool) : Except Violation (Option Move) := do
  let c := s.cells[i]!
  let some holder := cellToken? s i | return none
  let some holderRecord := recordOf? s c.key | return none
  let held := heldCells c start
  let marked := held.filter fun j => s.cells[j]!.mark
  let revived := deadCells s (cellCounts s) false [] #[] marked
  let joins := revived.toList.flatMap (cellJoins s)
  let deferApply := impl.applyInsideHold && start && !joins.isEmpty
  let s := if impl.markNoClose then s else {s with closed := true}
  let s := if deferApply then s else applyQueued impl s
  invariantI impl s "a locked hold"
  let dead := if s.counter != 0 then deadCells s (cellCounts s) true [] #[] held else #[]
  let links := holdLinks s held
  let keep := holdKeeps impl s holderRecord
  let s := if start then setCell s i {s.cells[i]! with holdLife := holdLifeNow s holderRecord} else s
  let (s, u, t) := s.apply "hold" s.table encodeHold (holdM holder holderRecord links joins keep)
  let s := applyTable impl s t u.endedJoins
  let s := {s with counter := s.counter + u.value.resumed}
  let s := if deferApply then applyQueued impl s else s
  let rows := s.holdRows
  let s := recordHolds (consHolder s i held) i held
  let s := if held.isEmpty then s else raiseEpoch s
  let s := if marked.isEmpty then s else markCells s [i]
  let s := if start then s else setCell s i {s.cells[i]! with published := true}
  let view := s
  let judged := oracleHold {view with holdRows := rows} view
  let (s, claim?) := if s.counter != 0 then searchHolds impl s holder links dead joins else (s, none)
  let second ← checkVerdict impl view (.hold judged) (fun _ => judged.expected) claim? (fun _ => judged.allowed)
  let s := noteSecond (setCell s i {s.cells[i]! with hold := 0}) second
  if claim?.isSome then return good impl i 14 .read (reopen impl (rejectHold impl s i holder held links))
  if !start then return good impl i 14 .read (reopen impl s)
  let r := s.records[holderRecord]!
  let joinable := r.joinable && r.count != 0
  let entered := setCell (setRecord s holderRecord {r with count := r.count + 1, joinable := joinable}) i
    {s.cells[i]! with phase := enteredPhase s i r.lives, share := true, life := r.lives}
  if joinable then return good impl i 14 .read (reopen impl entered)
  return good impl i 14 .read (reopen impl (← lockedSettle impl s entered holderRecord (some i)))

/--
A hold's or an inner job's gate steps: its admission with its read of the held cells' marks and, when one is
marked, its leave, in one step (kind 12); its commit's first write (kind 21) and the rest of its commit (kind 13); or,
refused, its locked section. The control reads the marks in a step of its own before the admission, which decides on
that read; another publishes the inner job in a step of its own after the commit's leave (kind 19). The oracle judges
an admitted commit as a hold that checks nothing.
-/
def holdStep (impl : Impl) (s : State) (i : Nat) (start : Bool) : Except Violation (Option Move) := do
  let c := s.cells[i]!
  let marked := (heldCells c start).any fun j => s.cells[j]!.mark
  match c.hold with
  | 0 =>
    if impl.markReadBeforeAdmit && start then
      return good impl i 12 .counter (setCell s i {c with hold := if marked then 4 else 3})
    return good impl i 12 .read <| if s.closed || marked then setCell s i {c with hold := 2}
      else {setCell s i {c with hold := 1} with admitted := s.admitted + 1}
  | 3 | 4 =>
    return good impl i 12 .read <| if s.closed || c.hold == 4 then setCell s i {c with hold := 2}
      else {setCell s i {c with hold := 1} with admitted := s.admitted + 1}
  | 1 => return good impl i 21 .read (holdFirst impl s i start)
  | 6 =>
    let after := holdCommit impl s i start
    let judged := oracleHold {after with holdRows := s.holdRows} after
    discard <| checkVerdict impl after (.hold judged) (fun _ => judged.expected) none
    return good impl i 13 .read after
  | 2 =>
    if s.lock != 0 || (s.admitted != 0 && !impl.markNoClose) then return none
    holdLocked impl s i start
  | 5 => return good impl i 19 .read (setCell s i {c with hold := 0, published := true})
  | _ => return none

/-- A cell's end (kind 17), `releaseCell`: under the lock when it is marked, with the dead walk below it. -/
def endCell (impl : Impl) (s : State) (i : Nat) : Except Violation (Option Move) := do
  let c := s.cells[i]!
  let ended := {c with phase := if c.share then 5 else 6}
  if !c.mark then return good impl i 17 .read (setCell s i ended)
  if s.lock != 0 || s.admitted != 0 then return none
  let s := closeGate impl s
  invariantI impl s "a marked task's release"
  let s := setCell s i ended
  return good impl i 17 .read (reopen impl (suspendDead impl s (deadCells s (cellCounts s) false [] #[] [i])))

/--
The steps of a hold family cell that makes no request: its start once its inputs are registered (kind 11), its
hold of them, its entry into its record (kind 15), the revival that an entry with no share waits for (kind 16), the
move of its hold's links into the life it entered (kind 20), a bind task's hold of its inner job, its end once its
inputs and inner job ended (kind 17), or at once after its hold found a cycle, and its share's release (kind 18).
-/
def cellSteps (impl : Impl) (s : State) (i : Nat) : Except Violation (Option Move) := do
  let c := s.cells[i]!
  if c.slot >= 2 then return none
  let some r := recordOf? s c.key | return none
  match c.phase with
  | 0 =>
    unless c.inputs.all (fun j => cellStarted s s.cells[j]!) do return none
    return good impl i 11 .read (setCell s i {c with phase := if c.inputs.isEmpty then 2 else 1})
  | 1 => holdStep impl s i true
  | 2 =>
    let record := s.records[r]!
    let joinable := record.joinable && record.count != 0
    let s := setRecord s r {record with count := record.count + 1, joinable := joinable}
    return good impl i 15 .read (setCell s i {c with
      phase := if joinable then enteredPhase s i record.lives else 3, share := true, life := record.lives})
  | 3 =>
    if s.lock != 0 || (s.admitted != 0 && !impl.revivalNoClose) then return none
    let s := if impl.revivalNoClose then s else closeGate impl s
    invariantI impl s "a revival"
    return good impl i 16 .read (reopen impl (← lockedSettle impl s s r))
  | 4 =>
    if !c.inner.isEmpty && !c.published then
      unless c.inner.all (fun j => cellStarted s s.cells[j]!) do return none
      return ← holdStep impl s i false
    unless (c.inputs ++ c.inner).all (fun j => cellDone s s.cells[j]!) do return none
    endCell impl s i
  | 5 =>
    let record := s.records[r]!
    let s := setRecord s r {record with count := record.count - 1}
    return good impl i 18 .read (markDue impl (setCell s i {c with phase := 6, share := false}) r)
  | 7 => endCell impl s i
  | 8 => moveLinks impl s i
  | _ => return none

def completeRequest (s : State) (id error : Nat) : State := Id.run do
  let q := s.requests[id]!
  -- A done request keeps only what its slot's joins still read: a root's key, else owner and kind.
  let s := setRequest s id <| if q.owner == 0 then {key := q.key, pc := .done}
    else {key := 0, owner := q.owner, kind := q.kind, pc := .done}
  if q.owner == 0 then return s
  let owner := q.owner - 1
  let r := s.records[owner]!
  let r := match q.kind with
    | 2 => {r with
        contChild := 0
        cont := if error == 0 then .ready else .finishing
        contPos := r.contPos + if error == 0 then 1 else 0
        contError := error}
    | 3 => {r with
        dcontChild := 0
        dcont := if error == 0 then .ready else .finishing
        dcontPos := r.dcontPos + if error == 0 then 1 else 0}
    | _ => {r with
        child := 0
        pos := r.pos + if error == 0 then 1 else 0
        stage := if error == 0 then r.stage else .aborting
        creationError := error}
  return setRecord s owner r

def returnJob (impl : Impl) (s : State) (id : Nat) : State :=
  let q := s.requests[id]!
  if q.newCreation then
    let s := setRequest s id {q with pc := .creating}
    {s with records := s.records.modify q.target fun r => {r with stage := .creating}}
  else if q.awaitJob then
    setRequest s id {q with pc := if impl.earlyShare && q.kind >= 2 then .earlyRelease else .waiting}
  else completeRequest s id 0

/--
A continuation's join: `joinScope` marks its task after the join's drain, and in the hold family each cell that
holds it (`markLoop`); `.ok` lists the join.
-/
def markTaskJoin (s : State) (q : RequestRow) (level : Nat) : State :=
  if q.owner == 0 || q.kind < 2 then s else
    let r := s.records[q.owner - 1]!
    let s := setRecord s (q.owner - 1) <| if q.kind == 3 then {r with dcontJoins := max r.dcontJoins level}
      else {r with contJoins := max r.contJoins level}
    match contCell? s (q.owner - 1) q.kind with
    | some i => markCells s [i]
    | none => s

/--
Records the request's edge with `mark` (1 when added without the lock), and whether the row is new: a
repeated fetch of one key from one slot shares its row.
-/
def consEdge (impl : Impl) (s : State) (q : RequestRow) (mark : Nat) : State × Bool :=
  if q.owner == 0 then (s, false) else
    let r := s.records[q.owner - 1]!
    let present := !(impl.onlyWithJoin && s.counter == 0) &&
      !(impl.omitEarly && q.kind >= 2 && creationRunning r)
    let edge : EdgeRow := {source := q.owner - 1, key := q.key, target := q.target, kind := q.kind, present := present, mark := mark}
    -- Readers see each source's edges in cons order and the set of sources unordered, so the array
    -- keeps sources sorted and a repeated fetch adds no distinguishable state.
    if s.edges.any (fun e => {e with mark := mark} == edge) then (s, false) else
      let i := (s.edges.findIdx? (·.source > edge.source)).getD s.edges.size
      ({s with edges := s.edges.insertIdx! i edge}, true)

def ownsEdge (q : RequestRow) (e : EdgeRow) : Bool :=
  q.edgeAdded && e.source == q.owner - 1 && e.key == q.key && e.target == q.target && e.kind == q.kind

/-- A check that finds a cycle removes the edge its request added; a row an earlier fetch shares stays. -/
def dropEdge (s : State) (q : RequestRow) : State :=
  {s with edges := s.edges.filter (!ownsEdge q ·)}

/--
The state before every unfinished locked section, for a lock-free verdict. The only section that the
model splits into steps is a join, unfinished from `.miss` until its scan ends, whether or not it
still holds the lock. Of its writes before the scan, the oracle reads only the edge recorded at its
`joinCons`; its fact comes with the scan.
-/
def lockFreeView (s : State) : State :=
  {s with trail := s.trail.filter fun e => !(s.requests.any fun q => q.pc == .joinScan && recordedBy s q e)}

/-- The request's edge is cleared (mark 0): by the owner's compare-and-set, or at the end of its own check. -/
def settleEdge (s : State) (q : RequestRow) : State :=
  {s with edges := s.edges.map fun e => if ownsEdge q e then {e with mark := 0} else e}

/-- A fetch check flags (1 → 2) each pending edge of a record whose edges its search read. -/
def flagVisited (s : State) (visited : Array Nat) : State :=
  {s with edges := s.edges.map fun e => if e.mark == 1 && visited.contains e.source then {e with mark := 2} else e}

def beginAttempt (sys : System) (impl : Impl) (s : State) (id : Nat) : Except Violation State := do
  let q := s.requests[id]!
  if checking impl 1 && s.records.any (fun r => r.key == q.key &&
      (r.stage == .reserved || r.stage == .creating || r.stage == .inserted)) then
    broken 1 s!"two overlapping creations of key {q.key}"
  let target := s.records.size
  let r : RecordRow := {
    key := q.key
    parent := q.owner
    stack := q.key + 1 + (sys.programs.size + 1) * q.stack
    request := id
    parentLife := q.life}
  -- Each record owns one request slot per kind, so a request's index does not depend on issue order.
  let slots := (List.range 3).map fun k => ({key := 0, owner := target + 1, kind := k + 1, pc := .done} : RequestRow)
  let s := {s with records := s.records.push r, requests := s.requests ++ slots.toArray}
  let q := {q with target := target, newCreation := true}
  if impl.old || q.owner == 0 then return returnJob impl (setRequest s id q) id
  return setRequest s id {q with pc := .edge}

/--
The records whose edges a fetch check's search reads, from a second run of the same check with a
reader that notes each record.
-/
def fetchVisits (impl : Impl) (s : State) (source : Nat) (target : Target Nat Nat) : Array Nat :=
  let R := modelReaders impl s (fetch := true)
  let edges (r : Nat) : StateT ModelTable (StateM (Array Nat)) (List (Target Nat Nat × Option Nat)) := do
    modifyThe (Array Nat) (·.push r)
    return (R.edges r).run
  let search := checkFetchM edges (viaId R.ended) (viaId R.jobEnded) (viaId R.snapEnded) snapIdentity
    R.snapTokens (viaId R.joinLife) (viaId R.token) source target R.holdersByLife
  (Id.run ((search.run (makeTable impl s)).run #[])).2

/-- The cell that a `.task` token names once it is registered: a cell with no request, or a continuation's. -/
def tokenCell? (s : State) (id : Nat) : Option Nat := do
  let i ← (if id ≥ cellBase then pure (id - cellBase)
    else if id < 2 then none else contCell? s ((id - (2 + id % 2)) / 2) (2 + id % 2))
  guard (cellStarted s (← s.cells[i]?))
  return i

/-- The cell of a continuation task's join, whose `joinLife` reads that cell's `countsBy`. -/
def joinCell? (s : State) (id : Nat) : Option Nat := do
  let j ← s.joins[id]?
  let q ← s.requests[j.request]?
  guard (q.owner != 0 && q.kind >= 2)
  let i ← contCell? s (q.owner - 1) q.kind
  guard (cellStarted s (← s.cells[i]?))
  return i

/--
The cells whose `countsBy` a fetch check's `readEdges` reads for record `r`: each task edge that it does not skip as
another fetch's pending edge, once the record is in a life and its creation published or failed.
-/
def edgeAsks (s : State) (r : Nat) : List Nat :=
  match s.records[r]? with
  | none => []
  | some record =>
    if !record.live || !(record.stage == .success || record.stage == .failure) then [] else
      s.edges.toList.filterMap fun e => do
        guard (e.source == r && e.present && e.mark == 0 && e.kind >= 2)
        let i ← contCell? s r e.kind
        guard (cellStarted s (← s.cells[i]?))
        return i

/--
The cells whose `countsBy` a fetch check's readers read, from a second run of the same check with readers that note
them: its edges', tokens' and task joins' cells.
-/
def fetchAsks (impl : Impl) (s : State) (source : Nat) (target : Target Nat Nat) : Array Nat :=
  let R := modelReaders impl s (fetch := !impl.countPending)
  let edges (r : Nat) : StateT ModelTable (StateM (Array Nat)) (List (Target Nat Nat × Option Nat)) := do
    modifyThe (Array Nat) (· ++ (edgeAsks s r).toArray)
    return (R.edges r).run
  let token (id : Nat) : StateT ModelTable (StateM (Array Nat)) (Option TokenView) := do
    if let some i := tokenCell? s id then modifyThe (Array Nat) (·.push i)
    return (R.token id).run
  let joinLife (id : Nat) : StateT ModelTable (StateM (Array Nat)) JoinLife := do
    if let some i := joinCell? s id then modifyThe (Array Nat) (·.push i)
    return (R.joinLife id).run
  let search := checkFetchM edges (viaId R.ended) (viaId R.jobEnded) (viaId R.snapEnded) snapIdentity
    R.snapTokens joinLife token source target R.holdersByLife
  (Id.run ((search.run (makeTable impl s)).run #[])).2

/--
A fetch's locked `check`. It skips other fetches' marked edges, reads its own, and flags the pending
ones it read; a cycle it finds removes the request's edge in the same step, else the edge is cleared. Each
`countsBy` that it reads marks the cells it walked when it finds them not counting (`walkedMarks`).
With `searched?`, the state of a split check's search, it is that check's report (`splitCheckMoves`).
-/
def fetchCheck (impl : Impl) (s : State) (id : Nat) (q : RequestRow) (emit : State → Option Move)
    (searched? : Option State := none) : Except Violation (Option Move) := do
  let target : Target Nat Nat := .key (if impl.attemptsAsKeys then q.target else q.key)
  let view := if impl.countPending then s else settleEdge s q
  let R := modelReaders impl view (fetch := !impl.countPending)
  let before? := searched?.map fun s =>
    modelReaders impl (if impl.countPending then s else settleEdge s q) (fetch := !impl.countPending)
  let visited := if impl.countPending then #[] else match before? with
    | none => fetchVisits impl view (q.owner - 1) target
    | some before =>
      (splitReads before R (q.owner - 1) target (!impl.noSecondRead) (makeTable impl s)).2.reported.toArray
  let marks := walkedMarks view (fetchAsks impl view (q.owner - 1) target)
  let emit := fun s => emit (setDead s marks)
  let (s, u, t) := s.apply "checkFetch" (makeTable impl s) encodeCycle
    (nameKeysIn (Option.map fun v => {v with name := nameKeys impl s v.name})
      (R.checkFetchAfter before? (q.owner - 1) target (!impl.noSecondRead)))
  let verdictView := fetchView s q
  let claim? := u.value.map .ofVerdict
  let second ← checkVerdict impl verdictView (.edge q) (fun _ => oracleFetch verdictView q) claim?
    (fun _ => oracleFetchWalk verdictView q)
  -- Where property 3 is judged, a verdict that passes it found a cycle exactly when the check refused the edge.
  let stop := if checking impl 3 then claim?.isSome
    else oracleFetch verdictView q || claim?.isSome && oracleFetchWalk verdictView q
  let s := noteSecond (if stop then stopTrail s q else s) second
  let s := installFinished impl (flagVisited (claimRetired (applyTable impl s t u.endedJoins) u.finished) visited) u.finished
  if u.value.isSome then
    let s := if impl.edgeKept then settleEdge s q else dropEdge s q
    if q.newCreation then
      let s := setRequest s id {q with pc := .creating, edgeAdded := false}
      return emit {s with records := s.records.modify q.target fun r =>
        {r with stage := .aborting, creationError := 2}}
    return emit (completeRequest s id 2)
  return emit (returnJob impl (setRequest (settleEdge s q) id {q with edgeAdded := false}) id)

/-- `q`'s join from its scan on `s`, or with `before?` its split scan's report on `s` (`IdReaders.joinAfter`). -/
def requestJoin {n : Type → Type} [Monad n] [TableStore Nat Nat n] (impl : Impl) (s : State) (q : RequestRow)
    (before? : Option IdReaders) : n (Outcome (Except (Verdict Nat Nat) JoinId)) :=
  (modelReaders impl s).joinAfter before? (!impl.noSecondRead) q.target (searchStack impl s q)
    (if q.owner == 0 then none else some (q.owner - 1))
    (if q.owner == 0 then none else taskToken (q.owner - 1) q.kind) (q.owner != 0 && q.kind >= 2)
    (if impl.noStackKeys then some []
      else if impl.stackAcrossLives || impl.allStackKeys then
        some (byKeyStamps (makeTable impl s) (searchStack impl s q))
      else if impl.stampAtJoin then
        some ((stackRecords s q).map fun (r, _) => (s.records[r]!.key, r, s.records[r]!.lives))
      else none)

/--
A join's locked scan, the end of its section. With `searched?`, the state of a split scan's search, it is that scan's
report (`splitCheckMoves`).
-/
def joinScan (impl : Impl) (s : State) (id : Nat) (q : RequestRow) (emit : State → Option Move)
    (searched? : Option State := none) : Except Violation (Option Move) := do
  let s := if impl.closeAfterDrain then {s with closed := true} else s
  invariantI impl s "a join's scan"
  let (s, u, t) := s.apply "join" (makeTable impl s) encodeJoin
    (nameKeysIn (Except.mapError fun v => {v with name := nameKeys impl s v.name})
      (requestJoin impl s q (searched?.map (modelReaders impl ·))))
  let claim? := match u.value with
    | .error v => some (Claim.ofVerdict v)
    | .ok _ => none
  let second ← checkVerdict impl s (.join q) (fun _ => oracleJoin s q) claim? (fun _ => oracleJoinWalk s q)
  -- Where property 3 is judged, a verdict that passes it found a cycle exactly when the scan refused the join.
  let found := if checking impl 3 then claim?.isSome else oracleJoin s q
  let s := noteSecond (if found then stopTrail s q else s) second
  let s := installFinished impl (claimRetired (applyTable impl s t u.endedJoins id) u.finished) u.finished
  let s := {s with lock := 0}
  match u.value with
  | .error _ => return emit (reopen impl (completeRequest (if impl.edgeKept then s else dropEdge s q) id 2))
  | .ok jid =>
    let fact : FactRow :=
      {request := id, key := q.key, stack := q.stack, owner := q.owner, kind := q.kind, target := q.target, life := q.life}
    -- The oracle's own verdict rejects the join, whatever the store returned.
    let facts := if found || s.facts.contains fact then s.facts else
      let i := (s.facts.findIdx? (fact.code < ·.code)).getD s.facts.size
      s.facts.insertIdx! i fact
    let s := if impl.debitAtScan then {s with counter := s.counter - 1} else s
    return emit <| reopen impl <|
      setRequest (markTaskJoin {s with facts := facts} q 2) id {q with pc := .promise, joinId := jid, edgeAdded := false}

def requestStep (sys : System) (impl : Impl) (s : State) (id : Nat) :
    Except Violation (Option Move) := do
  let q := s.requests[id]!
  let free := s.lock == 0
  let emit := good impl id 0 q.pc
  match q.pc with
  | .done | .creating => return none
  | .read =>
    if (stackValues (sys.programs.size + 1) q.stack).contains q.key then
      return emit (completeRequest s id 2)
    if s.store[q.key]! == 0 then return emit (setRequest s id {q with pc := .miss})
    let q := {q with target := s.store[q.key]! - 1}
    let s := setRequest s id q
    return emit (if q.owner == 0 then returnJob impl s id else setRequest s id {q with pc := .edge})
  | .miss =>
    if !free && !impl.old then return none
    if impl.old then return emit (← beginAttempt sys impl s id)
    let (s, u, t) := s.apply "reserve" (makeTable repaired s) encodeReserve
      (reserveM q.key (s.store[q.key]! != 0) (if q.owner == 0 then none else some (q.owner - 1)))
    match u.value with
    | .stored =>
      let s := applyTable repaired s t 0
      let q := {q with target := s.store[q.key]! - 1}
      let s := setRequest s id q
      return emit (reopen impl (if q.owner == 0 then returnJob impl s id else setRequest s id {q with pc := .edge}))
    | .reserved target =>
      unless target == s.records.size do broken 0 "reserve did not allocate the next record"
      let s ← beginAttempt sys impl s id
      return emit (reopen impl (applyTable repaired s t 0))
    | .mustJoin target =>
      if checking impl 4 && s.records[target]!.stage == .failure then
        broken 4 s!"later request joined failed attempt {target}"
      let s := applyTable repaired s t 0
      let s := if impl.markBeforeDrain then markTaskJoin s q 1 else s
      return emit <| setRequest {s with lock := id + 1, closed := s.closed || !impl.closeAfterDrain} id
        {q with target := target, pc := .drain}
  | .drain =>
    if s.admitted != 0 && !impl.noDrain then return none
    let s := if impl.noApply then s else applyQueued impl s
    let s := if impl.markBeforeDrain then s else markTaskJoin s q 1
    return emit <| setRequest {s with counter := s.counter + 1} id
      {q with pc := if q.owner == 0 then .joinScan else .joinCons}
  | .edge =>
    let (s, added) := consEdge impl s q 1
    return emit (setRequest (recordTrail s q) id {q with pc := .counter, edgeAdded := added})
  | .counter => return emit (setRequest s id {q with pc := if s.counter == 0 then .mark else .check})
  | .mark =>
    -- The owner's clear is a compare-and-set 1 → 0: a mark that a skipping check flagged sends it to its own check.
    if s.edges.any (fun e => ownsEdge q e && e.mark == 2) then
      return emit (setRequest s id {q with pc := .check})
    let verdictView := fetchView (lockFreeView s) q
    discard <| checkVerdict impl verdictView (.edge q) (fun _ => oracleFetch verdictView q) none
    -- Where property 3 is judged, a verdict that passes it found no cycle.
    let s := if !checking impl 3 && oracleFetch verdictView q then stopTrail s q else s
    return emit (returnJob impl (setRequest (settleEdge s q) id {q with edgeAdded := false}) id)
  | .check =>
    if !free then return none
    if s.counter > 0 then invariantI impl s "a fetch's check"
    fetchCheck impl s id q (emit ∘ reopen impl)
  | .joinCons =>
    let s := if impl.closeAfterDrain then {s with closed := true} else s
    let (s, added) := consEdge impl s q 0
    return emit (setRequest (recordTrail s q) id {q with pc := .joinScan, edgeAdded := added})
  | .joinScan => joinScan impl s id q emit
  | .promise =>
    let r := s.records[q.target]!
    if !r.published then return none
    if q.owner == 0 then return emit (setRequest s id {q with pc := .endJoin})
    if r.creationError != 0 then return emit (completeRequest s id r.creationError)
    return emit (returnJob impl s id)
  | .endJoin =>
    if !free then return none
    let (s, u, t) := s.apply "endJoin" (makeTable impl s) encodeUnit (endJoinM q.joinId)
    let s := applyTable impl s t u.endedJoins
    let s := {s with facts := s.facts.filter (·.request != id)}
    let r := s.records[q.target]!
    return emit (reopen impl (if r.creationError == 0 then returnJob impl s id else completeRequest s id r.creationError))
  | .earlyRelease =>
    let r := s.records[q.owner - 1]!
    let share := if q.kind == 3 then r.dcontShare else r.contShare
    let r := if q.kind == 3 then {r with dcontShare := false} else {r with contShare := false}
    let s := setRequest s id {q with pc := .waiting}
    let s := setRecord s (q.owner - 1) {r with count := r.count - if share then 1 else 0}
    return emit (if share then markDue impl s (q.owner - 1) else s)
  | .waiting =>
    let r := s.records[q.target]!
    if !r.jobEnded then return none
    return emit (completeRequest s id r.jobError)

def issue (sys : System) (impl : Impl) (s : State) (owner kind : Nat) (op : Op) :
    Except Violation (Option Move) := do
  let r := s.records[owner]!
  let (key, awaitJob) := match op with | .fetch k => (k, false) | .await k => (k, true) | _ => (0, false)
  let q : RequestRow :=
    {key := key, awaitJob := awaitJob, stack := r.stack, owner := owner + 1, kind := kind, life := r.lives}
  let id := sys.roots.size + 3 * owner + (kind - 1)
  let r := match kind with
    | 2 => {r with cont := .busy, contChild := id + 1}
    | 3 => {r with dcont := .busy, dcontChild := id + 1}
    | _ => {r with child := id + 1}
  requestStep sys impl {s with records := s.records.set! owner r, requests := s.requests.set! id q} id

/--
The runtime's `enter`, one atomic update: an entrant that finds no share clears `joinable`, and so
takes the lock and settles.
-/
def spawn (sys : System) (s : State) (id : Nat) (detached : Bool) : State :=
  let enter (r : RecordRow) : RecordRow :=
    {r with count := r.count + 1, joinable := r.joinable && r.count != 0, settle := r.settle || r.count == 0}
  {s with records := s.records.modify id fun r =>
    if detached then
      if r.dcont != .absent || (sys.detachedOf r.key).isEmpty then r
      else {enter r with dcont := .ready, dcontShare := true}
    else
      if r.cont != .absent || sys.continuations[r.key]!.isEmpty then r
      else {enter r with cont := .ready, contShare := true}}

def recordStep (sys : System) (impl : Impl) (s : State) (id : Nat) : Except Violation (Option Move) := do
  let r := s.records[id]!
  let emit := good impl id 1 .creating
  match r.stage with
  | .creating =>
    if r.child != 0 then return none
    if let some op := sys.programs[r.key]![r.pos]? then
      match op with
      | .fetch _ | .await _ => issue sys impl s id 1 op
      | .spawn | .spawnDetached =>
        let s := spawn sys s id (op == .spawnDetached)
        return emit (setRecord s id {s.records[id]! with pos := r.pos + 1})
      | .fail => return emit (setRecord s id {r with stage := .aborting, creationError := 3 + 2 * id})
    else
      let s := spawn sys s id false
      return emit (setRecord s id {s.records[id]! with stage := .inserted, hasJob := true})
  | .inserted =>
    if s.lock != 0 then return none
    let (s, _, t) := s.apply "complete" (makeTable repaired s) encodeUnit (tableOnly (completeM r.key id))
    let s := setRecord (applyTable repaired s t 0) id {r with stage := .success, published := true}
    -- `publishJob` inserts the job into the store in the locked section of `completeM`, after it.
    let s := {s with store := s.store.set! r.key (id + 1)}
    let s := if impl.releaseKeys then finish repaired s id else s
    let s := if impl.releaseJoins then
        let t := makeTable impl s
        let removed := t.joins.foldl (fun n _ j => n + if j.target == id then 1 else 0) 0
        applyTable impl s {t with joins := t.joins.filter fun _ j => j.target != id} removed
      else s
    return emit (reopen impl s)
  | .aborting =>
    if s.lock != 0 && !impl.old then return none
    let (s, u, t) := s.apply "fail" (makeTable repaired s) encodeUnit (failM r.key id)
    let t := if impl.retainFailure then {t with reservations := t.reservations.insert r.key id} else t
    return emit (reopen impl (setRecord (applyTable repaired s t u.endedJoins) id
      {r with stage := .failure, published := impl.publishFailure}))
  | .success | .failure =>
    -- The runtime resolves the promise, then leaves (`leavePublished`, or `leave` after a failure),
    -- then returns to the creation's request. The leave also runs the finish map of an ended job.
    if r.creationLeft then return none
    let s := markDue impl (setRecord s id {r with
      creationLeft := true, count := r.count - 1, jobDone := r.jobDone || r.hasJob && r.jobEnded}) id
    if r.stage == .failure then return emit (completeRequest s r.request r.creationError)
    let q := s.requests[r.request]!
    return emit (returnJob impl (setRequest s r.request {q with newCreation := false}) r.request)
  | _ => return none

/-- A continuation task's end (`releaseCell`): its scope ends before its share's release. -/
def endTask (s : State) (id : Nat) (detached : Bool) : State :=
  let r := s.records[id]!
  setRecord s id (if detached then {r with dcont := .ended} else {r with cont := .ended})

def releaseCont (s : State) (id : Nat) (detached : Bool) : State :=
  let r := s.records[id]!
  if detached then
    let count := r.count - if r.dcontShare then 1 else 0
    setRecord s id {r with dcont := .done, dcontShare := false, count := count}
  else
    let count := r.count - if r.contShare then 1 else 0
    setRecord s id {r with
      cont := .done
      contShare := false
      count := count
      jobError := if r.jobError != 0 then r.jobError else r.contError}

def continuationStep (sys : System) (impl : Impl) (s : State) (id : Nat) (detached : Bool) :
    Except Violation (Option Move) := do
  let r := s.records[id]!
  let kind := if detached then 3 else 2
  let emit := good impl id kind .read
  let (state, pos, program, share, joins) := if detached then
      (r.dcont, r.dcontPos, sys.detachedOf r.key, r.dcontShare, r.dcontJoins)
    else (r.cont, r.contPos, sys.continuations[r.key]!, r.contShare, r.contJoins)
  let taskEnd : Except Violation (Option Move) := do
    let cell? := contCell? s id kind
    let marked := match cell? with
      | some i => s.cells[i]!.mark
      | none => joins != 0
    if !marked then return emit (endTask s id detached)
    -- A marked task's release walks the holder lists and suspends joins in the table, so it closes the gate.
    if s.lock != 0 || s.admitted != 0 then return none
    let s := closeGate impl s
    invariantI impl s "a marked task's release"
    let s := endTask s id detached
    let s := match cell? with
      | some i => suspendDead impl s (deadCells s (cellCounts s) false [] #[] [i])
      | none => if joins == 2 then suspendRecordJoins impl s id else s
    return emit (reopen impl s)
  match state with
  | .ready =>
    if let some op := program[pos]? then issue sys impl s id kind op
    else taskEnd
  | .finishing => taskEnd
  | .ended =>
    let s := releaseCont s id detached
    return good impl id kind .done (if share then markDue impl s id else s)
  | _ => return none

def backgroundStep (impl : Impl) (s : State) (id : Nat) : Option Move := Id.run do
  let r := s.records[id]!
  if r.hasJob && !r.jobEnded && (r.cont == .absent || r.cont == .done) then
    return good impl id 4 .read (setRecord s id {r with jobEnded := true})
  if r.hasJob && r.creationLeft && r.jobEnded && !r.jobDone then
    let s := setRecord s id {r with jobDone := true}
    return good impl id 5 .read (if impl.lostRetire then s else markDue impl s id)
  return none

def initial (sys : System) : State := finalizeState {
  store := Array.replicate sys.programs.size 0
  requests := sys.roots.map fun key => {key := key}
  cells := sys.cells.map fun c => {key := c.key, slot := c.slot, inputs := c.inputs, inner := c.inner, mark := c.marked}
  prune := sys.prune}

/-- The record's work, read from its trace and lifetimes: its creation, continuations and job ended. -/
def workEnded (r : RecordRow) : Bool :=
  r.creationLeft && (!r.hasJob || r.jobEnded) && !contLive r && !dcontLive r

/-- Every hold family cell that makes no request has released its share. -/
def cellsEnded (s : State) : Bool := s.cells.all fun c => c.slot >= 2 || c.phase == 6

def isComplete (s : State) : Bool :=
  s.requests.all (·.pc == .done) && s.records.all workEnded && cellsEnded s

/-- Wait-graph nodes: requests, then each record's creation, continuation, detached work and job. -/
def waitFor (s : State) (node : Nat) : Option (Nat × Bool) := do
  let n := s.requests.size
  let m := s.records.size
  if node < n then
    let q := s.requests[node]!
    match q.pc with
    | .creating => return (n + q.target, false)
    | .promise => return (n + q.target, true)
    | .waiting =>
      let joined := s.facts.any fun f => f.request == node && f.target == q.target && factLive s f
      return (n + 3 * m + q.target, joined)
    | _ => none
  else
    let slot := (node - n) / m
    let r := s.records[(node - n) % m]!
    match slot with
    | 0 => if r.child == 0 then none else some (r.child - 1, false)
    | 1 => if r.contChild == 0 then none else some (r.contChild - 1, false)
    | 2 => if r.dcontChild == 0 then none else some (r.dcontChild - 1, false)
    | _ =>
      if !r.creationLeft then some (n + (node - n) % m, false)
      else if contLive r then some (n + m + (node - n) % m, false)
      else none

def ordinaryWaitCycle (s : State) (start : Nat) : Bool :=
  loop (s.requests.size + 4 * s.records.size + 1) start #[]
where
  loop : Nat → Nat → Array (Nat × Bool) → Bool
    | 0, _, _ => false
    | fuel + 1, node, seen =>
      if let some i := seen.findIdx? (·.1 == node) then
        !((seen.toList.drop i).any (·.2))
      else match waitFor s node with
        | none => false
        | some (next, joined) => loop fuel next (seen.push (node, joined))

/-- Each part of the record's work that has not ended waits on a cycle of waits through no join. -/
def recordWaitsAllowed (s : State) (id : Nat) : Bool :=
  let n := s.requests.size
  let m := s.records.size
  let r := s.records[id]!
  (r.creationLeft || ordinaryWaitCycle s (n + id)) &&
  (!contLive r || ordinaryWaitCycle s (n + m + id)) &&
  (!dcontLive r || ordinaryWaitCycle s (n + 2 * m + id)) &&
  (!r.hasJob || r.jobEnded || ordinaryWaitCycle s (n + 3 * m + id))

/-- A hold family cell's work waits on nothing that the wait graph shows, so an unended one is never exempt. -/
def allowedUnfinished (s : State) : Bool :=
  (Array.range s.requests.size).all (fun q => s.requests[q]!.pc == .done || ordinaryWaitCycle s q) &&
  (Array.range s.records.size).all (recordWaitsAllowed s) && cellsEnded s

/--
Property 6 at an end: a record whose life still holds a share or is live, other than one whose
unfinished work property 2 exempts. The exemption reads the trace and lifetimes, not the record's word.
-/
def unendedLife (s : State) : Option Nat :=
  (List.range s.records.size).find? fun id =>
    let r := s.records[id]!
    (r.live || r.count != 0) && (workEnded r || !recordWaitsAllowed s id)

/-- A layered search's figures for the monitor's lines, where a search that ends on memory leaves no other record. -/
structure LayeredFigures where
  rank : Nat
  ranksDone : Nat
  openStates : Nat
  peakOpenStates : Nat
  largestOpenRank : Nat
  /-- The parallel search's figures, where `largestOpenRank` is the largest rank searched so far, in states. -/
  parallel : Bool := false
  /-- The parallel search's states searched so far whose path count was in a rank's side table (`OpenRank.wide`). -/
  wideCounts : Nat := 0
  /-- A bounded search's stop: R, the highest rank all of whose states it checked, and the cause with its reading. -/
  stopped? : Option (Nat × String) := none
  deriving Repr

structure Stats where
  states : Nat := 0
  transitions : Nat := 0
  paths : Nat := 0
  completeEnds : Nat := 0
  stuckEnds : Nat := 0
  compared : Nat := 0
  comparedNs : Nat := 0
  /-- The transitions whose refusal named a second-kind cycle while a first-kind one was there (`State.secondNames`). -/
  secondNames : Nat := 0
  writes : Array Nat := Array.replicate setters.size 0
  layered? : Option LayeredFigures := none
  deriving Repr, Inhabited

structure Counterexample where
  violation : Violation
  trace : List Step
  state : State
  deriving Repr

/--
The steps that may run between a split check's search and its report, while that check holds the lock: another fetch's
compare-and-set of its mark, an unmarked continuation's end and its share's release, and a job's end.
-/
def betweenMoves (sys : System) (impl : Impl) (s : State) (id : Nat) : Except Violation (Array Move) := do
  let mut moves : Array Move := #[]
  for r in [0:s.requests.size] do
    if r != id && s.requests[r]!.pc == .mark then
      if let some move ← requestStep sys impl s r then moves := moves.push move
  for r in [0:s.records.size] do
    for detached in [false, true] do
      -- A move of kind 0 is a request that the task issues; the task's own moves are its end and its release.
      if let some move ← continuationStep sys impl s r detached then
        if move.1.kind != 0 then moves := moves.push move
    if let some move := backgroundStep impl s r then
      if move.1.kind == 4 then moves := moves.push move
  return moves

/-- The states that `betweenMoves` reach from `start`, breadth first, each with the steps of its first path. -/
def betweenStates (sys : System) (impl : Impl) (id : Nat) (start : State) :
    Except Violation (Array (State × List Step)) := do
  let mut seen : Array (State × List Step) := #[(start, [])]
  let mut keys : Array MemoKey := #[start.memoKey]
  let mut i := 0
  for _ in [0:4097] do
    if i ≥ seen.size then return seen
    let (s, steps) := seen[i]!
    i := i + 1
    for (step, t) in ← betweenMoves sys impl s id do
      let key := t.memoKey
      unless keys.contains key do
        keys := keys.push key
        seen := seen.push (t, steps ++ [step])
  throw {property := 0, message := s!"split check of request {id}: over 4096 states between its search and report"}

/-- A split check's move after steps between its search and its report has kind `splitKind` plus its index. -/
def splitKind : Nat := 100

/-- One move for each state that steps of `betweenMoves` reach from `start`: `report` on it, with that move's kind. -/
def splitReports (sys : System) (impl : Impl) (id : Nat) (start : State)
    (report : Nat → State → Except Violation (Option Move)) : Except Violation (Array Move) := do
  let mut moves : Array Move := #[]
  for ((after, steps), i) in (← betweenStates sys impl id start).toList.zipIdx do
    match report (if i == 0 then 0 else splitKind + i) after with
    | .error v =>
      throw <| if steps.isEmpty then v else
        {v with message := s!"{v.message}; steps between the split check's search and its report: {reprStr steps}"}
    | .ok none => pure ()
    | .ok (some move) => moves := moves.push move
  return moves

/--
Request `id`'s fetch check or join scan on a split system (`System.splitCheck`). Its search reads `s`. A search that
finds a cycle and claims no life's end stops there, holding the lock, and each state that steps of `betweenMoves` then
reach gives one move: the report on that state (`fetchCheck` or `joinScan` with `searched?`), whose recheck reads that
state. The move with no step between is the unsplit one's. A search that finds no cycle has no recheck, so it stays one
step.
-/
def splitCheckMoves (sys : System) (impl : Impl) (s : State) (id : Nat) : Except Violation (Array Move) := do
  let q := s.requests[id]!
  if q.pc == .joinScan then
    let emit (kind : Nat) : State → Option Move := good impl id kind .joinScan
    let u := ((requestJoin (n := StateT ModelTable Id) impl s q none).run' (makeTable impl s)).run
    let found := match u.value with
      | .error _ => true
      | .ok _ => false
    if !found || !u.finished.isEmpty then
      let some move ← joinScan impl s id q (emit 0) | return #[]
      return #[move]
    return ← splitReports sys impl id s fun kind after => joinScan impl after id q (emit kind) (some s)
  if s.lock != 0 then return #[]
  if s.counter > 0 then invariantI impl s "a fetch's check"
  let emit (kind : Nat) : State → Option Move := good impl id kind .check ∘ reopen impl
  let target : Target Nat Nat := .key (if impl.attemptsAsKeys then q.target else q.key)
  let R := modelReaders impl (if impl.countPending then s else settleEdge s q) (fetch := !impl.countPending)
  let (u, reads) := splitReads R R (q.owner - 1) target (!impl.noSecondRead) (makeTable impl s)
  if u.value.isNone || !u.finished.isEmpty then
    let some move ← fetchCheck impl s id q (emit 0) | return #[]
    return #[move]
  let searched := if impl.countPending then s else flagVisited s reads.searched.toArray
  splitReports sys impl id (finalizeState {searched with lock := id + 1}) fun kind after =>
    fetchCheck impl {after with lock := 0} id q (emit kind) (some s)

def movesOf (sys : System) (impl : Impl) (s : State) : Except Violation (Array Move) := do
  gateChecks impl s
  epochChecks impl s
  let mut moves : Array Move := #[]
  for q in [0:s.requests.size] do
    let pc := s.requests[q]!.pc
    if sys.splitCheck && (pc == .check || pc == .joinScan) then moves := moves ++ (← splitCheckMoves sys impl s q)
    else if let some move ← requestStep sys impl s q then moves := moves.push move
  for id in [0:s.records.size] do
    if let some move ← recordStep sys impl s id then moves := moves.push move
    if let some move ← continuationStep sys impl s id false then moves := moves.push move
    if let some move ← continuationStep sys impl s id true then moves := moves.push move
    if let some move := backgroundStep impl s id then moves := moves.push move
    if let some move := settleSteps impl s id then moves := moves.push move
    if let some move ← settleStep impl s id then moves := moves.push move
  for i in [0:s.cells.size] do
    if let some move ← cellSteps impl s i then moves := moves.push move
  return moves

/-- A done root has ended; a done slot of a record's work waits for its next request, so it ranks lowest. -/
def pcRank (q : RequestRow) : Nat :=
  match q.pc with
  | .done => if q.owner == 0 then 14 else 0
  | .read => 1 | .miss => 2 | .edge | .drain => 3 | .counter => 4 | .mark => 5 | .check => 6 | .joinCons => 7
  | .joinScan => 8 | .promise => 9 | .endJoin => 10 | .creating => 11 | .earlyRelease => 12 | .waiting => 15

/-- A ready task's request makes it `busy` and the request's end makes it `ready` again, so the two rank alike. -/
def contRank : Cont → Nat
  | .absent => 0 | .ready | .busy => 1 | .finishing => 2 | .ended => 3 | .done => 4

/-- A settle's phases in their order: with `settle` on before its claim, off after it, and a control's own phase 3 in each. -/
def settleRank (r : RecordRow) : Nat :=
  if r.settle then (match r.fast with | 0 => 0 | 3 => 1 | _ => 2) else if r.fast == 3 then 3 else 4

/-- A hold's gate phases in their order: none, a control's saved read, admitted, refused, a control's late publish. -/
def holdRank : Nat → Nat
  | 0 => 0 | 3 | 4 => 1 | 1 => 2 | 5 => 4 | _ => 3

/--
A cell's phases in their order: an entry that moves its hold's links first comes before running, and a failed task's
release before an ended task's share release.
-/
def phaseRank : Nat → Nat
  | 8 => 4 | 4 => 5 | 7 => 6 | 5 => 7 | 6 => 8 | p => p

/--
Every move raises the rank. A request's step moves its `pc` up `pcRank`. A work's step moves its position, stage,
task, flags or lives up by 32, more than its done request's slot drops to 0. Each settle step moves its record up
`settleRank`, and a step that sets `settle`, which drops that rank by 4, also moves a request or a work by more,
the end of an early release by 6. A cell's step moves its phase up by 32 in `phaseRank`'s order, its hold up
`holdRank`, or its inner job to published; a commit, a locked hold or a late publish drops the hold back to none in
a step that also does one of the latter two.
-/
def State.rank (s : State) : Nat :=
  s.requests.foldl (fun n q => n + 2 * pcRank q) 0 +
    s.records.foldl (fun n r => n + settleRank r + 32 * (r.pos + r.contPos + r.dcontPos +
      r.stage.ctorIdx + contRank r.cont + contRank r.dcont + flag r.creationLeft 1 + flag r.jobEnded 1 +
      flag r.jobDone 1 + r.lives)) 0 +
    s.cells.foldl (fun n c => n + 32 * phaseRank c.phase + holdRank c.hold + flag c.published 8 + flag c.mark 1) 0

/--
Whether a due check covers trail edge `e`: it is the own edge of a fetch whose check is still to come, at `counter` or
`check`, or at `mark` with its edge flagged; an unflagged `mark` clears without a check.
-/
def dueEdge (s : State) (e : TrailEdge) : Bool :=
  s.requests.any fun q => sameEdge q e &&
    -- A join's `joinCons` and `joinScan` are one locked section split into two steps, and the scan checks its own edge.
    (q.pc == .counter || q.pc == .check || q.pc == .joinScan ||
      q.pc == .mark && s.edges.any fun x => ownsEdge q x && x.mark == 2)

/--
Whether a counted join has an instance that passes no due check's own edge (`dueEdge`): a closed walk of the oracle's
graph over the other trail edges, whose erased loops leave a node-simple instance. Such a cycle has no element left
whose check could name it.
-/
def uncoveredCycle (s : State) : Bool :=
  if !s.facts.any (factLive s) then false else
  let v := {s with trail := s.trail.filter (!dueEdge s ·)}
  let g := OGraph.of v
  (countedJoins v).any (g.walk · fun _ => true)

/--
What the search checks at a state it meets for the first time, and the moves it found there. A violation
comes with the move it names: the one whose transitions diverged, or the one that did not raise the rank.
-/
def checkState (sys : System) (impl : Impl) (decodeCheck rankCheck : Bool) (s : State) (key : MemoKey)
    (stats : Stats) (pulse? : Option (IO.Ref Stats)) : IO (Except (Violation × Option Step) (Array Move × Stats)) := do
  if decodeCheck && key.decode != some s.keyFields then
    return .error ({property := 0, message := "memo key decode check: the key does not decode to this state's compared fields"}, none)
  let s := {s with log := #[], secondNames := 0}
  if checking impl 3 && uncoveredCycle s then
    return .error ({property := 3, message := "a live join cycle passes no due check's own edge"}, none)
  let mut stats := {stats with states := stats.states + 1}
  if stats.states % 4096 == 0 then
    if let some pulse := pulse? then pulse.set stats
  let moves ← match movesOf sys impl s with
    | .error violation => return .error (violation, none)
    | .ok moves => pure moves
  stats := {stats with transitions := stats.transitions + moves.size}
  if rankCheck then
    let rank := s.rank
    if let some (step, next) := moves.find? (·.2.rank ≤ rank) then
      return .error ({property := 0, message := s!"rank check: {reprStr step} takes rank {rank} to {next.rank}"}, some step)
  let started ← IO.monoNanosNow
  let mut writes := stats.writes
  for (step, next) in moves do
    for applied in next.log do
      let (diverged, counted) ← applied.check impl.rehashLosesKey writes
      writes := counted
      if let some message := diverged then
        return .error ({property := 5, message}, some step)
    stats := {stats with compared := stats.compared + next.log.size, secondNames := stats.secondNames + next.secondNames}
  stats := {stats with writes, comparedNs := stats.comparedNs + ((← IO.monoNanosNow) - started)}
  if moves.isEmpty then
    let complete := isComplete s
    if checking impl 2 && !complete && !allowedUnfinished s then
      return .error ({property := 2, message := "unfinished work does not reach a cycle of waits through no join"}, none)
    if checking impl 2 && (s.admitted != 0 || admittedSteps s != 0) then
      return .error ({property := 2, message := s!"an admitted step never left the gate: the gate counts {s.admitted}, and {admittedSteps s} are in their admitted phase"}, none)
    if checking impl 6 then
      if let some id := unendedLife s then
        let r := s.records[id]!
        return .error ({property := 6, message := s!"record {id}'s life did not end with its work: live={r.live} count={r.count}"}, none)
    stats := if complete then {stats with completeEnds := stats.completeEnds + 1}
      else {stats with stuckEnds := stats.stuckEnds + 1}
  return .ok (moves, stats)

mutual

partial def explore (sys : System) (impl : Impl) (decodeCheck rankCheck : Bool) (s : State) (memo : Memo)
    (stats : Stats) (trace : List Step) (pulse? : Option (IO.Ref Stats)) :
    IO (Except Counterexample (Memo × Stats × Nat)) := do
  let key := s.memoKey
  if let some paths := memo.find? key then return .ok (memo, stats, paths)
  match ← checkState sys impl decodeCheck rankCheck s key stats pulse? with
  | .error (violation, step?) => return .error {violation, trace := (step?.toList ++ trace).reverse, state := s}
  | .ok (moves, stats) =>
    if moves.isEmpty then return .ok (memo.insert key 1, stats, 1)
    exploreChildren sys impl decodeCheck rankCheck key moves 0 memo stats 0 trace pulse?

/--
`memo` must stay unshared across the recursive call to `explore`: a loop that keeps the old table for
its early return makes each insert copy the whole slot array.
-/
partial def exploreChildren (sys : System) (impl : Impl) (decodeCheck rankCheck : Bool) (key : MemoKey)
    (moves : Array Move) (i : Nat) (memo : Memo) (stats : Stats) (paths : Nat) (trace : List Step)
    (pulse? : Option (IO.Ref Stats)) :
    IO (Except Counterexample (Memo × Stats × Nat)) := do
  if h : i < moves.size then
    let (step, next) := moves[i]
    match ← explore sys impl decodeCheck rankCheck next memo stats (step :: trace) pulse? with
    | .error e => return .error e
    | .ok (memo, stats, n) =>
      exploreChildren sys impl decodeCheck rankCheck key moves (i + 1) memo stats (paths + n) trace pulse?
  else
    return .ok (memo.insert key paths, stats, paths)

end

/-- Each state's fingerprint, then its parent's on its first path in move order: 16 bytes per state of the rank. -/
def rankFile (dir : System.FilePath) (rank : Nat) : System.FilePath := dir / s!"rank-{rank}"

/-- The parents recorded for fingerprint `fp` in `rank`'s file: more than one only on a collision. -/
def parentsIn (dir : System.FilePath) (rank : Nat) (fp : UInt64) : IO (Array UInt64) := do
  let path := rankFile dir rank
  unless (← path.pathExists) do return #[]
  let h ← IO.FS.Handle.mk path .read
  let mut parents : Array UInt64 := #[]
  let mut data := ByteArray.empty
  repeat
    let chunk ← h.read 1048576
    if chunk.size == 0 then break
    data := data ++ chunk
    let whole := data.size / 16
    for i in [0:whole] do
      if readU64 data (16 * i) == fp then parents := parents.push (readU64 data (16 * i + 8))
    data := data.extract (16 * whole) data.size
  return parents

/--
Walks the parents back from fingerprint `fp` at `rank` to the initial state `start`, the nearest rank
first, and gives each chain found to `replay` until one replays: fingerprints can collide, so only a
replay that meets the violation again makes a trace.
-/
partial def walkBack (dir : System.FilePath) (start : UInt64 × Nat) (fp : UInt64) (rank : Nat)
    (parents : Array UInt64) (chain : List (UInt64 × Nat))
    (replay : List (UInt64 × Nat) → IO (Option Counterexample)) : IO (Option Counterexample) := do
  let chain := (fp, rank) :: chain
  if rank == start.2 then
    if fp == start.1 then return (← replay chain)
    return none
  for parent in parents do
    for i in [0:rank - start.2] do
      let below := rank - 1 - i
      let grandparents ← parentsIn dir below parent
      unless grandparents.isEmpty do
        if let some found ← walkBack dir start parent below grandparents chain replay then return some found
  return none

/-- Takes, from the initial state, the first move to each next fingerprint and rank of `chain`. -/
def replayChain (sys : System) (impl : Impl) (chain : List (UInt64 × Nat)) : Option (List Step × State) := Id.run do
  let mut s := initial sys
  let mut steps : Array Step := #[]
  for (fp, rank) in chain.drop 1 do
    let .ok moves := movesOf sys impl s | return none
    let some (step, next) := moves.find? (fun (_, t) => t.fingerprint == fp && t.rank == rank) | return none
    steps := steps.push step
    s := {next with log := #[]}
  return some (steps.toList, s)

/--
The violation found at `s`, with the trace that the rank files give: without a replay that meets it
again, a violation that says so.
-/
def traceViolation (sys : System) (impl : Impl) (decodeCheck : Bool) (dir : System.FilePath)
    (start : UInt64 × Nat) (s : State) (rank : Nat) (violation : Violation) (step? : Option Step) :
    IO Counterexample := do
  let replay (chain : List (UInt64 × Nat)) : IO (Option Counterexample) := do
    let some (steps, t) := replayChain sys impl chain | return none
    match ← checkState sys impl decodeCheck true t t.memoKey {} none with
    | .error (found, found?) =>
      if found.property == violation.property && found.message == violation.message && found? == step? then
        return some {violation, trace := steps ++ step?.toList, state := t}
      return none
    | .ok _ => return none
  match ← walkBack dir start s.fingerprint rank (← parentsIn dir rank s.fingerprint) [] replay with
  | some e =>
    IO.println s!"layered trace {sys.name} {impl.name}: {e.trace.length} steps from the rank files meet property {violation.property} again"
    return e
  | none =>
    let message := s!"layered search: no trace from the rank files meets property {violation.property} again: {violation.message}"
    return {violation := {property := 0, message}, trace := [], state := s}

def printRanks (sys : System) (impl : Impl) (states peak : Nat) (sizes : Array (Nat × Nat)) : IO Unit := do
  let ranks := " ".intercalate (sizes.toList.map fun (rank, size) => s!"{rank}:{size}")
  IO.println s!"layered {sys.name} {impl.name}: states={states} ranks={sizes.size} peak-open-states={peak} rank:size {ranks}"
  (← IO.getStdout).flush

/--
An open state, the number of paths from the initial state to it, and its first path in move order. The
depth-first search meets a state first on that path; the representative and parent come from it too,
since states that share a memo key can differ in the join index, which `suspendRecordJoins` reads.
-/
structure Opened where
  state : State
  paths : Nat
  parent : UInt64
  route : ByteArray

abbrev Layer := Std.HashMap MemoKey Opened

/-- Byte order on routes is their move indices' order: an index from 255 up takes 255 and 8 big-endian bytes. -/
def pushIndex (route : ByteArray) (i : Nat) : ByteArray := Id.run do
  if i < 255 then return route.push i.toUInt8
  let mut route := route.push 255
  for k in [0:8] do route := route.push (i.toUInt64 >>> (8 * (7 - k)).toUInt64).toUInt8
  return route

def routeBefore (a b : ByteArray) : Bool := Id.run do
  for i in [0:min a.size b.size] do
    if a[i]! != b[i]! then return a[i]! < b[i]!
  return a.size < b.size

/--
Searches the states in rank order and drops each rank once it is searched. Every move raises the rank, so
a rank is complete when the search reaches it, and the end states' path counts sum to all paths.
-/
def exploreLayered (sys : System) (impl : Impl) (decodeCheck : Bool) (pulse? : Option (IO.Ref Stats)) :
    IO (Except Counterexample Stats) := IO.FS.withTempDir fun dir => do
  let first := initial sys
  let start := (first.fingerprint, first.rank)
  let mut layers : Array Layer := (Array.replicate (start.2 + 1) ({} : Layer)).set! start.2
    (({} : Layer).insert first.memoKey {state := first, paths := 1, parent := first.fingerprint, route := .empty})
  let mut stats : Stats := {}
  let mut paths := 0
  let mut held := 1
  let mut peak := 1
  let mut sizes : Array (Nat × Nat) := #[]
  let mut rank := start.2
  while rank < layers.size do
    let layer := layers[rank]!
    layers := layers.set! rank {}
    unless layer.isEmpty do
      -- A state's first path, and so its parent, can change until the search reaches its rank.
      IO.FS.writeBinFile (rankFile dir rank) <|
        layer.fold (fun out _ o => pushU64 (pushU64 out o.state.fingerprint) o.parent) ByteArray.empty
      sizes := sizes.push (rank, layer.size)
      let mut largest := layers.foldl (fun n l => max n l.size) layer.size
      for (key, o) in layer do
        let figures : LayeredFigures :=
          {rank, ranksDone := sizes.size - 1, openStates := held, peakOpenStates := peak, largestOpenRank := largest}
        stats := {stats with layered? := some figures}
        match ← checkState sys impl decodeCheck true o.state key stats pulse? with
        | .error (violation, step?) =>
          printRanks sys impl stats.states peak sizes
          return .error (← traceViolation sys impl decodeCheck dir start o.state rank violation step?)
        | .ok (moves, checked) =>
          stats := checked
          if moves.isEmpty then paths := paths + o.paths
          let mut i := 0
          for (_, next) in moves do
            let r := next.rank
            if r ≥ layers.size then
              layers := layers ++ Array.replicate (r + 1 - layers.size) ({} : Layer)
            let probe := next.memoKey
            let route := pushIndex o.route i
            let made : Opened := {state := {next with log := #[]}, paths := o.paths, parent := o.state.fingerprint, route}
            if layers[r]!.contains probe then
              layers := layers.modify r (·.modify probe fun known =>
                if routeBefore route known.route then {made with paths := known.paths + o.paths}
                else {known with paths := known.paths + o.paths})
            else
              layers := layers.modify r (·.insert probe made)
              held := held + 1
              peak := max peak held
              largest := max largest layers[r]!.size
            i := i + 1
      held := held - layer.size
    rank := rank + 1
  printRanks sys impl stats.states peak sizes
  return .ok {stats with paths := paths}

/-- The table fields that a key leaves out (`encodeRest`), as LEB128 codes. -/
def packRest (t : ModelTable) : ByteArray := (encodeRest t).foldl putLEB (.emptyWithCapacity 64)

partial def unpackRest (b : ByteArray) (pos stop : Nat) (out : Array Nat) : Array Nat :=
  if pos ≥ stop then out
  else
    let (n, pos) := readLEBAt b pos 0 0
    unpackRest b pos stop (out.push n)

/--
The state of `key` whose table holds `rest` (`encodeRest`) beside the fields that the key encodes. Only the swept
systems take the parallel search, and each of them prunes.
-/
def rebuild (key : MemoKey) (rest : Array Nat) : Option State := do
  let f ← key.decode
  return {
    fingerprint := f.fingerprint, records := f.records, requests := f.requests, edges := f.edges, joins := f.joins,
    facts := f.facts, trail := f.trail, store := f.store, tableData := f.tableData,
    table := decodeRest (decodeTable f.tableData) rest, counter := f.counter, lock := f.lock, closed := f.closed,
    admitted := f.admitted, queue := f.queue, cells := f.cells, holdRows := f.holdRows}

unsafe def sameTableImpl (a b : ModelTable) : Bool := ptrEq a b

/-- Whether `a` and `b` are one object, so that one's `packRest` bytes serve both; `false` costs only an encoding. -/
@[implemented_by sameTableImpl] def sameTable (_a _b : ModelTable) : Bool := false

def chunkSpan : Nat := 1048576

/-- A rank's key chunks start at 4 KiB and double up to `chunkSpan`, since most ranks hold few states. -/
def chunkLimit (index : Nat) : Nat := if index ≥ 8 then chunkSpan else 4096 * 2 ^ index

/-- States per claim: enough to amortize a claim and its hand-off, few enough to keep the tasks level. -/
def chunkStates : Nat := 64

/-- A rank of at most this many states is expanded by the calling thread, which saves starting the tasks. -/
def inlineStates : Nat := 256

/--
A path count as `OpenRank` holds it: up to three 64-bit limbs, low first, since most counts pass 2^63 and few pass
2^192; `wide?` holds a count that does not fit them, at any size.
-/
structure Count where
  l0 : UInt64 := 0
  l1 : UInt64 := 0
  l2 : UInt64 := 0
  wide? : Option Nat := none
  deriving Inhabited

def Count.toNat (c : Count) : Nat :=
  c.wide?.getD (c.l0.toNat + (c.l1.toNat <<< 64) + (c.l2.toNat <<< 128))

/-- The sum of `a` and `b`, in `wide?` when it does not fit the lowest `limbs` limbs. -/
def Count.add (limbs : Nat) (a b : Count) : Count :=
  match a.wide?, b.wide? with
  | none, none =>
    let s0 := a.l0 + b.l0
    let t1 := a.l1 + b.l1
    let s1 := t1 + (if s0 < a.l0 then 1 else 0)
    let t2 := a.l2 + b.l2
    let s2 := t2 + (if t1 < a.l1 || s1 < t1 then 1 else 0)
    if t2 < a.l2 || s2 < t2 || (limbs < 3 && s2 != 0) || (limbs < 2 && s1 != 0) then
      {wide? := some (a.toNat + b.toNat)}
    else {l0 := s0, l1 := s1, l2 := s2}
  | _, _ => {wide? := some (a.toNat + b.toNat)}

/--
The LEB128 count from `pos` and the position after it, its bits gathered into the limbs from bit `shift` on. A count of
more than `9 * limbs` bytes, which can pass the limbs, is read again as a `Nat` from `start`.
-/
partial def readCountAt (b : ByteArray) (limbs start pos shift : Nat) (l0 l1 l2 : UInt64) : Count × Nat :=
  let byte := b.get! pos
  let v := (byte &&& 127).toUInt64
  let off := (shift % 64).toUInt64
  let lo := v <<< off
  let hi := if shift % 64 > 57 then v >>> (64 - off) else 0
  let limb := shift / 64
  let l0 := if limb == 0 then l0 ||| lo else l0
  let l1 := if limb == 0 then l1 ||| hi else if limb == 1 then l1 ||| lo else l1
  let l2 := if limb == 1 then l2 ||| hi else if limb == 2 then l2 ||| lo else l2
  if byte < 128 then ({l0, l1, l2}, pos + 1)
  else if pos + 1 - start ≥ 9 * limbs then
    let (n, next) := readLEBAt b start 0 0
    ({wide? := some n}, next)
  else readCountAt b limbs start (pos + 1) (shift + 7) l0 l1 l2

/-- `putLEB` of the number whose limbs are `l0`, `l1` and `l2`, low first, without making the `Nat`. -/
partial def putLimbs (out : ByteArray) (l0 l1 l2 : UInt64) : ByteArray :=
  let low := (l0 &&& 127).toUInt8
  let r0 := (l0 >>> 7) ||| (l1 <<< 57)
  let r1 := (l1 >>> 7) ||| (l2 <<< 57)
  let r2 := l2 >>> 7
  if r0 == 0 && r1 == 0 && r2 == 0 then out.push low else putLimbs (out.push (low ||| 128)) r0 r1 r2

def Count.leb (c : Count) : ByteArray :=
  match c.wide? with
  | some n => putLEB .empty n
  | none => putLimbs (.emptyWithCapacity 28) c.l0 c.l1 c.l2

/-- Entry `entry`'s count among `counts`' limbs, 24 bytes to an entry, unless `wide` holds it. -/
def countAt (counts : ByteArray) (wide : Std.HashMap Nat Nat) (entry : Nat) : Count :=
  match (if wide.isEmpty then none else wide[entry]?) with
  | some n => {wide? := some n}
  | none =>
    {l0 := readU64 counts (24 * entry), l1 := readU64 counts (24 * entry + 8), l2 := readU64 counts (24 * entry + 16)}

/-- `counts` and `wide` with entry `entry`'s count set to `c`. -/
def storeCount (counts : ByteArray) (wide : Std.HashMap Nat Nat) (entry : Nat) (c : Count) :
    ByteArray × Std.HashMap Nat Nat :=
  match c.wide? with
  | some n => (counts, wide.insert entry n)
  | none => (writeU64 (writeU64 (writeU64 counts (24 * entry) c.l0) (24 * entry + 8) c.l1) (24 * entry + 16) c.l2, wide)

/--
A merger's open states of one rank in `exploreParallel`. Each key's codes after its fingerprint go end to end into `chunks`
behind their length (LEB128), and a key's place is its chunk's index times `chunkSpan` plus its offset. `places`
holds each entry's fingerprint and its key's place, and each slot a fingerprint and 1 + an entry (0 when empty), in
raw bytes as in `Memo`. An entry's blob holds its representative's `packRest` bytes behind their length, then its
route (`pushIndex`). Its path count is in `counts` and `wide` (`countAt`).
-/
structure OpenRank where
  slots : ByteArray := .empty
  bits : Nat := 0
  chunks : Array ByteArray := #[]
  places : ByteArray := .empty
  blobs : Array ByteArray := #[]
  counts : ByteArray := .empty
  wide : Std.HashMap Nat Nat := {}
  deriving Inhabited

def OpenRank.size (o : OpenRank) : Nat := o.counts.size / 24

def OpenRank.count (o : OpenRank) (entry : Nat) : Count := countAt o.counts o.wide entry

def OpenRank.place (o : OpenRank) (entry : Nat) : Nat := (readU64 o.places (16 * entry + 8)).toNat

def OpenRank.key (o : OpenRank) (entry : Nat) : MemoKey :=
  let place := o.place entry
  let chunk := o.chunks[place / chunkSpan]!
  let (length, pos) := readLEBAt chunk (place % chunkSpan) 0 0
  ⟨chunk.copySlice pos (pushU64 (.emptyWithCapacity (8 + length)) (readU64 o.places (16 * entry))) 8 length⟩

/-- Whether entry `entry`'s key codes are the `length` bytes of `b` from `start`. -/
def OpenRank.keyIs (o : OpenRank) (entry : Nat) (b : ByteArray) (start length : Nat) : Bool :=
  let place := o.place entry
  let chunk := o.chunks[place / chunkSpan]!
  let (stored, pos) := readLEBAt chunk (place % chunkSpan) 0 0
  stored == length && sameBytes chunk pos b start length

/-- Where a blob's `packRest` bytes start, and how many there are. -/
def restSpan (blob : ByteArray) : Nat × Nat :=
  let (length, start) := readLEBAt blob 0 0 0
  (start, length)

def routeStart (blob : ByteArray) : Nat :=
  let (start, length) := restSpan blob
  start + length

def OpenRank.rest (o : OpenRank) (entry : Nat) : Array Nat :=
  let blob := o.blobs[entry]!
  let (start, length) := restSpan blob
  unpackRest blob start (start + length) #[]

/-- A blob of `rest`'s `restLength` bytes from `restAt` behind their length, then `route`'s `routeLength` from `routeAt`. -/
def makeBlob (rest : ByteArray) (restAt restLength : Nat) (route : ByteArray) (routeAt routeLength : Nat) : ByteArray :=
  let out := putLEB (.emptyWithCapacity (restLength + routeLength + 5)) restLength
  let out := rest.copySlice restAt out out.size restLength
  route.copySlice routeAt out out.size routeLength

/-- Whether bytes `i` to `iEnd` of `a` come before bytes `j` to `jEnd` of `b`, as `routeBefore` orders routes. -/
partial def routeBeforeAt (a : ByteArray) (i iEnd : Nat) (b : ByteArray) (j jEnd : Nat) : Bool :=
  if j ≥ jEnd then false
  else if i ≥ iEnd then true
  else if a.get! i != b.get! j then a.get! i < b.get! j
  else routeBeforeAt a (i + 1) iEnd b (j + 1) jEnd

/-- The move index that `pushIndex` wrote at `pos`, and the position after it. -/
def readIndex (route : ByteArray) (pos : Nat) : Nat × Nat :=
  let byte := (route.get! pos).toNat
  if byte < 255 then (byte, pos + 1)
  else ((List.range 8).foldl (fun n k => n * 256 + (route.get! (pos + 1 + k)).toNat) 0, pos + 9)

/-- From `slot` on, the slot that holds the key of fingerprint `fp` and codes `b`'s, with its entry, or else the first empty slot. -/
partial def OpenRank.probe (o : OpenRank) (fp : UInt64) (b : ByteArray) (start length slot : Nat) : Nat × Option Nat :=
  let held := readU64 o.slots (16 * slot + 8)
  if held == 0 then (slot, none)
  else if readU64 o.slots (16 * slot) == fp && o.keyIs (held.toNat - 1) b start length then (slot, some (held.toNat - 1))
  else o.probe fp b start length ((slot + 1) % (o.slots.size / 16))

def OpenRank.grow : OpenRank → OpenRank
  | ⟨_, bits, chunks, places, blobs, counts, wide⟩ => Id.run do
    let bits := if bits == 0 then 4 else bits + 1
    let mut slots := zeroSlots bits
    for entry in [0:counts.size / 24] do
      let fp := readU64 places (16 * entry)
      let slot := freeSlot slots (homeSlot bits fp)
      slots := writeU64 (writeU64 slots (16 * slot) fp) (16 * slot + 8) (entry.toUInt64 + 1)
    return ⟨slots, bits, chunks, places, blobs, counts, wide⟩

/--
Adds `count` paths through one move to the state whose key is the `length` bytes of `b` from `start`. A new state takes
the move's table fields and route, `b`'s bytes at `restAt` and `routeAt`; a known one takes them when the move's route
comes first, since the depth-first search keeps the state that it meets first.
-/
def OpenRank.offer (o : OpenRank) (b : ByteArray) (start length limbs : Nat) (count : Count)
    (restAt restLength routeAt routeLength : Nat) : OpenRank :=
  let o := if 4 * (o.size + 1) > 3 * (o.slots.size / 16) then o.grow else o
  let fp := readU64 b start
  match o.probe fp b (start + 8) (length - 8) (homeSlot o.bits fp) with
  | (_, some entry) =>
    let known := o.blobs[entry]!
    let earlier := routeBeforeAt b routeAt (routeAt + routeLength) known (routeStart known) known.size
    let sum := (o.count entry).add limbs count
    match o with
    | ⟨slots, bits, chunks, places, blobs, counts, wide⟩ =>
      let (counts, wide) := storeCount counts wide entry sum
      let blobs := if earlier then blobs.set! entry (makeBlob b restAt restLength b routeAt routeLength) else blobs
      ⟨slots, bits, chunks, places, blobs, counts, wide⟩
  | (slot, none) =>
    match o with
    | ⟨slots, bits, chunks, places, blobs, counts, wide⟩ =>
      let body := length - 8
      let chunks :=
        if chunks.size > 0 && chunks[chunks.size - 1]!.size + body + 5 ≤ chunkLimit (chunks.size - 1) then chunks
        else chunks.push (.emptyWithCapacity (max (chunkLimit chunks.size) (body + 5)))
      let index := chunks.size - 1
      let place := index * chunkSpan + chunks[index]!.size
      let chunks := chunks.modify index fun chunk =>
        let chunk := putLEB chunk body
        b.copySlice (start + 8) chunk chunk.size body
      let entry := counts.size / 24
      let wide := match count.wide? with
        | some n => wide.insert entry n
        | none => wide
      ⟨writeU64 (writeU64 slots (16 * slot) fp) (16 * slot + 8) (entry.toUInt64 + 1), bits, chunks,
        pushU64 (pushU64 places fp) place.toUInt64, blobs.push (makeBlob b restAt restLength b routeAt routeLength),
        pushU64 (pushU64 (pushU64 counts count.l0) count.l1) count.l2, wide⟩

/--
A move's record for `Shard.merge`: the next state's rank and key, its `packRest` bytes, its route and its paths, so
that a merger reads nothing else. `paths` holds the count's LEB128 bytes, which all of a state's moves share, since a
count is often too large for one machine word.
-/
def pushRecord (out : ByteArray) (rank : Nat) (key : MemoKey) (rest : ByteArray) (restAt restLength : Nat)
    (route : ByteArray) (routeAt routeLength : Nat) (index? : Option Nat) (paths : ByteArray) : ByteArray :=
  let out := putLEB (putLEB out rank) key.bytes.size
  let out := key.bytes.copySlice 0 out out.size key.bytes.size (exact := false)
  let out := putLEB out restLength
  let out := rest.copySlice restAt out out.size restLength (exact := false)
  let indexLength := match index? with
    | none => 0
    | some index => if index < 255 then 1 else 9
  let out := putLEB out (routeLength + indexLength)
  let out := route.copySlice routeAt out out.size routeLength (exact := false)
  let out := match index? with
    | none => out
    | some index => pushIndex out index
  paths.copySlice 0 out out.size paths.size (exact := false)

/-- A run of expanded entries: each merger's records, the paths of the run's end states, its violations by part and entry. -/
structure Expanded where
  outs : Array ByteArray
  ends : Nat
  violations : Array (Nat × Nat × Violation × Option Step)

/--
Expands entries `first` to `stop` of part `part`: checks each state rebuilt from its key and blob as the depth-first
search checks the state it meets, and records each move for the merger of its next state. The decode check also
re-encodes each rebuilt state and decodes each move's key.
-/
def expandRange (sys : System) (impl : Impl) (decodeCheck : Bool) (mergers : Nat) (parts : Array OpenRank)
    (part first stop : Nat) (stats : Stats) (pulse? : Option (IO.Ref Stats)) : IO (Expanded × Stats) := do
  let o := parts[part]!
  let mut outs : Array ByteArray := Array.replicate mergers .empty
  let mut ends := 0
  let mut violations : Array (Nat × Nat × Violation × Option Step) := #[]
  let mut stats := stats
  for entry in [first:stop] do
    let key := o.key entry
    let blob := o.blobs[entry]!
    let (restAt, restLength) := restSpan blob
    let rest := unpackRest blob restAt (restAt + restLength) #[]
    match rebuild key rest with
    | none =>
      violations := violations.push (part, entry, {property := 0, message := "parallel search: a stored key does not decode"}, none)
    | some s =>
      if decodeCheck && !(s.memoKey == key && encodeRest s.table == rest && encodeTable s.table == s.tableData) then
        violations := violations.push (part, entry,
          {property := 0, message := "parallel search rebuild check: a state rebuilt from its key and blob encodes to other fields"}, none)
      else
        match ← checkState sys impl false true s key stats pulse? with
        | .error (violation, step?) => violations := violations.push (part, entry, violation, step?)
        | .ok (moves, checked) =>
          stats := checked
          let count := o.count entry
          let pathBytes := count.leb
          if moves.isEmpty then ends := ends + count.toNat
          let routeAt := restAt + restLength
          let mut index := 0
          for (step, next) in moves do
            let nextKey := next.memoKey
            if decodeCheck && nextKey.decode != some next.keyFields then
              violations := violations.push (part, entry,
                {property := 0, message := "memo key decode check: the key does not decode to this state's compared fields"}, some step)
              break
            let shard := (next.fingerprint % mergers.toUInt64).toNat
            outs := if sameTable next.table s.table then
                outs.modify shard (pushRecord · next.rank nextKey blob restAt restLength blob routeAt (blob.size - routeAt) (some index) pathBytes)
              else
                let packed := packRest next.table
                outs.modify shard (pushRecord · next.rank nextKey packed 0 packed.size blob routeAt (blob.size - routeAt) (some index) pathBytes)
            index := index + 1
  return ({outs, ends, violations}, stats)

def deliver (inboxes : Array (IO.Ref (Array ByteArray))) (outs : Array ByteArray) : IO Unit := do
  for (inbox, out) in inboxes.zip outs do
    if out.size > 0 then inbox.modify (·.push out)

def backlogged (inboxes : Array (IO.Ref (Array ByteArray))) (backlog : Nat) : IO Bool := do
  for inbox in inboxes do
    if (← inbox.get).size > backlog then return true
  return false

/--
Expands claimed runs of the parts' entries until none is left and hands their records to the mergers, waiting while a
merger has more than `backlog` runs waiting so that a slow merge does not pile them up in memory.
-/
def expandWorker (sys : System) (impl : Impl) (decodeCheck : Bool) (mergers : Nat) (parts : Array OpenRank)
    (runs : Array (Nat × Nat × Nat)) (claim : IO.Ref Nat) (inboxes : Array (IO.Ref (Array ByteArray))) (backlog : Nat)
    (stats : Stats) (pulse : IO.Ref Stats) :
    IO (Stats × Nat × Array (Nat × Nat × Violation × Option Step)) := do
  let mut stats := stats
  let mut ends := 0
  let mut violations := #[]
  repeat
    if (← backlogged inboxes backlog) then
      IO.sleep 1
    else
      let i ← claim.modifyGet fun n => (n, n + 1)
      match runs[i]? with
      | none => break
      | some (part, first, stop) =>
        let (expanded, checked) ← expandRange sys impl decodeCheck mergers parts part first stop stats (some pulse)
        stats := checked
        ends := ends + expanded.ends
        violations := violations ++ expanded.violations
        deliver inboxes expanded.outs
  return (stats, ends, violations)

/-- A merger's open ranks, with their open states. -/
structure Shard where
  layers : Array OpenRank := #[]
  held : Nat := 0
  /--
  The limbs that a count keeps inline (`Count.add`); `STORE_ONCE_MODEL_COUNT_LIMBS` lowers it so that small systems
  use the side table too.
  -/
  limbs : Nat := 3

/-- Adds each record of `out` (`pushRecord`) to its rank. -/
def Shard.merge : Shard → ByteArray → Shard
  | ⟨layers, held, limbs⟩, out => Id.run do
    let mut layers := layers
    let mut held := held
    let mut pos := 0
    while pos < out.size do
      let (rank, p) := readLEBAt out pos 0 0
      let (length, start) := readLEBAt out p 0 0
      let (restLength, restAt) := readLEBAt out (start + length) 0 0
      let (routeLength, routeAt) := readLEBAt out (restAt + restLength) 0 0
      let (count, next) := readCountAt out limbs (routeAt + routeLength) (routeAt + routeLength) 0 0 0 0
      if rank ≥ layers.size then
        layers := layers ++ Array.replicate (rank + 1 - layers.size) {}
      let before := layers[rank]!.size
      layers := layers.modify rank (·.offer out start length limbs count restAt restLength routeAt routeLength)
      if layers[rank]!.size > before then held := held + 1
      pos := next
    return ⟨layers, held, limbs⟩

/-- Takes rank `rank`'s states out of the shard. -/
def Shard.take (rank : Nat) : Shard → OpenRank × Shard
  | ⟨layers, held, limbs⟩ =>
    let part := layers.getD rank {}
    let layers := if rank < layers.size then layers.set! rank {} else layers
    (part, ⟨layers, held - part.size, limbs⟩)

/-- A merger's answer to a call: its part of the rank called, and the open states that it held before handing it over. -/
structure Handover where
  part : OpenRank
  held : Nat
  deriving Inhabited

/-- A call to a merger: hand over rank `rank?`'s part, or, with `none`, stop. -/
structure MergerCall where
  rank? : Option Nat
  reply : IO.Promise Handover

/--
Owns one shard of the open ranks, so that its writes stay in place: adds the records that come to `inbox`, and answers
each call once the records sent before it are in.
-/
def merger (limbs : Nat) (inbox : IO.Ref (Array ByteArray)) (calls : IO.Ref (Option MergerCall)) : IO Unit := do
  let mut shard : Shard := {limbs}
  repeat
    let batch ← inbox.swap #[]
    for out in batch do
      shard := shard.merge out
    if batch.isEmpty then
      match ← calls.swap none with
      | none => IO.sleep 1
      | some call =>
        for out in (← inbox.swap #[]) do
          shard := shard.merge out
        match call.rank? with
        | none =>
          call.reply.resolve ({part := {}, held := shard.held} : Handover)
          break
        | some rank =>
          let held := shard.held
          let (part, rest) := shard.take rank
          shard := rest
          call.reply.resolve ({part, held} : Handover)

/-- Calls every merger with `rank?` and waits for their answers. -/
def callMergers (calls : Array (IO.Ref (Option MergerCall))) (rank? : Option Nat) : IO (Array Handover) := do
  let mut replies := #[]
  for call in calls do
    let reply : IO.Promise Handover ← IO.Promise.new
    call.set (some {rank?, reply})
    replies := replies.push reply
  let mut handovers := #[]
  for reply in replies do handovers := handovers.push (← IO.wait reply.result!)
  return handovers

/-- The runs of at most `chunkStates` entries that the tasks claim: a part and a range of its entries. -/
def rankRuns (parts : Array OpenRank) : Array (Nat × Nat × Nat) := Id.run do
  let mut runs := #[]
  for part in [0:parts.size] do
    let size := parts[part]!.size
    for first in [0:size:chunkStates] do
      runs := runs.push (part, first, min size (first + chunkStates))
  return runs

/--
Of `tasks` tasks, the mergers; the others expand, so that the threads do not outnumber the CPUs. A merger spends about
a fifth of the time per state that a task expanding it does (26306 at 8 tasks).
-/
def mergerCount (tasks : Nat) : Nat := max 1 ((tasks + 3) / 5)

def addStats (a b : Stats) : Stats :=
  {a with
    states := a.states + b.states, transitions := a.transitions + b.transitions,
    completeEnds := a.completeEnds + b.completeEnds, stuckEnds := a.stuckEnds + b.stuckEnds,
    compared := a.compared + b.compared, comparedNs := a.comparedNs + b.comparedNs, writes := addWrites a.writes b.writes,
    secondNames := a.secondNames + b.secondNames}

/-- The steps of the route in `blob` from `pos` on, taken from `s`, and the state that they reach. -/
partial def replayRoute (sys : System) (impl : Impl) (blob : ByteArray) (pos : Nat) (steps : Array Step) (s : State) :
    Option (List Step × State) :=
  if pos ≥ blob.size then some (steps.toList, s)
  else
    let (index, pos) := readIndex blob pos
    match movesOf sys impl s with
    | .ok moves =>
      match moves[index]? with
      | some (step, next) => replayRoute sys impl blob pos (steps.push step) {next with log := #[]}
      | none => none
    | .error _ => none

/-- Of two violations, the one whose state's route comes first, so that the one reported does not depend on timing. -/
def earlierViolation (parts : Array OpenRank) (a b : Nat × Nat × Violation × Option Step) :
    Nat × Nat × Violation × Option Step :=
  let blobA := parts[a.1]!.blobs[a.2.1]!
  let blobB := parts[b.1]!.blobs[b.2.1]!
  if routeBeforeAt blobB (routeStart blobB) blobB.size blobA (routeStart blobA) blobA.size then b else a

/-- The counterexample at `found`'s state, with the steps of its route from the initial state (`replayRoute`). -/
def parallelCounterexample (sys : System) (impl : Impl) (parts : Array OpenRank)
    (found : Nat × Nat × Violation × Option Step) : Counterexample :=
  let (part, entry, violation, step?) := found
  let o := parts[part]!
  let blob := o.blobs[entry]!
  match replayRoute sys impl blob (routeStart blob) #[] {initial sys with log := #[]} with
  | some (steps, s) =>
    if s.memoKey == o.key entry then {violation, trace := steps ++ step?.toList, state := s}
    else
      {violation := {property := 0, message := s!"parallel search: the route to a violation reaches another state: {violation.message}"},
       trace := steps, state := s}
  | none =>
    {violation := {property := 0, message := s!"parallel search: the route to a violation takes a move that is not there: {violation.message}"},
     trace := [], state := initial sys}

/-- The trimmed output of `cmd args`, or "" when it fails. -/
def commandOutput (cmd : String) (args : Array String) : IO String := do
  try
    let out ← IO.Process.output {cmd, args}
    return if out.exitCode == 0 then out.stdout.trimAscii.toString else ""
  catch _ => return ""

def statField (path key : String) : IO Nat := do
  try
    let text ← IO.FS.readFile path
    return ((text.splitOn "\n").findSome? fun line =>
      match line.splitOn " " with
      | [k, v] => if k == key then v.trimAscii.toString.toNat? else none
      | _ => none).getD 0
  catch _ => return 0

structure CgroupMemory where
  limit : Nat
  current : Nat
  file : Nat
  shmem : Nat
  dirty : Nat
  writeback : Nat

/--
Clean file pages are reclaimed before a kill, so they are left out; tmpfs (`shmem`), dirty and writeback
pages cannot be dropped at once, so they stay in the charge.
-/
def CgroupMemory.charge (m : CgroupMemory) : Nat :=
  m.current - (m.file - m.shmem - m.dirty - m.writeback)

/--
The limit and charge come from the cgroup files that the kernel's memory kill acts on, so a sandbox's
own charge counts too (cgroup v2, else v1).
-/
def cgroupMemory : IO (Option CgroupMemory) := do
  for (dir, limitFile, currentFile, keys) in
      [("/sys/fs/cgroup/", "memory.max", "memory.current", ("file", "shmem", "file_dirty", "file_writeback")),
       ("/sys/fs/cgroup/memory/", "memory.limit_in_bytes", "memory.usage_in_bytes",
         ("total_cache", "total_shmem", "total_dirty", "total_writeback"))] do
    try
      if let some limit := (← IO.FS.readFile (dir ++ limitFile)).trimAscii.toString.toNat? then
        if let some current := (← IO.FS.readFile (dir ++ currentFile)).trimAscii.toString.toNat? then
          let stat := dir ++ "memory.stat"
          let file ← statField stat keys.1
          let shmem ← statField stat keys.2.1
          let dirty ← statField stat keys.2.2.1
          let writeback ← statField stat keys.2.2.2
          return some {limit, current, file, shmem, dirty, writeback}
    catch _ => pure ()
  return none

/-- The bounded search's time stop in seconds since the test started, which leaves room before its 84,000 s timeout. -/
def stopSeconds : Nat := 80000

/-- The bounded search's memory stop in percent of the limit, which leaves room below `monitor`'s 85% guard. -/
def stopPercent : Nat := 80

/-- The test-only settings that lower `stopSeconds` and `stopPercent` for the small cases. -/
def loweringSettings : List String := ["STORE_ONCE_MODEL_TEST_STOP_SECONDS", "STORE_ONCE_MODEL_TEST_STOP_PERCENT"]

/-- `threshold`, or the value of the test-only setting `name`, which may only lower it. -/
def lowered (name : String) (threshold : Nat) : IO Nat := do
  let some text ← IO.getEnv name | return threshold
  let some value := text.toNat? | throw <| IO.userError s!"{name} must be a whole number"
  unless 0 < value && value < threshold do
    throw <| IO.userError s!"{name} may only lower its threshold, so it must be above 0 and below {threshold}"
  return value

/--
A bounded search's stop rule (`boundedStop`): its seconds and percent, the test's start on `IO.monoMsNow`'s clock, and
the highest memory charge with its limit that `monitor` read since the last rank ended.
-/
structure Bound where
  seconds : Nat
  percent : Nat
  testStart : Nat
  charge : IO.Ref (Nat × Nat)

/--
The bounded search's stop rule, with the test's start from `STORE_ONCE_MODEL_TEST_START_MS` (the wall-clock milliseconds
at which `test.sh` began, since the test's timeout counts from there) moved onto `IO.monoMsNow`'s clock.
-/
def boundOf (charge : IO.Ref (Nat × Nat)) : IO Bound := do
  let seconds ← lowered "STORE_ONCE_MODEL_TEST_STOP_SECONDS" stopSeconds
  let percent ← lowered "STORE_ONCE_MODEL_TEST_STOP_PERCENT" stopPercent
  let some began := (← IO.getEnv "STORE_ONCE_MODEL_TEST_START_MS").bind String.toNat? |
    throw <| IO.userError "the bounded search counts from the test's start, which test.sh sets in STORE_ONCE_MODEL_TEST_START_MS"
  let some wall := (← commandOutput "date" #["+%s%3N"]).toNat? |
    throw <| IO.userError "the bounded search needs the wall clock's milliseconds, and date gave none"
  IO.println s!"bounded-search seconds={seconds} percent={percent} test-start-ms={began} read-at-ms={wall}"
  (← IO.getStdout).flush
  return {seconds, percent, testStart := (← IO.monoMsNow) - (wall - began), charge}

/--
Why a bounded search stops at the end of a rank, with the cause's reading: `seconds` have passed since the test
started, or the highest charge that `monitor` read during that rank, as its 85% guard reads it, is at least `percent`
of the limit. The reading starts again for the next rank.
-/
def boundedStop (b : Bound) : IO (Option String) := do
  let (charge, limit) ← b.charge.modifyGet fun (charge, limit) => ((charge, limit), (0, limit))
  let seconds := ((← IO.monoMsNow) - b.testStart) / 1000
  if seconds ≥ b.seconds then return some s!"time seconds-since-test-start={seconds}"
  if 0 < limit && charge * 100 ≥ limit * b.percent then return some s!"memory highest-charge={charge} limit={limit}"
  return none

/--
The layered search (`exploreLayered`) on packed ranks, across the tasks whose pulses are `pulses`: the tasks expand
each rank's states, rebuilt from their keys and blobs (`rebuild`), while the mergers add their moves to the higher
ranks, each merger the states of its shard of fingerprints. Each state keeps its first route in move order, which makes
its representative, and so its checks and counts, those of the depth-first search; a violation's trace replays that
route. With `bound?`, a bounded search stops before a rank where `boundedStop` gives a cause, which is the end of the
rank before it: each state of a lower rank was reached from states of lower ranks still, all of them expanded, so each
was checked.
-/
def exploreParallel (sys : System) (impl : Impl) (decodeCheck : Bool) (pulses : Array (IO.Ref Stats))
    (bound? : Option Bound := none) : IO (Except Counterexample Stats) := do
  let started ← IO.monoMsNow
  if let some b := bound? then b.charge.modify fun (_, limit) => (0, limit)
  let first := initial sys
  let firstKey := first.memoKey
  if decodeCheck && firstKey.decode != some first.keyFields then
    let violation : Violation :=
      {property := 0, message := "memo key decode check: the key does not decode to this state's compared fields"}
    return .error {violation, trace := [], state := first}
  let tasks := max 1 pulses.size
  let mergers := mergerCount tasks
  let limbs := ((← IO.getEnv "STORE_ONCE_MODEL_COUNT_LIMBS").getD "3").toNat?.getD 0
  unless 1 ≤ limbs && limbs ≤ 3 do throw <| IO.userError "STORE_ONCE_MODEL_COUNT_LIMBS must be 1, 2 or 3"
  let trace := (← IO.getEnv "STORE_ONCE_MODEL_TRACE_SYSTEMS") == some "1"
  let inboxes ← (Array.range mergers).mapM fun _ => IO.mkRef (#[] : Array ByteArray)
  let calls ← (Array.range mergers).mapM fun _ => IO.mkRef (none : Option MergerCall)
  let mut running := #[]
  for (inbox, call) in inboxes.zip calls do
    running := running.push (← IO.asTask (prio := .dedicated) (merger limbs inbox call))
  let firstRest := packRest first.table
  deliver inboxes <| (Array.replicate mergers ByteArray.empty).set! (first.fingerprint % mergers.toUInt64).toNat
    (pushRecord .empty first.rank firstKey firstRest 0 firstRest.size .empty 0 0 none (putLEB .empty 1))
  let mut taskStats : Array Stats := Array.replicate tasks {}
  let mut paths := 0
  let mut peak := 1
  let mut previous := 0
  let mut largest := 0
  let mut wideCounts := 0
  let mut ranksDone := 0
  let mut rank := first.rank
  let mut found? : Option Counterexample := none
  let mut stopped? : Option (Nat × String) := none
  let mut left := 0
  try
    repeat
      let handovers ← callMergers calls (some rank)
      let held := handovers.foldl (fun n h => n + h.held) 0
      if held == 0 then break
      -- The rank searched last stays open until all of its moves are in, as in `exploreLayered`.
      peak := max peak (held + previous)
      let parts := handovers.map (·.part)
      let size := parts.foldl (fun n p => n + p.size) 0
      wideCounts := wideCounts + parts.foldl (fun n p => n + p.wide.size) 0
      if size > 0 then
        -- A bounded search's counts up to R are checked against these lines of a search that does not stop.
        if trace then
          let done := taskStats.foldl addStats {}
          IO.println s!"parallel-rank rank={rank} states-below={done.states} end-states-below={done.completeEnds + done.stuckEnds} open-states={held} elapsedMs={(← IO.monoMsNow) - started}"
        if let some b := bound? then
          if let some cause ← boundedStop b then
            stopped? := some (rank - 1, cause)
            left := held
            break
        largest := max largest size
        let figures : LayeredFigures :=
          {rank, ranksDone, openStates := held, peakOpenStates := peak, largestOpenRank := largest, parallel := true,
           wideCounts}
        taskStats := taskStats.modify 0 fun s => {s with layered? := some figures}
        let runs := rankRuns parts
        let mut violations : Array (Nat × Nat × Violation × Option Step) := #[]
        if tasks ≤ 1 || size ≤ inlineStates then
          let mut stats := taskStats[0]!
          for (part, start, stop) in runs do
            let (expanded, checked) ← expandRange sys impl decodeCheck mergers parts part start stop stats pulses[0]?
            stats := checked
            paths := paths + expanded.ends
            violations := violations ++ expanded.violations
            deliver inboxes expanded.outs
          taskStats := taskStats.set! 0 stats
        else
          -- What a task's closure holds becomes shared between threads, which Lean never writes in place, so the
          -- tasks hold only the handed-over parts, and each merger keeps its open ranks.
          let claim ← IO.mkRef 0
          let mut workers := #[]
          for t in [0:max 1 (pulses.size - mergers)] do
            if let some pulse := pulses[t]? then
              workers := workers.push (← IO.asTask (prio := .dedicated)
                (expandWorker sys impl decodeCheck mergers parts runs claim inboxes (4 * tasks) taskStats[t]! pulse))
          let mut results := #[]
          for worker in workers do
            let (stats, ends, found) ← IO.ofExcept (← IO.wait worker)
            results := results.push stats
            paths := paths + ends
            violations := violations ++ found
          taskStats := results
        ranksDone := ranksDone + 1
        if let some found := violations[0]? then
          found? := some (parallelCounterexample sys impl parts (violations.foldl (earlierViolation parts) found))
          break
      previous := size
      rank := rank + 1
  finally
    discard <| callMergers calls none
    for task in running do discard <| IO.wait task
  if let some e := found? then return .error e
  let stats := taskStats.foldl addStats {}
  let figures : LayeredFigures :=
    {rank, ranksDone, openStates := left, peakOpenStates := peak, largestOpenRank := largest, parallel := true,
     wideCounts, stopped?}
  return .ok {stats with paths, layered? := some figures}

structure RunResult where
  stats : Stats
  counterexample? : Option Counterexample := none
  /-- The search that ran the system: `depth-first`, `layered` or `parallel`. -/
  search : String
  deriving Repr

/--
With pulses in `parallel`, those tasks search the system together (`exploreParallel`), bounded by `bound?`; with none,
one thread searches it as `STORE_ONCE_MODEL_SEARCH` says, where `parallel` means the depth-first search.
-/
def runSystem (sys : System) (impl : Impl) (pulse? : Option (IO.Ref Stats) := none)
    (parallel : Array (IO.Ref Stats) := #[]) (bound? : Option Bound := none) : IO RunResult := do
  if let some pulse := pulse? then pulse.set {}
  for pulse in parallel do pulse.set {}
  let decodeCheck := (← IO.getEnv "STORE_ONCE_MODEL_DECODE_CHECK") == some "1"
  let search ← IO.getEnv "STORE_ONCE_MODEL_SEARCH"
  let result ← if !parallel.isEmpty then exploreParallel sys impl decodeCheck parallel bound? else
    match search with
    | some "layered" => exploreLayered sys impl decodeCheck pulse?
    | none | some "parallel" => do
      let rankCheck := (← IO.getEnv "STORE_ONCE_MODEL_RANK_CHECK") == some "1"
      let explored ← explore sys impl decodeCheck rankCheck (initial sys) {} {} [] pulse?
      pure (explored.map fun (_, stats, paths) => {stats with paths := paths})
    | some _ => throw <| IO.userError "STORE_ONCE_MODEL_SEARCH must be layered, parallel or unset"
  if let some pulse := pulse? then pulse.set {}
  for pulse in parallel do pulse.set {}
  let name := if !parallel.isEmpty then "parallel" else if search == some "layered" then "layered" else "depth-first"
  return match result with
  | .error e => {stats := {}, counterexample? := some e, search := name}
  | .ok stats => {stats := stats, search := name}

def fixed : Array System := #[
  {name := "oneCreation", programs := #[#[], #[]], continuations := #[#[], #[]], roots := #[0, 0, 0]},
  {name := "differentKeys", programs := #[#[], #[]], continuations := #[#[], #[]], roots := #[0, 1, 0]},
  {name := "failShared", programs := #[#[.fail], #[]], continuations := #[#[], #[]], roots := #[0, 0, 0]},
  {name := "joinerError", programs := #[#[.spawn, .fail], #[]],
    continuations := #[#[.fetch 1], #[.fetch 0]], roots := #[0, 1]},
  {name := "shape1", programs := #[#[.fetch 1], #[.fetch 0]], continuations := #[#[], #[]], roots := #[0, 1, 0]},
  {name := "shape2", programs := #[#[.await 1], #[]], continuations := #[#[], #[.fetch 0]], roots := #[0, 1, 0]},
  {name := "shape3", programs := #[#[], #[.fetch 0]], continuations := #[#[.await 1], #[]], roots := #[0, 1, 0]},
  {name := "shape4", programs := #[#[], #[]], continuations := #[#[.await 1], #[.await 0]], roots := #[0, 1, 0]},
  {name := "shape5", programs := #[#[], #[.fetch 2], #[]],
    continuations := #[#[.await 1], #[.await 2], #[.await 0]], roots := #[0, 1, 2]},
  {name := "shape6", programs := #[#[.spawn], #[]], continuations := #[#[.await 1], #[.await 0]], roots := #[0, 1, 0]},
  {name := "splitJoinCut", programs := #[#[.spawn], #[.fetch 0, .fetch 2], #[.fetch 0]],
    continuations := #[#[.fetch 1], #[], #[]], roots := #[0, 1, 2]},
  {name := "joinerEnds", programs := #[#[], #[]], continuations := #[#[.fetch 1], #[.fetch 0]], roots := #[0, 1, 0]},
  {name := "mutualBesideJoin", programs := #[#[.fetch 2], #[], #[]],
    continuations := #[#[.fetch 1], #[.fetch 0], #[]], roots := #[0, 1, 2]},
  {name := "retryAlias", programs := #[#[.fetch 1], #[.spawn, .fail]],
    continuations := #[#[], #[.fetch 0]], roots := #[1, 0, 1]},
  {name := "retryAliasAfterFailure", programs := #[#[.fetch 1], #[.spawn, .fail]],
    continuations := #[#[], #[.fetch 0]], roots := #[0, 1, 1]},
  {name := "endedChild", programs := #[#[.fetch 1, .fetch 1], #[.spawnDetached], #[.spawn]],
    continuations := #[#[], #[], #[.fetch 0]], detached := #[#[], #[.await 2], #[]], roots := #[0, 2]},
  {name := "boundWork", programs := #[#[.spawnDetached], #[.spawn]],
    continuations := #[#[], #[.fetch 0]], detached := #[#[.await 1], #[]], roots := #[0, 1]},
  {name := "siblingJoin", programs := #[#[.spawnDetached, .spawn], #[.spawn], #[.spawn]],
    continuations := #[#[.await 2], #[.fetch 0], #[.await 1]], detached := #[#[.fetch 1], #[], #[]],
    roots := #[0, 1, 2]},
  {name := "siblingJoinTwoRoots", programs := #[#[.spawnDetached, .spawn], #[.spawn], #[]],
    continuations := #[#[.await 2], #[.fetch 0], #[]], detached := #[#[.fetch 1], #[], #[]],
    roots := #[0, 1]},
  {name := "outerEnded", programs := #[#[.fetch 1], #[.spawn], #[.fetch 0, .fetch 0]],
    continuations := #[#[], #[.fetch 2], #[]], roots := #[0, 2]},
  {name := "jobEndedLag", programs := #[#[.spawn], #[.fetch 0, .spawnDetached], #[.spawn]],
    continuations := #[#[.fetch 1], #[], #[.fetch 0]], detached := #[#[], #[.await 2], #[]],
    roots := #[0, 1, 2]},
  {name := "failedSource", programs := #[#[.await 1], #[.spawn, .fail]],
    continuations := #[#[], #[.fetch 0]], roots := #[1, 0, 0]},
  {name := "doubleFinish", programs := #[#[.fetch 1], #[], #[]],
    continuations := #[#[], #[.fetch 0, .await 2], #[.await 1]], roots := #[0, 2, 1]},
  {name := "cycleAfterCreation", programs := #[#[.await 1], #[], #[]],
    continuations := #[#[], #[.fetch 2], #[.fetch 0]], roots := #[0, 2, 0]},
  {name := "finishMapOrder", programs := #[#[.fetch 1], #[]],
    continuations := #[#[], #[.fetch 0]], roots := #[0, 1, 0]},
  -- `joinerEndsSplit`: `joinerEnds` with split checks. Key 1's continuation's check can find the cycle through key 0's
  -- continuation's edge into key 1 while key 0's job runs, and that job can end before the check's report, so the
  -- recheck finds the edge gone.
  {name := "joinerEndsSplit", programs := #[#[], #[]], continuations := #[#[.fetch 1], #[.fetch 0]],
    roots := #[0, 1, 0], splitCheck := true},
  -- `secondCycleSplit`: key 0's detached task D and its continuation C both fetch key 1, so key 1's continuation's
  -- fetch of key 0 can close two cycles at once, and so can its join on key 0's record while that record is inserted
  -- and not yet published. D's edge stops counting at D's end, which can come between the search and the report; C
  -- awaits key 1's job, so its edge still counts when the walk after the recheck runs.
  {name := "secondCycleSplit", programs := #[#[.spawnDetached], #[]], continuations := #[#[.await 1], #[.fetch 0]],
    detached := #[#[.fetch 1], #[]], roots := #[0, 1, 0], splitCheck := true},
  {name := "reentry", programs := #[#[.spawn], #[.fetch 0, .spawn], #[.spawn], #[.spawn]],
    continuations := #[#[.fetch 2], #[], #[.fetch 3, .fetch 1], #[.fetch 2]], roots := #[0, 1, 2, 3]},
  {name := "reNoRoot2", programs := #[#[.spawn], #[.fetch 0, .spawn], #[.spawn], #[.spawn]],
    continuations := #[#[.fetch 2], #[], #[.fetch 3, .fetch 1], #[.fetch 2]], roots := #[0, 1, 3]},
  {name := "tworepeat", programs := #[#[.spawn], #[.fetch 0, .spawn], #[.spawn], #[.spawn], #[.spawn], #[.spawn]],
    continuations := #[#[.fetch 2], #[], #[.fetch 3, .fetch 1], #[.fetch 4, .fetch 5], #[.fetch 3], #[.fetch 2]],
    roots := #[0, 1, 4, 5]},
  -- The model systems of sweep systems 26752 and 26756 (`modelSystems`), whose three-root forms only a bounded
  -- search reaches (`boundedStop`).
  {name := "model26752", programs := #[#[.spawn, .fetch 1], #[.spawn, .await 0]],
    continuations := #[#[.await 1], #[.fetch 0]], roots := #[0, 0]},
  {name := "model26756", programs := #[#[.spawn, .fetch 1], #[.spawn, .await 0]],
    continuations := #[#[.await 1], #[.await 0]], roots := #[0, 0]},
  -- The hold family. `holdMark` holds a fast hold beside a locked mark propagation at a counter of zero: key 0's
  -- continuation M, marked by a join that does not count; key 1's bind task H, whose inner job is M's; U, which holds
  -- H; and V, a later task of key 0 that holds U and revives its record. M then joins key 1, whose continuation's
  -- fetch of key 0 closes a cycle through that join once the cells' ends suspended it and V's hold made it count.
  {name := "holdMark", programs := #[#[], #[]], continuations := #[#[.fetch 1], #[.fetch 0]], roots := #[0, 1],
    cells := #[{key := 0, slot := 2, marked := true}, {key := 1, inner := [0]}, {key := 1, inputs := [1]},
      {key := 0, inputs := [2]}], prune := false},
  -- `holdRevive`: key 0's continuation C joins key 1; E revives key 0's record for a later life, whose end it queues;
  -- H, a later task of key 0, holds C and makes C's suspended join count again, which key 1's continuation's fetch
  -- of key 0 closes a cycle through.
  {name := "holdRevive", programs := #[#[], #[]], continuations := #[#[.fetch 1], #[.fetch 0]], roots := #[0, 1],
    cells := #[{key := 0, slot := 2}, {key := 0}, {key := 0, inputs := [0]}], prune := false},
  -- `holdRelive`: key 0's record ends with no join counting, so its end is queued, and E revives it; key 0's creation
  -- made key 1, whose continuation's join on key 2 has key 0 on its stack, and key 2's continuation fetches key 0.
  {name := "holdRelive", programs := #[#[.fetch 1], #[], #[]], continuations := #[#[], #[.fetch 2], #[.fetch 0]],
    roots := #[0, 2], cells := #[{key := 0}], prune := false},
  -- `holdKey`: key 2's task X holds key 0's continuation T through the gate before T joins key 1, so the join counts
  -- from key 2 too, and key 1's continuation's fetch of key 2 closes a cycle only through X's queued hold link.
  {name := "holdKey", programs := #[#[], #[], #[]], continuations := #[#[.fetch 1], #[.fetch 2], #[]],
    roots := #[0, 1, 2], cells := #[{key := 0, slot := 2}, {key := 2, inputs := [0]}], prune := false},
  -- `crossKeyLease`, the spec's cross-key holder case with a later lease: key 1's (K's) task c joins key 0 (A), key 2's
  -- (L's) bind task holds c, a lease E revives K after K's work ended, and A's job fetches K.
  {name := "crossKeyLease", programs := #[#[], #[], #[]], continuations := #[#[.fetch 1], #[.fetch 0], #[]],
    roots := #[0, 1, 2], cells := #[{key := 1, slot := 2}, {key := 2, inputs := [0]}, {key := 1}], prune := false},
  -- `holdOtherRevive`: holdKey with E, a task start of key 2 that revives key 2's record before X's entry, after X held
  -- T in a life that then ended or on the finished record; X's entry then finds a live life that its links do not
  -- count with.
  {name := "holdOtherRevive", programs := #[#[], #[], #[]], continuations := #[#[.fetch 1], #[.fetch 2], #[]],
    roots := #[0, 1, 2], cells := #[{key := 0, slot := 2}, {key := 2, inputs := [0]}, {key := 2}], prune := false},
  -- `holdReadMark`: key 0's task H holds key 0's continuation C once C's join on key 1 marked C and the record's end
  -- suspended that join; H's hold must find C marked, take the lock and make the join count again, which key 1's
  -- continuation's fetch of key 0 closes a cycle through.
  {name := "holdReadMark", programs := #[#[], #[]], continuations := #[#[.fetch 1], #[.fetch 0]], roots := #[0, 1],
    cells := #[{key := 0, slot := 2}, {key := 0, inputs := [0]}], prune := false},
  -- `holdDrainMark`: key 0's task H holds key 0's continuation C through the gate before C's join on key 1 marks C, and
  -- V, a later task of key 0, holds H once the record's end suspended that join; V's hold must find H marked, take
  -- the lock and make the join count again, which key 1's continuation's fetch of key 0 closes a cycle through.
  {name := "holdDrainMark", programs := #[#[], #[]], continuations := #[#[.fetch 1], #[.fetch 0]], roots := #[0, 1],
    cells := #[{key := 0, slot := 2}, {key := 0, inputs := [0]}, {key := 0, inputs := [1]}], prune := false},
  -- `holdMarkKey0`: holdMark with every task of key 0, so that no hold chain makes M's join count from its own key: U
  -- holds H through the gate beside H's locked hold of M, and V holds U once the record's end suspended M's join.
  {name := "holdMarkKey0", programs := #[#[], #[]], continuations := #[#[.fetch 1], #[.fetch 0]], roots := #[0, 1],
    cells := #[{key := 0, slot := 2, marked := true}, {key := 0, inner := [0]}, {key := 0, inputs := [1]},
      {key := 0, inputs := [2]}], prune := false},
  -- `keptLinkHold2`: key 0's task H holds key 0's continuation C, whose join on key 1 counts; X, another task of key
  -- 0, holds H before it enters, so H keeps counting after its end, when key 0's life ends and keeps H's link; X's
  -- entry revives key 0, and V, a task of the new life, holds H before X moves its links. V's hold alone makes C's
  -- join count from key 0 again through H's kept link, which key 1's continuation's fetch of key 0 closes a cycle
  -- through, and only that kept link starts V's search.
  {name := "keptLinkHold2", programs := #[#[], #[]], continuations := #[#[.fetch 1], #[.fetch 0]], roots := #[0, 1],
    cells := #[{key := 0, slot := 2}, {key := 0, inputs := [0]}, {key := 0, inputs := [1]}, {key := 0, inputs := [1]}],
    prune := false},
  -- `holdOwnEdge`: key 1's continuation D fetches key 0 and ends while key 1's job still runs, so D's edge counts
  -- through that job; G, a task of key 1, holds D. Key 0's continuation joins key 2, and key 2's creation fetches
  -- key 1, which closes the cycle through D's edge; G's check can meet that cycle before the fetch's own check, and
  -- leaves it to that check, since it passes none of G's links. It and the systems after it take one root request per
  -- key, since a second one on key 1 makes their searches outgrow the hold tier; `holdOwnEdgeCreated` fits with it.
  {name := "holdOwnEdge", programs := #[#[], #[], #[.fetch 1]], continuations := #[#[.fetch 2], #[.fetch 0], #[]],
    roots := #[0, 1, 2], cells := #[{key := 1, slot := 2}, {key := 1, inputs := [0]}], prune := false},
  -- `holdOwnEdgeKey0`: holdOwnEdge with G a task of key 0, so that G's hold also makes D's edge count from key 0.
  {name := "holdOwnEdgeKey0", programs := #[#[], #[], #[.fetch 1]], continuations := #[#[.fetch 2], #[.fetch 0], #[]],
    roots := #[0, 1, 2], cells := #[{key := 1, slot := 2}, {key := 0, inputs := [0]}], prune := false},
  -- `holdOwnEdgeKey2`: holdOwnEdge with G a task of key 2, whose hold closes a cycle of its own through D's edge and
  -- key 0's join on key 2.
  {name := "holdOwnEdgeKey2", programs := #[#[], #[], #[.fetch 1]], continuations := #[#[.fetch 2], #[.fetch 0], #[]],
    roots := #[0, 1, 2], cells := #[{key := 1, slot := 2}, {key := 2, inputs := [0]}], prune := false},
  -- `holdOwnEdgeInner`: holdOwnEdge with G a bind task of key 1 whose inner job is D's.
  {name := "holdOwnEdgeInner", programs := #[#[], #[], #[.fetch 1]], continuations := #[#[.fetch 2], #[.fetch 0], #[]],
    roots := #[0, 1, 2], cells := #[{key := 1, slot := 2}, {key := 1, inner := [0]}], prune := false},
  -- `holdOwnEdgeDetached`: D is key 1's detached task, whose edge into key 0 counts through key 1's creation while it
  -- runs; G, a task of key 1, holds D. Key 2's continuation joins key 1, and key 0's continuation's fetch of key 2
  -- closes the cycle through D's edge.
  {name := "holdOwnEdgeDetached", programs := #[#[], #[.spawnDetached], #[]],
    continuations := #[#[.fetch 2], #[], #[.fetch 1]], detached := #[#[], #[.fetch 0], #[]], roots := #[0, 1, 2],
    cells := #[{key := 1, slot := 3}, {key := 1, inputs := [0]}], prune := false},
  -- `holdOwnEdgeCreated`: holdOwnEdge with key 0 made by D's fetch, so that key 0's continuation's join on key 2 has
  -- key 1 on its stack, and with two root requests on key 1.
  {name := "holdOwnEdgeCreated", programs := #[#[], #[], #[.fetch 1]],
    continuations := #[#[.fetch 2], #[.fetch 0], #[]], roots := #[1, 1, 2],
    cells := #[{key := 1, slot := 2}, {key := 1, inputs := [0]}], prune := false},
  -- `holdOwnEdgeRevive`: holdOwnEdge with E, a task of key 1 that can revive key 1's record into a second life, and
  -- with no root request on key 0, which D's fetch makes; with one, its search outgrows the hold tier.
  {name := "holdOwnEdgeRevive", programs := #[#[], #[], #[.fetch 1]], continuations := #[#[.fetch 2], #[.fetch 0], #[]],
    roots := #[1, 2], cells := #[{key := 1, slot := 2}, {key := 1, inputs := [0]}, {key := 1}], prune := false},
  -- `holdOwnEdgeKey2Full`: holdOwnEdgeKey2 with a second root request on key 1, whose join of key 1 counts while G
  -- holds D (`replayCases`).
  {name := "holdOwnEdgeKey2Full", programs := #[#[], #[], #[.fetch 1]],
    continuations := #[#[.fetch 2], #[.fetch 0], #[]], roots := #[0, 1, 1, 2],
    cells := #[{key := 1, slot := 2}, {key := 2, inputs := [0]}], prune := false},
  -- `holdCloseStack`: holdOwnEdgeKey2 with no root request on key 1, so that key 2's creation makes key 1 and key 2
  -- stands on D's join's stack in every schedule: a hold's walk that reaches D's own edge through G names the stack
  -- chain's keys, and the hold's check must test those, not the walk's step from key 2 into key 0.
  {name := "holdCloseStack", programs := #[#[], #[], #[.fetch 1]], continuations := #[#[.fetch 2], #[.fetch 0], #[]],
    roots := #[0, 2], cells := #[{key := 1, slot := 2}, {key := 2, inputs := [0]}], prune := false},
  -- `holdCloseDeep`: key 3's creation makes key 2, whose creation makes key 1, and G is a task of key 3, so that D's
  -- join on key 0 has stack `[0, 1, 2, 3]`; once key 2's record ends, its stack edge drops out and the stack chain
  -- steps from key 3 to key 1, as G's hold chain does.
  {name := "holdCloseDeep", programs := #[#[], #[], #[.fetch 1], #[.fetch 2]],
    continuations := #[#[.fetch 3], #[.fetch 0], #[], #[]], roots := #[0, 3],
    cells := #[{key := 1, slot := 2}, {key := 3, inputs := [0]}], prune := false},
  -- `holdCloseKeyEdge`: key 2's continuation fetches key 1 in place of its creation, so that key 2 leads to key 1 by a
  -- continuation's edge, and stands on D's join's stack only where that continuation made key 1.
  {name := "holdCloseKeyEdge", programs := #[#[], #[], #[]], continuations := #[#[.fetch 2], #[.fetch 0], #[.fetch 1]],
    roots := #[0, 1, 2], cells := #[{key := 1, slot := 2}, {key := 2, inputs := [0]}], prune := false},
  -- `holdCloseRoot`: holdCloseStack with a second root request on key 0, whose join closes at its reserved key.
  {name := "holdCloseRoot", programs := #[#[], #[], #[.fetch 1]], continuations := #[#[.fetch 2], #[.fetch 0], #[]],
    roots := #[0, 0, 2], cells := #[{key := 1, slot := 2}, {key := 2, inputs := [0]}], prune := false},
  -- `holdCloseOwnEdge`: holdOwnEdgeKey2 without key 2's fetch of key 1, so that key 2 leads to key 1 only through G's
  -- link: the hold's check must still refuse the cycle `[0, 2, 1, 0]`, whose step 2 → 1 counts only through the hold.
  {name := "holdCloseOwnEdge", programs := #[#[], #[], #[]], continuations := #[#[.fetch 2], #[.fetch 0], #[]],
    roots := #[0, 1, 2], cells := #[{key := 1, slot := 2}, {key := 2, inputs := [0]}], prune := false},
  -- `holdCloseShortcut`: holdCloseOwnEdge with X, a task of key 3, holding D, and G', a task of key 2, holding X, beside
  -- G, another task of key 2, which holds D directly: once X and G' hold, G's link shortens their chain of holds and
  -- makes nothing count from a new key, so G's hold runs no check and must not be refused.
  {name := "holdCloseShortcut", programs := #[#[], #[], #[], #[]],
    continuations := #[#[.fetch 2], #[.fetch 0], #[], #[]], roots := #[0, 1, 2, 3],
    cells := #[{key := 1, slot := 2}, {key := 3, inputs := [0]}, {key := 2, inputs := [1]}, {key := 2, inputs := [0]}],
    prune := false},
  -- `holdCloseHeldHolder`: D, key 1's continuation, fetches key 0, which it makes, and ends; G, a task of key 2, holds
  -- D and ends, so G's link to D stops counting. Key 0's continuation then joins key 2, and F, a task of key 1, holds
  -- G: G counts again, so its link does, and D's edge into key 0 counts from key 2 again. The cycle `[2, 0, 2]` passes
  -- that link's step and no step of F's own link, so F's hold must be refused through the links that it makes count
  -- again.
  {name := "holdCloseHeldHolder", programs := #[#[], #[], #[]], continuations := #[#[.fetch 2], #[.fetch 0], #[]],
    roots := #[1, 2], cells := #[{key := 1, slot := 2}, {key := 2, inputs := [0]}, {key := 1, inputs := [1]}],
    prune := false},
  -- `holdCloseLiveBelow`: G, a task of key 0, holds D, key 2's continuation, whose fetch makes key 3; F, a task of key
  -- 2, holds D too, D ends and G ends, and F keeps D counting. Key 1's creation then joins key 0, and key 3's
  -- continuation joins key 1. G is F's inner job, so F's hold of it makes G count again: G's link leads key 0 to D's
  -- edge into key 3, and `[0, 3, 1, 0]` closes. D already counts from key 2 through F, so a check that tests only the
  -- holder's key and the keys above it finds nothing new, and F's hold must still be refused.
  {name := "holdCloseLiveBelow", programs := #[#[], #[.fetch 0], #[], #[]],
    continuations := #[#[], #[], #[.fetch 3], #[.fetch 1]], roots := #[0, 1, 2],
    cells := #[{key := 2, slot := 2}, {key := 0, inputs := [0]}, {key := 2, inputs := [0], inner := [1]}],
    prune := false},
  -- `epochHold`: key 1's detached task D fetches key 0, which it creates, and ends, and G, a task of key 1, holds D
  -- through the gate. D is in no job's closure, so once key 1's creation published, D's edge counts only while D runs
  -- or G holds it. Key 2's creation fetches key 1 while the second root request's join on key 1 counts, so its check
  -- takes the lock after that join ended without closing the gate and can run between G's two writes, where it reads
  -- D. Key 0's continuation then joins key 2, and the cycle that later checks must meet passes key 2's edge to key 1
  -- and D's edge to key 0.
  {name := "epochHold", programs := #[#[], #[.spawnDetached], #[.fetch 1]],
    continuations := #[#[.fetch 2], #[], #[]], detached := #[#[], #[.fetch 0], #[]], roots := #[1, 1, 2],
    cells := #[{key := 1, slot := 3}, {key := 1, inputs := [0]}], prune := false},
  -- `holdCloseKeptEdge`: D, key 1's continuation, fetches key 2 and ends, and F', a task of key 3, holds D. Key 1's
  -- life ends, so D's edge is kept; G, a task of key 1 that holds D, revives the record and ends, and its share, not
  -- yet given back, keeps the record counting. Key 0's creation made key 1, and key 2's continuation joins key 0. F, a
  -- task of key 3, then holds G: G's link makes D's kept edge count from key 1 again, and `[0, 1, 2, 0]` closes. D
  -- counts from key 3 through F' already, and its record is key 1's though its edge is of an earlier life, so F's hold
  -- must still be refused.
  {name := "holdCloseKeptEdge", programs := #[#[.fetch 1], #[], #[], #[]],
    continuations := #[#[], #[.fetch 2], #[.fetch 0], #[]], roots := #[0, 2, 3],
    cells := #[{key := 1, slot := 2}, {key := 1, inputs := [0]}, {key := 3, inputs := [0]}, {key := 3, inputs := [1]}],
    prune := false},
  -- `holdCloseFetchFirst`: G, key 2's continuation, fetches key 1 and ends unheld, and E, a task of key 2, keeps the
  -- record counting after its job ends. Key 0's creation makes key 2, key 1's continuation joins key 0, and key 0's
  -- creation then fetches key 1, whose check waits. F, a task of key 3, holds G: G's edge counts again, and
  -- `[0, 2, 1, 0]` closes. A search from key 0 meets `[0, 1, 0]` through the fetch's edge first, and F's hold must
  -- still be refused.
  {name := "holdCloseFetchFirst", programs := #[#[.fetch 2, .fetch 1], #[], #[], #[]],
    continuations := #[#[], #[.fetch 0], #[.fetch 1], #[]], roots := #[0, 1, 3],
    cells := #[{key := 2, slot := 2}, {key := 2}, {key := 3, inputs := [0]}], prune := false},
  -- `holdCloseKeptOwn`: C, key 0's continuation, fetches key 1 and ends, F', a task of key 2, holds C, and key 0's life
  -- ends, so C's edge is kept. E enters key 0's record and revives it, and key 1's continuation joins key 0. H, a task
  -- of key 0, then holds C: its link, in key 0's present life, makes C's kept edge count from key 0 again, and
  -- `[0, 1, 0]` closes. Every record above H is key 0's, C counts through F', and C has no kept link, so the hold must
  -- be searched all the same.
  {name := "holdCloseKeptOwn", programs := #[#[], #[], #[]], continuations := #[#[.fetch 1], #[.fetch 0], #[]],
    roots := #[0, 1, 2],
    cells := #[{key := 0, slot := 2}, {key := 2, inputs := [0]}, {key := 0}, {key := 0, inputs := [0]}],
    prune := false}]

def programs (keys : Nat) : Array (Array Op) := Id.run do
  let ordinary := (Array.range keys).flatMap fun k => #[Op.fetch k, Op.await k]
  let first := ordinary.push .spawn
  let last := first.push .fail
  let mut result := #[#[]]
  for op in last do result := result.push #[op]
  for a in first do
    for b in last do
      unless a == .spawn && b == .spawn do result := result.push #[a, b]
  return result

def options (keys : Nat) : Array (Array Op × Array Op) :=
  let cont := #[#[]] ++ (Array.range keys).flatMap (fun k => #[#[Op.fetch k], #[Op.await k]])
  (programs keys).flatMap fun p => cont.map (p, ·)

def optionCounts (keys : Nat) : Array Nat :=
  (options keys).foldl (fun counts (program, continuation) =>
    counts.modify (program.size + continuation.size) (· + 1)) (Array.replicate 4 0)

def convolve (a b : Array Nat) : Array Nat := Id.run do
  let mut result := Array.replicate (a.size + b.size - 1) 0
  for i in [0:a.size] do
    for j in [0:b.size] do result := result.modify (i + j) (· + a[i]! * b[j]!)
  return result

def stretch (a : Array Nat) (factor : Nat) : Array Nat := Id.run do
  let mut result := Array.replicate ((a.size - 1) * factor + 1) 0
  for i in [0:a.size] do result := result.set! (factor * i) a[i]!
  return result

def universeCounts (keys : Nat) : Array Nat :=
  let f := optionCounts keys
  if keys == 2 then (convolve f f).map (2 * ·)
  else
    let identity := convolve (convolve f f) f
    let transposition := convolve (stretch f 2) (optionCounts 1)
    let rotation := stretch f 3
    -- Three-key systems have stabilizers, so dividing the labelled count by six loses systems.
    (Array.range 10).map fun size =>
      (10 * identity[size]! + 6 * transposition[size]?.getD 0 + 2 * rotation[size]?.getD 0) / 6

def universeSize (keys bound : Nat) : Nat :=
  ((universeCounts keys).toList.take (bound + 1)).foldl (· + ·) 0

def shardSize (total i n : Nat) : Nat := (total + n - i) / n

/--
Whether strided shard `shardI` of `shardN` searches sweep system `index` of the `keys`-key universe: every `shardN`-th
system, but none that `STORE_ONCE_MODEL_SET_ASIDE` sets aside for a named Job.
-/
def stridedHas (setAside : Std.HashSet (Nat × Nat)) (shardI shardN keys index : Nat) : Bool :=
  index % shardN == shardI - 1 && !setAside.contains (keys, index)

/-- How many systems of a `keys`-key universe of `size` systems strided shard `shardI` of `shardN` searches. -/
def stridedCount (setAside : Std.HashSet (Nat × Nat)) (shardI shardN keys size : Nat) : Nat :=
  shardSize size shardI shardN -
    setAside.fold (fun n (k, i) => if k == keys && i < size && i % shardN == shardI - 1 then n + 1 else n) 0

/--
The sweep systems that `text` names as `keys:index`, comma-separated, where `sizes keys` is the size of the
`keys`-key universe that this run searches; the error names a malformed, unsearched or repeated name.
-/
def parseSweepNames (setting text : String) (sizes : Nat → Option Nat) : Except String (Array (Nat × Nat)) := do
  let mut names : Array (Nat × Nat) := #[]
  for part in (text.splitOn ",").filter (· != "") do
    let fields := part.splitOn ":"
    let some keys := (if fields.length == 2 then fields[0]? else none).bind String.toNat?
      | throw s!"{setting}: {part} is not keys:index"
    let some index := fields[1]?.bind String.toNat?
      | throw s!"{setting}: {part} is not keys:index"
    let some size := sizes keys
      | throw s!"{setting}: {part} names a {keys}-key system, and this run searches no {keys}-key universe"
    unless index < size do
      throw s!"{setting}: {part} is outside the {keys}-key universe of {size} systems"
    if names.contains (keys, index) then
      throw s!"{setting}: {part} is named twice"
    names := names.push (keys, index)
  return names

/-- A named Job runs only set-aside systems, since a strided shard searches every other one. -/
def checkRun (setAside run : Array (Nat × Nat)) : Except String Unit := do
  for (keys, index) in run do
    unless setAside.contains (keys, index) do
      throw s!"STORE_ONCE_MODEL_RUN: {keys}:{index} is not in STORE_ONCE_MODEL_SET_ASIDE, so a strided shard searches it too"

/--
For `shardN` strided shards: no shard searches a set-aside system, every other sweep system is in exactly one shard,
and each shard holds as many as `stridedCount` counts. With each set-aside system in one named Job, the shards and the
named Jobs then search each system of `sweeps` (key count and universe size) once.
-/
def checkSetAside (setAside : Std.HashSet (Nat × Nat)) (shardN : Nat) (sweeps : List (Nat × Nat)) :
    Except String Unit := do
  for (keys, size) in sweeps do
    let mut counts := Array.replicate shardN 0
    for index in [0:size] do
      let shard := index % shardN + 1
      let strided := stridedHas setAside shard shardN keys index
      let aside := setAside.contains (keys, index)
      if strided && aside then
        throw s!"sweep system {keys}:{index} is set aside, and strided shard {shard}/{shardN} searches it too"
      if !strided && !aside then
        throw s!"sweep system {keys}:{index} is in no strided shard of {shardN} and is not set aside"
      if strided then counts := counts.modify (shard - 1) (· + 1)
    for shard in [1:shardN + 1] do
      let counted := stridedCount setAside shard shardN keys size
      unless counts[shard - 1]! == counted do
        throw s!"strided shard {shard}/{shardN} searches {counts[shard - 1]!} {keys}-key systems and counts {counted}"

/-- The sweep-name settings refuse malformed, unsearched, out-of-universe and repeated names, and run names not set aside. -/
def checkSweepNames : IO Unit := do
  let sizes := fun (keys : Nat) => if keys == 2 then some 454 else none
  for text in ["2", "2:x", "2:1:3", "x:1", "3:0", "2:454", "2:1,2:1", "2:1,2:01"] do
    if let .ok _ := parseSweepNames "STORE_ONCE_MODEL_SET_ASIDE" text sizes then
      throw <| IO.userError s!"STORE_ONCE_MODEL_SET_ASIDE took {text}"
  match parseSweepNames "STORE_ONCE_MODEL_SET_ASIDE" "2:0,,2:453" sizes with
  | .ok names =>
    unless names == #[(2, 0), (2, 453)] do
      throw <| IO.userError s!"STORE_ONCE_MODEL_SET_ASIDE read 2:0,,2:453 as {names}"
  | .error message => throw <| IO.userError message
  if let .ok _ := checkRun #[(2, 0)] #[(2, 1)] then
    throw <| IO.userError "STORE_ONCE_MODEL_RUN took a name that is not set aside"
  if let .error message := checkSetAside (({} : Std.HashSet (Nat × Nat)).insert (2, 0) |>.insert (2, 7)) 3 [(2, 454)] then
    throw <| IO.userError message

def permutations (keys : Nat) : Array (Array Nat) :=
  if keys == 2 then #[#[0, 1], #[1, 0]]
  else #[#[0, 1, 2], #[0, 2, 1], #[1, 0, 2], #[1, 2, 0], #[2, 0, 1], #[2, 1, 0]]

def encode (p : Array Nat) (sys : System) : List Nat := Id.run do
  let mut out : Array Nat := #[]
  for newKey in [0:p.size] do
    let old := (Array.range p.size).find? (fun k => p[k]! == newKey) |>.getD 0
    for ops in #[sys.programs[old]!, sys.continuations[old]!] do
      out := out.push ops.size
      for op in ops do
        out := out.push (match op with
          | .fetch k => 2 * p[k]! | .await k => 2 * p[k]! + 1
          | .spawn => 2 * p.size | .fail => 2 * p.size + 1 | .spawnDetached => 2 * p.size + 2)
  return (out ++ (sys.roots.map (p[·]!) |>.qsort (· < ·))).toList

def canonical (sys : System) : Bool :=
  let base := encode (Array.range sys.programs.size) sys
  (permutations sys.programs.size).all fun p => !(encode p sys < base)

def rootMultisets (keys : Nat) : Array (Array Nat) := Id.run do
  let mut out := #[]
  for a in [0:keys] do
    for b in [a:keys] do
      for c in [b:keys] do out := out.push #[a, b, c]
  return out

/-- Two-key sweep system `index` for the bound `twoBound`, in `runSweep`'s order. -/
def twoKeySweepSystem (twoBound index : Nat) : Option System := Id.run do
  let opts := options 2
  let buckets := (Array.range 4).map fun size => opts.filter fun p => p.1.size + p.2.size == size
  let mut next := 0
  for size in (List.range (twoBound + 1)).reverse do
    for first in [0:4] do
      for second in [0:4] do
        if first + second != size then continue
        for a in buckets[first]! do
          for b in buckets[second]! do
            for roots in rootMultisets 2 do
              let sys : System := {programs := #[a.1, b.1], continuations := #[a.2, b.2], roots := roots}
              if !canonical sys then continue
              if next == index then return some sys
              next := next + 1
  return none

/--
Each model system with its sweep system's index among two-key systems. A sweep system whose three root requests make
it too large for a full search is searched in full with one of those requests left out; the named Job of that sweep
system (`STORE_ONCE_MODEL_RUN`) searches the model system after its other fixed systems, so that the bounded search of
the three-root form, which stops on the Job's time and memory, comes after it and takes only what it leaves.
-/
def modelSystems : List (String × Nat) := [("model26752", 26752), ("model26756", 26756)]

/--
Whether sweep system `index` of `keys` keys is a three-root form that `modelSystems` lists: its indices are in the
order of the two-key bound 6, under which the sweep holds those systems.
-/
def boundedForm (twoBound keys index : Nat) : Bool := keys == 2 && twoBound == 6 && modelSystems.any (·.2 == index)

/--
Each model system is its sweep system, in the full sweep's order, with one of its three root requests on key 0 left
out and nothing else changed; the check ties the name to the index, so that a change of order cannot move either.
-/
def checkModelSystems : IO Unit := do
  for (name, index) in modelSystems do
    let some sys := twoKeySweepSystem 6 index | throw <| IO.userError s!"{name}: no sweep system 2:{index}"
    let some model := fixed.find? (·.name == name) | throw <| IO.userError s!"{name} is not a fixed system"
    unless sys.roots == #[0, 0, 0] && model.roots == #[0, 0] &&
        reprStr {model with name := sys.name, roots := sys.roots} == reprStr sys do
      throw <| IO.userError s!"{name} is not sweep system 2:{index} with a root request on key 0 left out"
    IO.println s!"model-system {name} roots={model.roots} sweep-system=2:{index} roots={sys.roots}"

def printCounterexample (name : String) (sys : System) (e : Counterexample) : IO Unit := do
  IO.println s!"system={sys.name} {name}: property {e.violation.property}: {e.violation.message}"
  IO.println s!"system={reprStr sys}"
  for (step, i) in e.trace.zipIdx do IO.println s!"  {i+1}. {reprStr step}"
  IO.println s!"state={reprStr e.state}"
  (← IO.getStdout).flush

structure Totals where
  systems : Nat := 0
  states : Nat := 0
  transitions : Nat := 0
  paths : Nat := 0
  compared : Nat := 0
  comparedNs : Nat := 0
  secondNames : Nat := 0
  writes : Array Nat := Array.replicate setters.size 0
  /-- Each bounded search's figures (`runSweep`), for the PASS line. -/
  bounded : Array String := #[]
  deriving Inhabited, Repr

def mergeTotals (a b : Totals) : Totals := {
  systems := a.systems + b.systems
  states := a.states + b.states
  transitions := a.transitions + b.transitions
  paths := a.paths + b.paths
  compared := a.compared + b.compared
  comparedNs := a.comparedNs + b.comparedNs
  writes := addWrites a.writes b.writes
  secondNames := a.secondNames + b.secondNames
  bounded := a.bounded ++ b.bounded}

def Totals.add (t : Totals) (s : Stats) : Totals :=
  mergeTotals t {
    systems := 1, states := s.states, transitions := s.transitions, paths := s.paths
    compared := s.compared, comparedNs := s.comparedNs, writes := s.writes, secondNames := s.secondNames}

def procPeakKiB (text : String) : Nat :=
  let line := (text.splitOn "\n").find? (·.startsWith "VmHWM:") |>.getD ""
  (((line.drop 6).toString.trimAscii.toString.splitOn " ").filterMap String.toNat?).head?.getD 0

def peakKiB : IO Nat := do
  try
    return procPeakKiB (← IO.FS.readFile "/proc/self/status")
  catch _ => return 0

structure SnapshotProbe where
  number : Nat
  tokens : List Nat

def emptyTable {σ : Type} : Table Nat σ := {nextRecord := 0}

def fourRecords {σ : Type} : Table Nat σ :=
  (reserve (reserve (reserve (reserve emptyTable 0 false none).table 1 false none).table 2 false none).table 3 false none).table

def viewOf (views : List (Nat × TokenView)) (id : Nat) : Id (Option TokenView) :=
  pure ((views.find? (·.1 == id)).map (·.2))

/-- The name of a check's verdict, which the API checks compare. -/
def named {κ σ : Type} [BEq κ] [Hashable κ] (o : Update κ σ (Option (Verdict κ σ))) : Option (List κ) :=
  o.value.map (·.name)

def checkSnapshots : IO Unit := do
  let t : Table Nat SnapshotProbe := fourRecords
  let snapshot : SnapshotProbe := ⟨41, [5, 9]⟩
  let views := [(5, ({record := 1, live := true} : TokenView)), (9, {record := 3, live := true})]
  let live (_ : SnapshotProbe) : Id Bool := pure false
  let empty (_ : Nat) : Id (List (Target Nat SnapshotProbe × Option Nat)) := pure []
  let made := Id.run <| join empty never never live (·.number) (·.tokens) allLive (viewOf views) t 0 [0, 2] (some 2)
  let .ok _ := made.value | throw <| IO.userError "snapshot API setup join was rejected"
  let edges (r : Nat) : Id (List (Target Nat SnapshotProbe × Option Nat)) := pure <|
    if r == 0 then [(.snapshot snapshot, none)] else if r == 3 then [(.key 2, some 9)] else []
  let found := Id.run <| checkFetch edges never never live (·.number) (·.tokens) allLive (viewOf views)
    made.table 0 (.snapshot snapshot)
  unless named found == some [0, 3, 2, 0] do
    throw <| IO.userError s!"opaque snapshot did not reach a closure token's record: {named found}"
  let found := Id.run <| checkFetch edges never never (fun _ => pure true) (·.number) (·.tokens) allLive
    (viewOf views) made.table 0 (.snapshot snapshot)
  unless found.value.isNone do throw <| IO.userError "finished snapshot's explicit target caused a false cycle"
  let foreign (r : Nat) : Id (List (Target Nat SnapshotProbe × Option Nat)) := pure <|
    if r == 0 then [(.snapshot snapshot, none)] else if r == 3 then [(.key 2, some 10)] else []
  let found := Id.run <| checkFetch foreign never never live (·.number) (·.tokens) allLive (viewOf views)
    made.table 3 (.key 2)
  unless found.value.isNone do throw <| IO.userError "a snapshot reached another task in its maker record"
  let inputViews := [(5, ({record := 1, live := true, inputs := [9]} : TokenView)), (9, {record := 3, live := true})]
  let viaInput := Id.run <| checkFetch edges never never live (·.number) (fun _ => [5]) allLive (viewOf inputViews)
    made.table 0 (.snapshot snapshot)
  unless named viaInput == some [0, 3, 2, 0] do throw <| IO.userError "a snapshot did not follow its token's inputs"
  let found := Id.run <| checkFetch edges never never live (·.number) (·.tokens) (fun _ => pure .ended) (viewOf views)
    made.table 0 (.snapshot snapshot)
  unless found.value.isNone && found.endedJoins == 1 do
    throw <| IO.userError "a join outlived its own scope"
  let fading (r : Nat) : StateM Nat (List (Target Nat SnapshotProbe × Option Nat)) := do
    if r == 0 then return [(.key 1, none)]
    if r == 1 then
      let reads ← get
      set (reads + 1)
      return if reads == 0 then [(.key 2, some 5)] else []
    return []
  let falseM (_ : Nat) : StateM Nat Bool := pure false
  let lifeM (_ : Nat) : StateM Nat JoinLife := pure .live
  let liveM (_ : SnapshotProbe) : StateM Nat Bool := pure false
  let (found, reads) := (join fading falseM falseM liveM (·.number) (·.tokens) lifeM (fun _ => pure none)
    t 0 [0, 2] (some 2)).run 0
  match found.value with
  | .ok _ =>
    unless reads >= 2 do throw <| IO.userError "the found edge was not rechecked"
  | .error v => throw <| IO.userError s!"an expired edge caused a false cycle {v.name}"
  IO.println "API checks: opaque snapshot closures, token filtering, task expiry, join scope and edge revalidation passed"

def checkHolds : IO Unit := do
  let t : ModelTable := fourRecords
  let empty (_ : Nat) : Id (List (Target Nat Nat × Option Nat)) := pure []
  let made := Id.run <| join empty never never never id noSnapTokens allLive noToken t 0 [0, 2] (some 2)
  let .ok _ := made.value | throw <| IO.userError "held-work setup join was rejected"
  let kept := keepEdges (finishRecord made.table 3).table 3 [(7, .key 2)]
  let held := hold kept 20 1 [(7, 3)] []
  unless held.value == ({resumed := 0} : HoldResult) do
    throw <| IO.userError "a hold of a live task resumed a join"
  let edges (r : Nat) : Id (List (Target Nat Nat × Option Nat)) := pure (if r == 0 then [(.key 1, none)] else [])
  let views := [(20, ({record := 1, live := true} : TokenView)), (7, {record := 3, live := true})]
  let found := Id.run <| checkJoins edges never never never id noSnapTokens allLive (viewOf views) held.table
  unless named found == some [0, 1, 2, 0] do
    throw <| IO.userError s!"held work kept from a finished record did not count from its holder's key: {named found}"
  let found := Id.run <| checkJoins edges never never never id noSnapTokens allLive (viewOf views) kept
  unless found.value.isNone do throw <| IO.userError "a token's kept edges counted without a holder"
  let deadHolder := [(20, ({record := 1, live := false} : TokenView)), (7, {record := 3, live := true})]
  let found := Id.run <| checkJoins edges never never never id noSnapTokens allLive (viewOf deadHolder) held.table
  unless found.value.isNone do throw <| IO.userError "a holder that stopped living kept its held work"
  let released := unlink held.table 20 [7]
  unless released.holders.isEmpty && (released.records[1]?.map (·.links)) == some [] do
    throw <| IO.userError "a release left a hold link"
  let found := Id.run <| checkJoins edges never never never id noSnapTokens allLive (viewOf views) released
  unless found.value.isNone do throw <| IO.userError "a released task still counted from its holder's key"
  let forwarded := complete made.table 1 1 [7]
  let jobEdges (r : Nat) : Id (List (Target Nat Nat × Option Nat)) := pure <|
    if r == 0 then [(.key 1, none)] else if r == 3 then [(.key 2, some 7)] else []
  let jobViews := [(7, ({record := 3, live := true} : TokenView))]
  let found := Id.run <| checkJoins jobEdges never never never id noSnapTokens allLive (viewOf jobViews) forwarded
  unless named found == some [0, 1, 3, 2, 0] do
    throw <| IO.userError s!"a record did not reach its created job's work in the maker's record: {named found}"
  let doneJob := [(7, ({record := 3, live := false} : TokenView))]
  let found := Id.run <| checkJoins jobEdges never never never id noSnapTokens allLive (viewOf doneJob) forwarded
  unless found.value.isNone do throw <| IO.userError "a finished job token still reached its maker's work"
  let root := Id.run <| join empty never never never id noSnapTokens allLive noToken t 0 [0] none (scope? := some 30)
  let .ok _ := root.value | throw <| IO.userError "holder-key setup join was rejected"
  let linked := (hold root.table 21 1 [(30, 0)] []).table
  let chain := [(30, ({record := 0, live := true} : TokenView)), (21, {record := 1, live := true})]
  let found := Id.run <| checkJoins edges never never never id noSnapTokens allLive (viewOf chain) linked
  unless named found == some [0, 1, 0] do
    throw <| IO.userError s!"a holder's key did not join the held join's stack: {named found}"
  let found := Id.run <| checkJoins edges never never never id noSnapTokens allLive (viewOf chain) root.table
  unless found.value.isNone do throw <| IO.userError "a key off the stack closed a cycle without a holder"
  let gone := (finishRecord linked 1).table
  let found := Id.run <| checkJoins edges never never never id noSnapTokens allLive (viewOf chain) gone
  unless found.value.isNone do throw <| IO.userError "a holder key with no live record still counted"
  IO.println "API checks: hold links, holder keys, created job closures and holder lifetimes passed"

def checkJoinEdge : IO Unit := do
  let t : ModelTable := fourRecords
  let empty (_ : Nat) : Id (List (Target Nat Nat × Option Nat)) := pure []
  let first := Id.run <| join empty never never never id noSnapTokens allLive noToken t 0 [0, 1] (some 1)
  let .ok _ := first.value | throw <| IO.userError "join-edge setup join was rejected"
  let edges (r : Nat) : Id (List (Target Nat Nat × Option Nat)) := pure <|
    if r == 0 then [(.key 2, none)] else if r == 2 then [(.key 1, none)] else []
  let second := Id.run <| join edges never never never id noSnapTokens allLive noToken first.table 2 [2, 0] (some 0)
  match second.value with
  | .error v =>
    unless v.name == [0, 2, 1, 0] && second.endedJoins == 1 do
      throw <| IO.userError s!"a join's own edge closed the wrong cycle against another join: {v.name}"
  | .ok _ => throw <| IO.userError "a join's own edge was not checked against the other live joins"
  let quiet := Id.run <| join edges never never never id noSnapTokens allLive noToken t 2 [2, 0] (some 0)
  let .ok _ := quiet.value | throw <| IO.userError "a join with no other live join was rejected"
  IO.println "API checks: a join's own edge against other live joins passed"

def checkSnapshotLinks : IO Unit := do
  let t : Table Nat SnapshotProbe := fourRecords
  let snapshot : SnapshotProbe := ⟨51, [5]⟩
  let live (_ : SnapshotProbe) : Id Bool := pure false
  let empty (_ : Nat) : Id (List (Target Nat SnapshotProbe × Option Nat)) := pure []
  let made := Id.run <| join empty never never live (·.number) (·.tokens) allLive noToken t 0 [0, 3] (some 3)
  let .ok _ := made.value | throw <| IO.userError "snapshot-link setup join was rejected"
  let views := [(5, ({record := 1, live := true} : TokenView)), (6, {record := 1, live := true}),
    (8, {record := 2, live := true}), (9, {record := 2, live := true})]
  let edges (r : Nat) : Id (List (Target Nat SnapshotProbe × Option Nat)) := pure <|
    if r == 0 then [(.snapshot snapshot, none)] else if r == 2 then [(.key 3, some 8), (.key 3, some 9)] else []
  let closureHold := (hold made.table 5 1 [(8, 2)] []).table
  let found := Id.run <| checkFetch edges never never live (·.number) (·.tokens) allLive (viewOf views)
    closureHold 0 (.snapshot snapshot)
  unless named found == some [0, 1, 3, 0] do
    throw <| IO.userError s!"a snapshot path missed a hold of its closure token: {named found}"
  let otherHold := (hold made.table 6 1 [(9, 2)] []).table
  let found := Id.run <| checkFetch edges never never live (·.number) (·.tokens) allLive (viewOf views)
    otherHold 0 (.snapshot snapshot)
  unless found.value.isNone do
    throw <| IO.userError s!"a snapshot path followed a hold of a token outside its closure: {named found}"
  IO.println "API checks: snapshot paths follow only their closure's holds passed"

/--
`handedOnTwice` across records: `K`'s creation runs `c`, then `m ← c.mapM pure` and `d ← m.bindM pure`
and returns `d`; `L`'s token holds `d`; `K` finishes; then `A`'s work joins `L` from `[L, A]`, and
`c`'s kept edge to `A` closes the cycle only through the holds that `K`'s tokens made.
-/
def handedOnTwiceAcrossRecords (finish : ModelTable → Nat → ModelTable) : Option (List Nat) := Id.run do
  let (a, k, l) := (0, 1, 2)
  let (c, m, d, lToken) := (30, 31, 32, 40)
  let mut t : ModelTable := fourRecords
  t := (hold t m k [(c, k)] []).table
  t := (hold t d k [(m, k)] []).table
  t := (hold t lToken l [(d, k)] []).table
  t := keepEdges (finish t k) k [(c, .key a)]
  let views := [(lToken, ({record := l, live := true} : TokenView)), (d, {record := k, live := true}),
    (m, {record := k, live := true}), (c, {record := k, live := true})]
  let empty (_ : Nat) : Id (List (Target Nat Nat × Option Nat)) := pure []
  let u := Id.run <| join empty never never never id noSnapTokens allLive (viewOf views) t l [l, a] (some a)
  return match u.value with
    | .error v => some v.name
    | .ok _ => none

def checkKeptLinks : IO Unit := do
  let found := handedOnTwiceAcrossRecords fun t r => (finishRecord t r).table
  unless found == some [2, 0, 2] do
    throw <| IO.userError s!"handedOnTwiceAcrossRecords lost the holds of a finished record's tokens: {found}"
  let dropLinks (t : ModelTable) (r : Nat) : ModelTable :=
    {(finishRecord t r).table with keptLinks := t.keptLinks}
  match handedOnTwiceAcrossRecords dropLinks with
  | none => IO.println "control finish-drops-hold-links failed property 3 on handedOnTwiceAcrossRecords: no cycle error"
  | some keys => throw <| IO.userError s!"control finish-drops-hold-links did not fail: {keys}"
  let released : ModelTable := unlink (finishRecord (hold fourRecords 31 1 [(30, 1)] []).table 1).table 31 [30]
  unless released.keptLinks.isEmpty && released.holders.isEmpty do
    throw <| IO.userError "a release after the holder record's finish left a kept link"
  let revivedHold : ModelTable := (hold (finishRecord (fourRecords : ModelTable) 1).table 31 1 [(30, 1)] []).table
  unless revivedHold.keptLinks.getD 31 [] == [30] && (revivedHold.records[1]?.map (·.links)) == some [] do
    throw <| IO.userError "a hold made after its holder record finished was not kept by its token"
  IO.println "API checks: finished records' hold links stay reachable until release passed"

/--
`handedOnAcrossKeys`: `K`'s task `c` joins `A` from `[A, K]`; holders in `K` and then `L` hold `c`
(`chain` adds one more holder in `K`); `A` then fetches `L`. The error names the holder key `L` and
names `K` only while `K`'s work is unfinished, once for each holder cell of `K` below the top holder: each is a
node of its own on the cycle.
-/
def handedOnAcrossKeys (chain kDone : Bool) : Option (List Nat) := Id.run do
  let (a, k, l) := (0, 1, 2)
  let (c, b, extra, lToken) := (30, 31, 32, 40)
  let empty (_ : Nat) : Id (List (Target Nat Nat × Option Nat)) := pure []
  let joined := Id.run <| join empty never never never id noSnapTokens allLive noToken (fourRecords : ModelTable)
    a [a, k] (some k) (scope? := some c) (outlivesOwner := true)
  let mut t := joined.table
  t := (hold t b k [(c, k)] []).table
  let top := if chain then extra else b
  if chain then t := (hold t extra k [(b, k)] []).table
  t := (hold t lToken l [(top, k)] []).table
  if kDone then t := (finishRecord t k).table
  let views := [(c, ({record := k, live := true} : TokenView)), (b, {record := k, live := true}),
    (extra, {record := k, live := true}), (lToken, {record := l, live := true})]
  let edges (r : Nat) : Id (List (Target Nat Nat × Option Nat)) := pure (if r == a then [(.key l, none)] else [])
  return named (Id.run <| checkFetch edges never never never id noSnapTokens allLive (viewOf views) t a (.key l))

def checkHeldKeys : IO Unit := do
  for chain in [false, true] do
    let ended := handedOnAcrossKeys chain true
    unless ended == some [0, 2, 0] do
      throw <| IO.userError s!"handedOnAcrossKeys chain={chain}: the error must name exactly A and L: {ended}"
    let running := handedOnAcrossKeys chain false
    let expected := if chain then [0, 2, 1, 1, 0] else [0, 2, 1, 0]
    unless running == some expected do
      throw <| IO.userError s!"handedOnAcrossKeys chain={chain}: an unfinished K must be named at each of its holder cells, {expected}: {running}"
  IO.println "API checks: held-join cycle errors name holder keys and only unfinished joining keys passed"

def checkHeldOwnKey : IO Unit := do
  let (k, x, z) := (0, 1, 2)
  let empty (_ : Nat) : Id (List (Target Nat Nat × Option Nat)) := pure []
  for heldRecord in [z, 3] do
    let scope := if heldRecord == z then 31 else 30
    let joined := Id.run <| join empty never never never id noSnapTokens allLive noToken (fourRecords : ModelTable)
      x [x, z] (some z) (scope? := some scope) (outlivesOwner := true)
    let linked := (hold joined.table 20 k [(31, heldRecord)] []).table
    let views := [(20, ({record := k, live := true, inner := [31]} : TokenView)),
      (30, {record := z, live := true}), (31, {record := heldRecord, live := true})]
    let edges (r : Nat) : Id (List (Target Nat Nat × Option Nat)) := pure <|
      if r == x then [(.key k, none)]
      else if r == heldRecord then [(.key x, some 31)]
      else if r == z then [(.key x, some 30)] else []
    let found := Id.run <| checkFetch edges never never never id noSnapTokens allLive (viewOf views) linked x (.key k)
    -- With `heldRecord = 3` the hold reaches task 31 outside the join, and the only cycle,
    -- `x → k → x`, passes no join edge: the join's scope task 30 is not held.
    let expected := if heldRecord == z then some [x, k, z, x] else none
    unless named found == expected do
      throw <| IO.userError s!"tokenlessJob heldRecord={heldRecord}: a hold of the joining task puts its owner on the cycle; a held task outside the join gives no join edge: {named found}"
  IO.println "API checks: cycles through holds name the owner only through a hold of its joining task passed"

/--
`holdWalks`: a root join of key 1 counts, and `g` (40), a task of record 2, holds `d` (31). Record 1's `d` has an edge
into key 0, record 0 one into key 2 and record 2 one into key 1: the walk from the join to `g`'s link and the walk from
`d`'s edge back to key 1 share records 0 and 2, so the closed walk through the link erases, from the link, to no cycle
with a join's step, and the hold's check names the join's cycle `[1, 0, 2, 1]`, which `d`'s fetch also names. With
`disjoint`, `d` is record 3's and record 1's edge goes into key 2: the cycle `[1, 2, 1]` passes the link, its walks
share no record, and the hold's check names it. Returns the hold's check and `d`'s fetch check.
-/
def holdWalks (disjoint : Bool) : Option (List Nat) × Option (List Nat) := Id.run do
  let empty (_ : Nat) : Id (List (Target Nat Nat × Option Nat)) := pure []
  let joined := Id.run <| join empty never never never id noSnapTokens allLive noToken (fourRecords : ModelTable)
    1 [1] none
  let dRecord := if disjoint then 3 else 1
  let held := (hold joined.table 40 2 [(31, dRecord)] []).table
  let views := [(31, ({record := dRecord, live := true} : TokenView)), (40, {record := 2, live := true})]
  let edges (r : Nat) : Id (List (Target Nat Nat × Option Nat)) := pure <|
    if disjoint then (if r == 1 then [(.key 2, none)] else if r == 3 then [(.key 1, some 31)] else [])
    else if r == 1 then [(.key 0, some 31)] else if r == 0 then [(.key 2, none)]
    else if r == 2 then [(.key 1, none)] else []
  let fresh : Fresh := {tokens := [31], links := [(40, 31)]}
  let atHold := Id.run <| checkJoins edges never never never id noSnapTokens allLive (viewOf views) held
    (fresh? := some fresh)
  let atFetch := Id.run <| checkFetch edges never never never id noSnapTokens allLive (viewOf views) held dRecord
    (.key (if disjoint then 1 else 0))
  return (named atHold, named atFetch)

/--
`holdCloser`: record 3, which record 0 reserved, joins key 1 with key 0 on its stack, so key 0's stack edge counts and
closes the join's cycles. `g` (40), a task of record 2, holds `d` (31), a task of record 3 with an edge into key 0.
With `onWalk`, record 1's edge goes into key 0 and record 0's into key 2: the walk from the join to `g`'s link passes
key 0, so erasure from the link's step back to key 0 keeps no join step, and the hold's check names the join's cycle
`[1, 0, 3, 1]`, which record 1's fetch also names. Without it, record 1's edge goes into key 2: the cycle
`[1, 2, 0, 3, 1]` passes the link, and the hold's check names it. Returns the hold's check and record 1's fetch check.
-/
def holdCloser (onWalk : Bool) : Option (List Nat) × Option (List Nat) := Id.run do
  let empty (_ : Nat) : Id (List (Target Nat Nat × Option Nat)) := pure []
  let t : ModelTable := (reserve (reserve emptyTable 0 false none).table 1 false none).table
  let t := (reserve (reserve t 2 false none).table 3 false (some 0)).table
  let joined := Id.run <| join empty never never never id noSnapTokens allLive noToken t 1 [1, 3, 0] (some 3)
  let held := (hold joined.table 40 2 [(31, 3)] []).table
  let views := [(31, ({record := 3, live := true} : TokenView)), (40, {record := 2, live := true})]
  let edges (r : Nat) : Id (List (Target Nat Nat × Option Nat)) := pure <|
    if r == 1 then [(.key (if onWalk then 0 else 2), none)] else if r == 0 && onWalk then [(.key 2, none)]
    else if r == 3 then [(.key 0, some 31)] else []
  let fresh : Fresh := {tokens := [31], links := [(40, 31)]}
  let atHold := Id.run <| checkJoins edges never never never id noSnapTokens allLive (viewOf views) held
    (fresh? := some fresh)
  let atFetch := Id.run <| checkFetch edges never never never id noSnapTokens allLive (viewOf views) held 1
    (.key (if onWalk then 0 else 2))
  return (named atHold, named atFetch)

/--
`holdNamedSteps`, `holdOwnEdgeKey2`'s failing states: D (6), key 1's continuation, joins key 0, key 0's continuation's
edge into key 2 waits for its own check, and G (1001), a task of key 2, holds D, so D's edge counts from key 2 for the
first time and the hold's check runs. With `stackEdge`, key 2's creation made key 1, so key 2's stack edge counts; with
`keyEdge`, key 2's creation's edge into key 1 counts. Either way the edge's own check names `[0, 2, 1, 0]` before the
hold, and G's link, a step that the hold made count, lies on that cycle, so the hold's check names it too. With
neither, key 2 leads to key 1 only through G's link, and the hold's check names the cycle. Returns the edge's check
before the hold and the hold's check.
-/
def holdNamedSteps (stackEdge keyEdge : Bool) : Option (List Nat) × Option (List Nat) := Id.run do
  let empty (_ : Nat) : Id (List (Target Nat Nat × Option Nat)) := pure []
  let t : ModelTable := (reserve (reserve emptyTable 0 false none).table 2 false none).table
  let t := (reserve t 1 false (if stackEdge then some 1 else none)).table
  let joined := Id.run <| join empty never never never id noSnapTokens allLive noToken t 0
    (if stackEdge then [0, 1, 2] else [0, 1]) (some 2) (scope? := some 6)
  let held := (hold joined.table 1001 1 [(6, 2)] []).table
  let views := [(2, ({record := 0, live := true} : TokenView)), (6, {record := 2, live := true}),
    (1001, {record := 1, live := true})]
  let edges (r : Nat) : Id (List (Target Nat Nat × Option Nat)) := pure <|
    if r == 0 then [(.key 2, some 2)] else if r == 1 && keyEdge then [(.key 1, none)]
    else if r == 2 then [(.key 0, some 6)] else []
  let fresh : Fresh := {tokens := [6], links := [(1001, 6)]}
  let atEdge := Id.run <| checkFetch edges never never never id noSnapTokens allLive (viewOf views) joined.table 0
    (.key 2)
  let atHold := Id.run <| checkJoins edges never never never id noSnapTokens allLive (viewOf views) held
    (fresh? := some fresh)
  return (named atEdge, named atHold)

/--
`holdDeepChain`, `holdCloseDeep`'s state: key 3's creation made key 2, whose creation made key 1, D (6), key 1's
continuation, joins key 0 with stack `[0, 1, 2, 3]`, key 0's continuation's edge into key 3 waits for its own check, and
G (1001), a task of key 3, holds D. Before the hold the edge's check names `[0, 3, 2, 1, 0]` through the stack chain.
With `dEdge`, D's edge into key 0 counts from key 3 for the first time, so the hold's check runs, and `[0, 3, 1, 0]`'s
step from key 3 to key 1, past key 2, counts only through G's link: the hold's check names it. Without it, D has no edge,
and D's join already counts from key 3 through its stack, so the hold makes nothing count from a new key and its check
names nothing. Returns the edge's check before the hold and the hold's check.
-/
def holdDeepChain (dEdge : Bool) : Option (List Nat) × Option (List Nat) := Id.run do
  let empty (_ : Nat) : Id (List (Target Nat Nat × Option Nat)) := pure []
  let t : ModelTable := (reserve (reserve emptyTable 0 false none).table 3 false none).table
  let t := (reserve (reserve t 2 false (some 1)).table 1 false (some 2)).table
  let joined := Id.run <| join empty never never never id noSnapTokens allLive noToken t 0 [0, 1, 2, 3] (some 3)
    (scope? := some 6)
  let held := (hold joined.table 1001 1 [(6, 3)] []).table
  let views := [(2, ({record := 0, live := true} : TokenView)), (6, {record := 3, live := true}),
    (1001, {record := 1, live := true})]
  let edges (r : Nat) : Id (List (Target Nat Nat × Option Nat)) := pure <|
    if r == 0 then [(.key 3, some 2)] else if r == 1 then [(.key 2, none)] else if r == 2 then [(.key 1, none)]
    else if r == 3 && dEdge then [(.key 0, some 6)] else []
  let fresh : Fresh := {tokens := [6], links := [(1001, 6)]}
  let atEdge := Id.run <| checkFetch edges never never never id noSnapTokens allLive (viewOf views) joined.table 0
    (.key 3)
  let atHold := Id.run <| checkJoins edges never never never id noSnapTokens allLive (viewOf views) held
    (fresh? := some fresh)
  return (named atEdge, named atHold)

/--
`holdShortcut`: D (6), key 1's continuation, joins key 0, key 0's continuation's edge into key 2 waits for its own check,
X (1003), a task of key 3, holds D, and G' (1002), a task of key 2, holds X: D's edge and D's join already count from
keys 3 and 2, and the edge's check names `[0, 2, 3, 1, 0]`. Then G (1001), another task of key 2, holds D. Its link
steps from key 2 straight to key 1, a step that counts only through it, but the hold makes nothing count from a new key,
so its check names nothing. Returns the edge's check before G's hold and G's hold's check.
-/
def holdShortcut : Option (List Nat) × Option (List Nat) := Id.run do
  let empty (_ : Nat) : Id (List (Target Nat Nat × Option Nat)) := pure []
  let t : ModelTable := (reserve (reserve emptyTable 0 false none).table 2 false none).table
  let t := (reserve (reserve t 1 false none).table 3 false none).table
  let joined := Id.run <| join empty never never never id noSnapTokens allLive noToken t 0 [0, 1] (some 2)
    (scope? := some 6)
  let before := (hold (hold joined.table 1003 3 [(6, 2)] []).table 1002 1 [(1003, 3)] []).table
  let held := (hold before 1001 1 [(6, 2)] []).table
  let views := [(2, ({record := 0, live := true} : TokenView)), (6, {record := 2, live := true}),
    (1001, {record := 1, live := true}), (1002, {record := 1, live := true}), (1003, {record := 3, live := true})]
  let edges (r : Nat) : Id (List (Target Nat Nat × Option Nat)) := pure <|
    if r == 0 then [(.key 2, some 2)] else if r == 2 then [(.key 0, some 6)] else []
  let fresh : Fresh := {tokens := [6], links := [(1001, 6)]}
  let atEdge := Id.run <| checkFetch edges never never never id noSnapTokens allLive (viewOf views) before 0 (.key 2)
  let atHold := Id.run <| checkJoins edges never never never id noSnapTokens allLive (viewOf views) held
    (fresh? := some fresh)
  return (named atEdge, named atHold)

/--
`holdOtherChain`, `holdOwnEdgeKey2`'s state in the hold tier's search: key 1's work made key 0, the root join of key 0
counts, and key 0's continuation (5) joins key 2, whose creation's edge into key 1 waits for its own check, so key 1 to
key 0 is a step of that join's stack chain. D (6), key 1's ended continuation, has an edge into key 0, and G (1001), a
task of key 2, holds D, so D's edge counts from key 2 for the first time. Every step of `[0, 2, 1, 0]` counts without
G's link, though the root join's own chain has none of them: the edge's check names it, and the hold's check leaves
it. `[0, 2, 0]`'s step from key 2 to key 0 counts only through G's link, so the hold's check names that. Returns the
edge's check before the hold and the hold's check.
-/
def holdOtherChain : Option (List Nat) × Option (List Nat) := Id.run do
  let empty (_ : Nat) : Id (List (Target Nat Nat × Option Nat)) := pure []
  let t : ModelTable := (reserve (reserve emptyTable 1 false none).table 2 false none).table
  let t := (reserve t 0 false (some 0)).table
  let root := Id.run <| join empty never never never id noSnapTokens allLive noToken t 2 [0] none
  let joined := Id.run <| join empty never never never id noSnapTokens allLive noToken root.table 1 [2, 0, 1] (some 2)
    (scope? := some 5)
  let held := (hold joined.table 1001 1 [(6, 0)] []).table
  let views (dLive : Bool) := [(5, ({record := 2, live := true} : TokenView)), (6, {record := 0, live := dLive}),
    (1001, {record := 1, live := true})]
  let edges (r : Nat) : Id (List (Target Nat Nat × Option Nat)) := pure <|
    if r == 0 then [(.key 0, some 6)] else if r == 1 then [(.key 1, none)] else if r == 2 then [(.key 2, some 5)]
    else []
  let fresh : Fresh := {tokens := [6], links := [(1001, 6)], revived := [6]}
  let atEdge := Id.run <| checkFetch edges never never never id noSnapTokens allLive (viewOf (views false))
    joined.table 1 (.key 1)
  let atHold := Id.run <| checkJoins edges never never never id noSnapTokens allLive (viewOf (views true)) held
    (fresh? := some fresh)
  return (named atEdge, named atHold)

/--
`holdKeptBelow`: X (1003), a task of key 3, holds D (6), a task of key 1 with an edge into key 0, and key 3's record
finishes, so X's link to D is kept. The root join of key 0 counts, and key 0's continuation's edge into key 2 waits for
its own check. G' (1002), a task of key 2, holds X: through X's kept link, D's edge counts from key 2 for the first
time, so the hold's check runs, and `[0, 2, 0]`'s step from key 2 to key 0 counts only through G''s link: the hold's
check names it. Returns the edge's check before the hold and the hold's check.
-/
def holdKeptBelow : Option (List Nat) × Option (List Nat) := Id.run do
  let empty (_ : Nat) : Id (List (Target Nat Nat × Option Nat)) := pure []
  let t : ModelTable := (reserve (reserve emptyTable 0 false none).table 2 false none).table
  let t := (reserve (reserve t 1 false none).table 3 false none).table
  let joined := Id.run <| join empty never never never id noSnapTokens allLive noToken t 0 [0] none
  let kept := (finishRecord (hold joined.table 1003 3 [(6, 2)] []).table 3).table
  let held := (hold kept 1002 1 [(1003, 3)] []).table
  let views := [(2, ({record := 0, live := true} : TokenView)), (6, {record := 2, live := true}),
    (1002, {record := 1, live := true}), (1003, {record := 3, live := true})]
  let edges (r : Nat) : Id (List (Target Nat Nat × Option Nat)) := pure <|
    if r == 0 then [(.key 2, some 2)] else if r == 2 then [(.key 0, some 6)] else []
  let fresh : Fresh := {tokens := [1003], links := [(1002, 1003)]}
  let atEdge := Id.run <| checkFetch edges never never never id noSnapTokens allLive (viewOf views) kept 0 (.key 2)
  let atHold := Id.run <| checkJoins edges never never never id noSnapTokens allLive (viewOf views) held
    (fresh? := some fresh)
  return (named atEdge, named atHold)

/--
`heldCounter`: D (6), key 1's continuation, joins key 0, G (1001), a task of key 2, holds D, and D ends. G's hold keeps
D counting, so D's release suspends nothing, and with `finished` the end of key 1's work also ends its record's life,
whose suspend leaves D's join counted, since its task is live. Key 0's continuation's fetch of key 2 then reads the
counter above zero, checks, and names `[0, 2, 0]` through G's hold. Returns the counter that the fetch reads and its
check's cycle, none when it reads zero and so checks nothing.
-/
def heldCounter (finished : Bool) : Nat × Option (List Nat) := Id.run do
  let empty (_ : Nat) : Id (List (Target Nat Nat × Option Nat)) := pure []
  let t : ModelTable := (reserve (reserve emptyTable 0 false none).table 2 false none).table
  let t := (reserve t 1 false none).table
  let views := [(2, ({record := 0, live := true} : TokenView)), (6, {record := 2, live := true}),
    (1001, {record := 1, live := true})]
  -- The runtime's `joinLife` of a task's join: live while the task counts, here through G.
  let taskLife (_ : Nat) : Id JoinLife := pure (if (viewOf views 6).run.any (·.live) then .live else .dormant)
  -- The join's share is the raise before its check, less the debits that the check returns.
  let joined := Id.run <| join empty never never never id noSnapTokens taskLife noToken t 0 [0, 1] (some 2)
    (scope? := some 6) (outlivesOwner := true)
  let held := hold joined.table 1001 1 [(6, 2)] []
  let mut counter := 1 - joined.endedJoins + held.value.resumed
  let mut t := held.table
  if finished then
    let ended := finishRecord t 2
    let suspended := Id.run <| suspendDormant taskLife (keepEdges ended.table 2 [(6, .key 0)]) 2
    counter := counter - ended.endedJoins - suspended.endedJoins
    t := suspended.table
  if counter == 0 then return (counter, none)
  let jobEnded (r : Nat) : Id Bool := pure (r == 2)
  let edges (r : Nat) : Id (List (Target Nat Nat × Option Nat)) := pure <|
    if r == 0 then [(.key 2, some 2)] else if r == 2 && !finished then [(.key 0, some 6)] else []
  let found := Id.run <| checkFetch edges never jobEnded never id noSnapTokens taskLife (viewOf views) t 0 (.key 2)
  return (counter, named found)

/--
`holdDeadBelow`: record 0, still creating, has an edge into key 2. G (1001), a task of key 2, held D (8), key 3's
continuation, whose edge goes into key 5, and D and then G ended, so nothing holds D. Key 1's creation joins key 0, and
K (12), key 5's job's task, joins key 1. F (1004), a task of key 4, then holds G: G and D count again, so G's link
leads key 2's record to D's edge, and `[0, 2, 5, 1, 0]` closes. D's edge also counts newly from key 4, so the hold's
check runs. Returns the hold's check.
-/
def holdDeadBelow : Option (List Nat) := Id.run do
  let empty (_ : Nat) : Id (List (Target Nat Nat × Option Nat)) := pure []
  let t : ModelTable := (List.range 6).foldl (fun t k => (reserve t k false none).table) emptyTable
  let t := (hold t 1001 2 [(8, 3)] []).table
  let first := Id.run <| join empty never never never id noSnapTokens allLive noToken t 0 [0, 1] (some 1)
  let second := Id.run <| join empty never never never id noSnapTokens allLive noToken first.table 1 [1, 5] (some 5)
    (scope? := some 12) (outlivesOwner := true)
  let held := (hold second.table 1004 4 [(1001, 2)] []).table
  let views := [(8, ({record := 3, live := true} : TokenView)), (12, {record := 5, live := true}),
    (1001, {record := 2, live := true}), (1004, {record := 4, live := true})]
  let edges (r : Nat) : Id (List (Target Nat Nat × Option Nat)) := pure <|
    if r == 0 then [(.key 2, none)] else if r == 1 then [(.key 0, none)] else if r == 3 then [(.key 5, some 8)]
    else if r == 5 then [(.key 1, some 12)] else []
  -- `takeHolds`: G and D did not count before the hold, and neither has a join.
  let fresh : Fresh := {
    tokens := [1001, 1001, 8], links := [(1004, 1001)], revived := [1001, 8]}
  return (Id.run <| checkJoins edges never never never id noSnapTokens allLive (viewOf views) held
    (fresh? := some fresh)).value.map (·.name)

/--
`holdKeptHolder`: D (6), key 1's continuation, joins key 0, and G (1001), a task of key 2, holds D. G's task ends and
then its record's life, so G's link to D is kept by G's token. With `dRuns` D still runs; without it D ended before G,
so F's hold revives D's join. Key 0's continuation has an edge into key 3, and F (1003), a task of key 3, holds G: D's
join counts from key 3 through G's kept link, so key 3 is a closer, and `[0, 3, 1, 0]` steps from key 3 to key 1.
Returns the hold's check.
-/
def holdKeptHolder (dRuns : Bool) : Option (List Nat) := Id.run do
  let empty (_ : Nat) : Id (List (Target Nat Nat × Option Nat)) := pure []
  let t : ModelTable := (reserve (reserve emptyTable 0 false none).table 2 false none).table
  let t := (reserve (reserve t 1 false none).table 3 false none).table
  let joined := Id.run <| join empty never never never id noSnapTokens allLive noToken t 0 [0, 1] (some 2)
    (scope? := some 6) (outlivesOwner := true)
  let kept := (finishRecord (hold joined.table 1001 1 [(6, 2)] []).table 1).table
  let revived := if dRuns then [] else [0]
  let held := (hold kept 1003 3 [(1001, 1)] revived).table
  let views := [(2, ({record := 0, live := true} : TokenView)), (6, {record := 2, live := true}),
    (1001, {record := 1, live := true}), (1003, {record := 3, live := true})]
  let edges (r : Nat) : Id (List (Target Nat Nat × Option Nat)) := pure <|
    if r == 0 then [(.key 3, some 2)] else if r == 2 then [(.key 0, some 6)] else []
  -- `takeHolds`: G reaches D's join, so it is marked, and an ended D is revived with it and its join passed.
  let dead := if dRuns then [] else [6]
  let fresh : Fresh := {
    tokens := [1001, 1001] ++ dead, joins := revived,
    links := [(1003, 1001)], revived := [1001] ++ dead}
  return (Id.run <| checkJoins edges never never never id noSnapTokens allLive (viewOf views) held
    (fresh? := some fresh)).value.map (·.name)

/--
`fetchSplice`, F2's constructed table: r1's creation joins r0 with the stack `[0, 1]`, and r0's edge into key 2, r2's
into key 1 and r3's into key 2 all count, a state that only an earlier miss reaches. r2's fetch of key 3 then checks its
edge: the walk from r0 to r2 and the walk from key 3 meet at r2, so the cycle from that edge, `[2, 3, 2]`, keeps no join
step, and the check names the live join cycle `[0, 2, 1, 0]` from the join's step. Returns the fetch's check.
-/
def fetchSplice : Option (List Nat) := Id.run do
  let empty (_ : Nat) : Id (List (Target Nat Nat × Option Nat)) := pure []
  let joined := Id.run <| join empty never never never id noSnapTokens allLive noToken (fourRecords : ModelTable)
    0 [0, 1] (some 1)
  let edges (r : Nat) : Id (List (Target Nat Nat × Option Nat)) := pure <|
    if r == 0 then [(.key 2, none)] else if r == 2 then [(.key 1, none), (.key 3, none)]
    else if r == 3 then [(.key 2, none)] else []
  return named (Id.run <| checkFetch edges never never never id noSnapTokens allLive noToken joined.table 2 (.key 3))

/--
The naming rule's two evidence cases, on keys a, b, c and d (0 to 3): d's creation joins c with the stack `[c, d]`, c has
edges into d and a, and F (60), a task of key 4, which no walk reaches, holds and revives B (50), a task of a, whose edge
into b counts only since.
With `bToD`, b's edge goes into d, and the walk from B's edge closes there: the cycle from that edge, `[c, a, b, d, c]`,
keeps the join's step, so the hold names it, of the first kind. Without it, b's edge goes into c, and the walk returns to
c before it closes at d: the cycle from B's edge, `[a, b, c, a]`, keeps no join step, and the hold names `[c, d, c]`
from the join's step, of the second kind. Returns the hold's check.
-/
def holdNaming (bToD : Bool) : Option (List Nat) := Id.run do
  let (a, b, c, d, e) := (0, 1, 2, 3, 4)
  let empty (_ : Nat) : Id (List (Target Nat Nat × Option Nat)) := pure []
  let t : ModelTable := (reserve fourRecords e false none).table
  let joined := Id.run <| join empty never never never id noSnapTokens allLive noToken t c [c, d] (some d)
  let held := (hold joined.table 60 e [(50, a)] []).table
  let views := [(50, ({record := a, live := true} : TokenView)), (60, {record := e, live := true})]
  let edges (r : Nat) : Id (List (Target Nat Nat × Option Nat)) := pure <|
    if r == c then [(.key d, none), (.key a, none)] else if r == a then [(.key b, some 50)]
    else if r == b then [(.key (if bToD then d else c), none)] else []
  let fresh : Fresh := {tokens := [50], links := [(60, 50)], revived := [50]}
  return (Id.run <| checkJoins edges never never never id noSnapTokens allLive (viewOf views) held
    (fresh? := some fresh)).value.map (·.name)

def checkNaming : IO Unit := do
  let atFetch := fetchSplice
  unless atFetch == some [0, 2, 1, 0] do
    throw <| IO.userError s!"fetchSplice: the fetch's walks meet at r2, so it names the join's cycle [0, 2, 1, 0], not the joinless [2, 3, 2]: {atFetch}"
  let first := holdNaming true
  unless first == some [2, 0, 1, 3, 2] do
    throw <| IO.userError s!"holdNaming bToD: the cycle from B's edge keeps the join's step, so the hold names [2, 0, 1, 3, 2]: {first}"
  let second := holdNaming false
  unless second == some [2, 3, 2] do
    throw <| IO.userError s!"holdNaming: the cycle from B's edge keeps no join step, so the hold names [2, 3, 2] from the join's: {second}"
  IO.println "API checks: a check names the cycle from what it checked when that keeps a join's step, else a join's cycle, passed"

/--
`oracleSettledFromTrace`, a trace given to the oracle alone: record 0 (key 0) runs its job and its continuation, whose
edge into key 1 the continuation's request recorded and still checks (`pc` at `check`), while the mirrored `EdgeRow`
reads mark 0. The detached continuation's edge into key 1 then starts to count at record 0's node, a (d) step whose
(record node, target) pair counted before only through that pending edge. Returns whether the oracle keeps the step as
an element with the request at `pc`.
-/
def oracleSettledFromTrace (pc : PC) : Bool :=
  let record : RecordRow := {key := 0, stack := 0, request := 0, stage := .success, hasJob := true, cont := .busy}
  let pending : TrailEdge := {source := 0, kind := 2, key := 1, target := 1, pos := 0, life := 0}
  let revived : TrailEdge := {source := 0, kind := 3, key := 1, target := 1, pos := 0, life := 0}
  let before : State := {
    records := #[{record with dcont := .ended}, {key := 1, stack := 0, request := 0}]
    requests := #[{key := 1, owner := 1, kind := 2, target := 1, pc}]
    edges := #[{source := 0, key := 1, target := 1, kind := 2, present := true, mark := 0}]
    trail := #[pending, revived], store := #[0, 1]}
  let after := {before with records := before.records.set! 0 {record with dcont := .busy}}
  (oracleHold before after).made (.edge (.record 0) revived)

def checkOracleSettled : IO Unit := do
  unless oracleSettledFromTrace .check do
    throw <| IO.userError "oracleSettledFromTrace: an edge whose request has not passed its verdict, though its mirrored mark reads 0, made the revived edge's step no element"
  if oracleSettledFromTrace .done then
    throw <| IO.userError "oracleSettledFromTrace: an edge whose request passed its verdict left the revived edge's step an element"
  IO.println "API checks: the oracle tells a settled edge from its trace, not from the mirrored mark, passed"

def checkHoldWalks : IO Unit := do
  let (atHold, atFetch) := holdWalks false
  unless atHold == some [1, 0, 2, 1] && atFetch == some [1, 0, 2, 1] do
    throw <| IO.userError s!"holdWalks: the walk through g's link to the join shares records 0 and 2, so erasure from the link keeps no join step and the hold's check names the join's cycle [1, 0, 2, 1], as d's fetch does: hold {atHold}, fetch {atFetch}"
  let (atHold, _) := holdWalks true
  unless atHold == some [1, 2, 1] do
    throw <| IO.userError s!"holdWalks disjoint: the hold's check names [1, 2, 1]: {atHold}"
  let (atHold, atFetch) := holdCloser true
  unless atHold == some [1, 0, 3, 1] && atFetch == some [1, 0, 3, 1] do
    throw <| IO.userError s!"holdCloser: a closer on the walk to the link leaves the link's step off every cycle that erasure gives, so the hold's check names the join's cycle [1, 0, 3, 1], as record 1's fetch does: hold {atHold}, fetch {atFetch}"
  let (atCloser, _) := holdCloser false
  unless atCloser == some [1, 2, 0, 3, 1] do
    throw <| IO.userError s!"holdCloser: a closer off the walk to the link closes the simple cycle [1, 2, 0, 3, 1] through it: {atCloser}"
  let (atEdge, atHold) := holdNamedSteps false true
  unless atEdge == some [0, 2, 1, 0] && atHold == some [0, 2, 1, 0] do
    throw <| IO.userError s!"holdNamedSteps keyEdge: G's link counts only since the hold and lies on [0, 2, 1, 0], so the hold's check names it, though key 2's edge into key 1 counts without the hold: edge {atEdge}, hold {atHold}"
  let (atEdge, atHold) := holdNamedSteps true true
  unless atEdge == some [0, 2, 1, 0] && atHold == some [0, 2, 1, 0] do
    throw <| IO.userError s!"holdNamedSteps stack: every key pair of [0, 2, 1, 0] counts without the hold, but G's link is a step that the hold made count, so the hold's check names it: edge {atEdge}, hold {atHold}"
  let (atEdge, atHold) := holdNamedSteps false false
  unless atEdge.isNone && atHold == some [0, 2, 1, 0] do
    throw <| IO.userError s!"holdNamedSteps: key 2 leads to key 1 only through the hold, so the hold's check names [0, 2, 1, 0]: edge {atEdge}, hold {atHold}"
  let (atEdge, atHold) := holdDeepChain true
  unless atEdge == some [0, 3, 2, 1, 0] && atHold == some [0, 3, 1, 0] do
    throw <| IO.userError s!"holdDeepChain: D's edge counts from key 3 for the first time and the step 3 -> 1 counts only through the hold, so the hold's check names [0, 3, 1, 0]: edge {atEdge}, hold {atHold}"
  let (atEdge, atHold) := holdDeepChain false
  unless atEdge == some [0, 3, 2, 1, 0] && atHold.isNone do
    throw <| IO.userError s!"holdDeepChain without D's edge: the hold makes nothing count from a new key, so its check names nothing: edge {atEdge}, hold {atHold}"
  IO.println "API checks: a hold's check whose walks share a record names the join's cycle passed"
  IO.println s!"API checks: a hold's check closes at a closer off its walk to the link with that cycle passed: {atCloser}"
  IO.println "API checks: a hold's check names a cycle through a step that the hold made count, whatever its key pairs passed"
  let (atEdge, atHold) := holdShortcut
  unless atEdge == some [0, 2, 3, 1, 0] && atHold.isNone do
    throw <| IO.userError s!"holdShortcut: a hold that makes nothing count from a new key runs no check, though its link shortens a chain of holds: edge {atEdge}, hold {atHold}"
  IO.println "API checks: a hold that makes nothing count from a new key names no cycle passed"
  let (atEdge, atHold) := holdOtherChain
  unless atEdge.any ([[0, 2, 1, 0], [2, 1, 0, 2], [1, 0, 2, 1]].contains ·) && atHold == some [0, 2, 0] do
    throw <| IO.userError s!"holdOtherChain: every step of [0, 2, 1, 0] counts without the hold, one only through another join's chain, so the hold's check names [0, 2, 0]: edge {atEdge}, hold {atHold}"
  IO.println s!"API checks: a hold's check leaves a step of any join's chain that counts without it passed: {atEdge}"
  let (atEdge, atHold) := holdKeptBelow
  unless atEdge.isNone && atHold == some [0, 2, 0] do
    throw <| IO.userError s!"holdKeptBelow: through a kept link below the held task, D's edge counts from key 2 for the first time, so the hold's check names [0, 2, 0]: edge {atEdge}, hold {atHold}"
  IO.println "API checks: a hold whose kept links below make an edge count from a new key names its cycle passed"
  for finished in [false, true] do
    let (counter, atFetch) := heldCounter finished
    unless counter == 1 && atFetch == some [0, 2, 0] do
      throw <| IO.userError s!"heldCounter finished={finished}: G's hold keeps D's join counting after D ends, so the counter keeps its share and key 0's fetch of key 2 checks and names [0, 2, 0]: counter {counter}, fetch {atFetch}"
  IO.println "API checks: a join held after its task ends keeps its counter share, and a fetch names its cycle passed"
  let atHold := holdDeadBelow
  unless atHold == some [0, 2, 5, 1, 0] do
    throw <| IO.userError s!"holdDeadBelow: F's hold makes G's link count again, which leads key 2 to D's edge into key 5, so the hold's check names [0, 2, 5, 1, 0]: hold {atHold}"
  for dRuns in [false, true] do
    let atHold := holdKeptHolder dRuns
    unless atHold == some [0, 3, 1, 0] do
      throw <| IO.userError s!"holdKeptHolder dRuns={dRuns}: through G's kept link key 3 is a closer of D's join, so F's hold is refused naming [0, 3, 1, 0]: hold {atHold}"
  IO.println "API checks: a hold that makes a holder count again is refused through its link, kept or not, passed"

/-- A hold sequence's two instances after the same steps: the pure table and the runtime cells. -/
structure Both where
  name : String
  table : ModelTable
  cells : CellTable Nat Nat Unit
  steps : Nat := 0
  writes : Array Nat := Array.replicate setters.size 0

abbrev Replay := StateT Both IO

/--
Runs one transition through both instances and compares their outcomes and tables, and each
instance's outcome with `expected?`.
-/
def Replay.step (name : String) (encode : α → List Nat)
    (step : ∀ {n : Type → Type} [Monad n] [TableStore Nat Nat n], n (Outcome α))
    (expected? : Option (Outcome α) := none) : Replay Unit := do
  let b ← get
  let (o, after) := Id.run ((@step (StateT ModelTable Id) _ _).run b.table)
  let ((got, writes), cells) ← (((@step Counted _ _).run b.writes).run false).run b.cells
  let outcome := encodeOutcome encode o
  let runtimeOutcome := encodeOutcome encode got
  if let some expected := expected?.map (encodeOutcome encode) then
    unless outcome == expected && runtimeOutcome == expected do
      throw <| IO.userError s!"hold sequence {b.name}: step {b.steps + 1} {name}: expected outcome {expected}, pure instance {outcome}, runtime instance {runtimeOutcome}"
  if let some message := divergence outcome after runtimeOutcome (← cells.toTable) then
    throw <| IO.userError s!"hold sequence {b.name}: step {b.steps + 1} {name}: {message}"
  set {b with table := after, cells, steps := b.steps + 1, writes}

/--
Runs `seq` on fresh cells from the current table, then goes on from where it started, whose cells
the branch never touched.
-/
def Replay.branch (seq : Replay Unit) : Replay Unit := do
  let b ← get
  set {b with cells := ← runtimeCells b.table}
  seq
  let after ← get
  set {b with steps := after.steps, writes := after.writes}

def Replay.reserve (key : Nat) : Replay Unit :=
  Replay.step s!"reserve {key}" encodeReserve (reserveM key false none)

def Replay.fourRecords : Replay Unit := do
  for key in [0:4] do Replay.reserve key

def Replay.join (R : IdReaders) (target : Nat) (stack : List Nat) (owner? : Option Nat)
    (scope? : Option Nat := none) (outlivesOwner : Bool := false)
    (expected? : Option (Outcome (Except (Verdict Nat Nat) JoinId)) := none) : Replay Unit :=
  Replay.step s!"join {target} {stack}" encodeJoin (R.join target stack owner? scope? outlivesOwner)
    expected?

/-- A fetch check, and with `expected?` the name that both instances' verdicts must give, after `Replay.step`. -/
def Replay.checkFetch (R : IdReaders) (source : Nat) (target : Target Nat Nat)
    (expected? : Option (Option (List Nat)) := none) : Replay Unit := do
  let b ← get
  Replay.step s!"checkFetch {source}" encodeCycle (R.checkFetch source target)
  if let some expected := expected? then
    let got := (Id.run ((R.checkFetch (n := StateT ModelTable Id) source target).run' b.table)).value.map (·.name)
    unless got == expected do
      throw <| IO.userError s!"hold sequence {b.name}: step {b.steps + 1} checkFetch {source}: expected {expected}, got {got}"

def Replay.checkJoins (R : IdReaders) : Replay Unit :=
  Replay.step "checkJoins" encodeCycle R.checkJoins

def Replay.finishRecord (r : Nat) : Replay Unit :=
  Replay.step s!"finishRecord {r}" encodeUnit (finishRecordM r)

def Replay.endJoin (id : Nat) : Replay Unit :=
  Replay.step s!"endJoin {id}" encodeUnit (endJoinM id)

def Replay.revive (r : Nat) : Replay Unit :=
  Replay.step s!"revive {r}" encodeUnit (tableOnly (reviveM r))

def Replay.keepEdges (r : Nat) (edges : List (Nat × Target Nat Nat)) : Replay Unit :=
  Replay.step s!"keepEdges {r}" encodeUnit (tableOnly (keepEdgesM r edges))

def Replay.hold (holder holderRecord : Nat) (held : List (Nat × Nat)) (revived : List Nat := []) :
    Replay Unit :=
  Replay.step s!"hold {holder} {holderRecord} {held}" encodeHold (holdM holder holderRecord held revived)

def Replay.unlink (holder : Nat) (held : List Nat) : Replay Unit :=
  Replay.step s!"unlink {holder} {held}" encodeUnit (tableOnly (unlinkM holder held))

def Replay.complete (key r : Nat) (job : List Nat) : Replay Unit :=
  Replay.step s!"complete {key} {r} {job}" encodeUnit (tableOnly (completeM key r job))

def Replay.suspendDormant (joinLife : Nat → Id JoinLife) (r : Nat) : Replay Unit :=
  Replay.step s!"suspendDormant {r}" encodeUnit (suspendDormantM (viaId joinLife) r)

def Replay.resumeJoins (ids : List Nat) : Replay Unit :=
  Replay.step s!"resumeJoins {ids}" (fun resumed => [resumed]) (resumeJoinsM ids)

/-- `checkAPI`'s transitions: kept edges, revival, owner-ended, dormant and resumed joins, a reviving hold. -/
def replayAPI : Replay Unit := do
  for key in [0:3] do Replay.reserve key
  let edges : IdReaders := {edges := fun r => pure (if r == 1 then [(.key 0, none)] else [])}
  Replay.branch <| Replay.keepEdges 1 [(4, .key 0), (4, .snapshot 9)]
  Replay.branch do
    Replay.join {} 1 [1, 0] (some 0)
    Replay.branch <| Replay.checkFetch edges 1 (.key 0)
    Replay.finishRecord 0
    Replay.branch <| Replay.finishRecord 0
    Replay.branch <| Replay.endJoin 0
    Replay.revive 0
    Replay.join {} 1 [1, 0] (some 0)
    Replay.finishRecord 0
  Replay.branch do
    Replay.join {} 1 [1, 0] (some 0) (outlivesOwner := true)
    Replay.finishRecord 0
    Replay.branch <| Replay.checkFetch edges 1 (.key 0)
    Replay.branch <| Replay.checkFetch {edges with joinLife := fun _ => pure .fallback} 1 (.key 0)
    Replay.suspendDormant (fun _ => pure .dormant) 0
    Replay.branch do
      Replay.resumeJoins [0, 0]
      Replay.resumeJoins [0]
    Replay.hold 5 2 [(9, 2)] [0]
  Replay.join {} 1 [1, 0] (some 0)
  Replay.join {} 2 [2, 1] (some 1)
  Replay.finishRecord 0
  Replay.finishRecord 0
  Replay.checkFetch {edges := fun r => pure (if r == 2 then [(.key 1, none)] else [])} 2 (.key 1)

/-- `checkHolds`'s transitions: holds, a release, a created job's token and a holder key's join. -/
def replayHolds : Replay Unit := do
  Replay.fourRecords
  let edges : Nat → Id (List (Target Nat Nat × Option Nat)) := fun r =>
    pure (if r == 0 then [(.key 1, none)] else [])
  let jobEdges : Nat → Id (List (Target Nat Nat × Option Nat)) := fun r =>
    pure (if r == 0 then [(.key 1, none)] else if r == 3 then [(.key 2, some 7)] else [])
  let views := [(20, ({record := 1, live := true} : TokenView)), (7, {record := 3, live := true})]
  let deadHolder := [(20, ({record := 1, live := false} : TokenView)), (7, {record := 3, live := true})]
  Replay.branch do
    Replay.join {} 0 [0, 2] (some 2)
    Replay.branch do
      Replay.complete 1 1 [7]
      Replay.branch <| Replay.checkJoins {edges := jobEdges, token := viewOf [(7, {record := 3, live := true})]}
      Replay.checkJoins {edges := jobEdges, token := viewOf [(7, {record := 3, live := false})]}
    Replay.finishRecord 3
    Replay.keepEdges 3 [(7, .key 2)]
    Replay.branch <| Replay.hold 20 3 [(7, 3)]
    Replay.branch <| Replay.checkJoins {edges, token := viewOf views}
    Replay.hold 20 1 [(7, 3)]
    Replay.branch <| Replay.checkJoins {edges, token := viewOf views}
    Replay.branch <| Replay.checkJoins {edges, token := viewOf deadHolder}
    Replay.unlink 20 [7]
    Replay.checkJoins {edges, token := viewOf views}
  let chain := [(30, ({record := 0, live := true} : TokenView)), (21, {record := 1, live := true})]
  Replay.join {} 0 [0] none (scope? := some 30)
  Replay.branch <| Replay.checkJoins {edges, token := viewOf chain}
  Replay.hold 21 1 [(30, 0)]
  Replay.branch <| Replay.checkJoins {edges, token := viewOf chain}
  Replay.finishRecord 1
  Replay.checkJoins {edges, token := viewOf chain}

/-- `checkKeptLinks`'s transitions: holds of a finished record's tokens, their release and a late hold. -/
def replayKeptLinks : Replay Unit := do
  Replay.fourRecords
  let views := [(40, ({record := 2, live := true} : TokenView)), (32, {record := 1, live := true}),
    (31, {record := 1, live := true}), (30, {record := 1, live := true})]
  Replay.branch do
    Replay.hold 31 1 [(30, 1)]
    Replay.branch do
      Replay.hold 32 1 [(31, 1)]
      Replay.hold 40 2 [(32, 1)]
      Replay.finishRecord 1
      Replay.keepEdges 1 [(30, .key 0)]
      Replay.join {token := viewOf views} 2 [2, 0] (some 0)
    Replay.finishRecord 1
    Replay.unlink 31 [30]
  Replay.finishRecord 1
  Replay.hold 31 1 [(30, 1)]

/-- `handedOnAcrossKeys`'s transitions, with `K` unfinished and then finished. -/
def replayHeldKeys (chain : Bool) : Replay Unit := do
  Replay.fourRecords
  Replay.join {} 0 [0, 1] (some 1) (scope? := some 30) (outlivesOwner := true)
  Replay.hold 31 1 [(30, 1)]
  if chain then Replay.hold 32 1 [(31, 1)]
  Replay.hold 40 2 [(if chain then 32 else 31, 1)]
  let views := [(30, ({record := 1, live := true} : TokenView)), (31, {record := 1, live := true}),
    (32, {record := 1, live := true}), (40, {record := 2, live := true})]
  let R : IdReaders := {edges := fun r => pure (if r == 0 then [(.key 2, none)] else []), token := viewOf views}
  Replay.branch <| Replay.checkFetch R 0 (.key 2)
  Replay.finishRecord 1
  Replay.checkFetch R 0 (.key 2)

/-- `checkHeldOwnKey`'s transitions for one held record. -/
def replayHeldOwnKey (heldRecord : Nat) : Replay Unit := do
  Replay.fourRecords
  Replay.join {} 1 [1, 2] (some 2) (scope? := some (if heldRecord == 2 then 31 else 30)) (outlivesOwner := true)
  Replay.hold 20 0 [(31, heldRecord)]
  let views := [(20, ({record := 0, live := true, inner := [31]} : TokenView)),
    (30, {record := 2, live := true}), (31, {record := heldRecord, live := true})]
  let edges : Nat → Id (List (Target Nat Nat × Option Nat)) := fun r => pure <|
    if r == 1 then [(.key 0, none)] else if r == heldRecord then [(.key 1, some 31)]
    else if r == 2 then [(.key 1, some 30)] else []
  Replay.checkFetch {edges, token := viewOf views} 1 (.key 0)

/-- `checkSnapshotLinks`'s transitions, with its snapshot `⟨51, [5]⟩` as the number 51. -/
def replaySnapshotLinks : Replay Unit := do
  Replay.fourRecords
  let snapTokens : Nat → List Nat := fun snapshot => if snapshot == 51 then [5] else []
  Replay.join {snapTokens} 0 [0, 3] (some 3)
  let views := [(5, ({record := 1, live := true} : TokenView)), (6, {record := 1, live := true}),
    (8, {record := 2, live := true}), (9, {record := 2, live := true})]
  let R : IdReaders := {snapTokens, token := viewOf views, edges := fun r => pure <|
    if r == 0 then [(.snapshot 51, none)] else if r == 2 then [(.key 3, some 8), (.key 3, some 9)] else []}
  Replay.branch do
    Replay.hold 5 1 [(8, 2)]
    Replay.checkFetch R 0 (.snapshot 51)
  Replay.hold 6 1 [(9, 2)]
  Replay.checkFetch R 0 (.snapshot 51)

/--
Two counted joins of `A` whose cycles one fetch closes differently. `B`'s creation fetched `C`; `B`'s
task `10` and `C`'s task `20` each fetched and joined `A`, `B`'s first when `bFirst`; then `A`'s
creation fetches `B`. `B`'s join closes `[A, B, A]` and `C`'s closes `[A, B, C, A]`, since `B → A` is
not `C`'s join's own edge. The fetch check names the older join's cycle.
-/
def replayOldestJoin (bFirst : Bool) : Replay Unit := do
  let (a, b, c, bTask, cTask) := (0, 1, 2, 10, 20)
  let token := viewOf [(bTask, ({record := b, live := true} : TokenView)),
    (cTask, {record := c, live := true})]
  let edges (joined : List Nat) (closing : Bool) : Nat → Id (List (Target Nat Nat × Option Nat)) :=
    fun r => pure <|
      if r == a then (if closing then [(.key b, none)] else [])
      else if r == b then
        (if joined.contains b then [(.key a, some bTask), (.key c, none)] else [(.key c, none)])
      else if r == c && joined.contains c then [(.key a, some cTask)] else []
  let readers (joined : List Nat) (closing : Bool) : IdReaders := {token, edges := edges joined closing}
  for key in [a, b, c] do Replay.reserve key
  Replay.complete c c []
  Replay.checkFetch (readers [] false) b (.key c) (expected? := some none)
  Replay.complete b b []
  let joinA (owner task id : Nat) (joined : List Nat) : Replay Unit :=
    Replay.join (readers joined false) a [a, owner] (some owner) (scope? := some task)
      (expected? := some {value := .ok id})
  if bFirst then
    joinA b bTask 0 [b]
    joinA c cTask 1 [b, c]
  else
    joinA c cTask 0 [c]
    joinA b bTask 1 [b, c]
  let older := if bFirst then [a, b, a] else [a, b, c, a]
  Replay.checkFetch (readers [b, c] true) a (.key b) (expected? := some (some older))

def replay (name : String) (seq : Replay Unit) : IO Both := do
  let table : ModelTable := emptyTable
  let (_, b) ← seq.run {name, table, cells := ← runtimeCells table}
  return b

def checkOldestJoin : IO Unit := do
  for bFirst in [true, false] do
    discard <| replay s!"checkOldestJoin bFirst={bFirst}" (replayOldestJoin bFirst)
  IO.println "API checks: a fetch that closes two joins' cycles names the older join's cycle passed"

/--
Only the hold family's few systems hold tasks, so the API checks' hold sequences run through both
instances here; returns their writes per setter.
-/
def checkHoldSequences : IO (Array Nat) := do
  let empty : CellTable Nat Nat Unit ← CellTable.empty
  if let some message := divergence [] {} [] (← empty.toTable) then
    throw <| IO.userError s!"CellTable.empty does not read out as the empty table: {message}"
  let runs ← [("checkAPI", replayAPI), ("checkHolds", replayHolds), ("checkKeptLinks", replayKeptLinks),
    ("handedOnAcrossKeys", replayHeldKeys false), ("handedOnAcrossKeys chain", replayHeldKeys true),
    ("checkHeldOwnKey 2", replayHeldOwnKey 2), ("checkHeldOwnKey 3", replayHeldOwnKey 3),
    ("checkSnapshotLinks", replaySnapshotLinks)].mapM fun (name, seq) => replay name seq
  IO.println s!"differential: {runs.length} hold sequences, {runs.foldl (· + ·.steps) 0} steps: both instances agree"
  return runs.foldl (fun writes b => addWrites writes b.writes) (Array.replicate setters.size 0)

/--
The states share a hash (no fingerprint is set). Among them are numbers on each side of the nibble code's
escape, one of more than 64 bits, a value that moves from the end of one array to the start of the next, and
the gate's and the hold family's fields. The memo's 16-byte chunks make keys start new chunks, and long keys
outgrow one; the path counts cross the 56-bit words in which the memo writes them.
-/
def checkMemoEquality : IO Unit := do
  let states : Array State := #[{counter := 0}, {counter := 1}, {counter := 14}, {counter := 15}, {counter := 128},
    {counter := 2 ^ 70}, {lock := 1}, {store := #[1], tableData := #[]}, {store := #[], tableData := #[1]},
    {closed := true, admitted := 2},
    {records := #[{key := 1, stack := 0, request := 0, fast := 3, pending := true, lives := 16, parentLife := 2}]},
    {queue := #[.finish 1 [(4, 0)], .hold 1001 2 [(4, 1), (5, 0)] true], holdRows := #[(0, 1), (3, 0)],
     cells := #[{
       key := 1, inputs := [0], inner := [2], phase := 8, hold := 2, holders := [3, 0], share := true, life := 3,
       holdLife := 2}]},
    {cells := #[{key := 1, mark := true, published := true}]}]
  for a in states do
    unless a.memoKey.decode == some a.keyFields do
      throw <| IO.userError s!"memo key does not decode to the compared fields of {reprStr a}"
    for b in states do
      unless (a == b) == (a.memoKey == b.memoKey) do
        throw <| IO.userError s!"memo keys disagree with BEq State on {reprStr a} and {reprStr b}"
  let counts : Array Nat := #[0, 1, 127, 128, 2 ^ 56 - 1, 2 ^ 56, 2 ^ 63, 2 ^ 112 + 3, 3 ^ 150, 2 ^ 64, 7, 2 ^ 200, 9]
  let mut memo : Memo := {chunkBytes := 16}
  for i in [0:states.size] do memo := memo.insert states[i]!.memoKey counts[i]!
  unless memo.size == states.size &&
      (List.range states.size).all (fun i => memo.find? states[i]!.memoKey == some counts[i]!) do
    throw <| IO.userError "memoization merged unequal states with the same hash"
  memo := memo.insert states[0]!.memoKey 5
  unless memo.size == states.size && memo.find? states[0]!.memoKey == some 5 do
    throw <| IO.userError "a key inserted again did not take its new path count"

/-- `/proc` pads `VmHWM` to eight digits after a tab, so a peak of 10^7 KiB or more has no space before it. -/
def checkPeakKiB : IO Unit := do
  unless procPeakKiB "VmHWM:\t 9977444 kB\n" == 9977444 && procPeakKiB "VmHWM:\t12345678 kB\n" == 12345678 do
    throw <| IO.userError "peak memory parsing lost a value of /proc/self/status"

def checkAPI : IO Unit := do
  unless ({} : ModelTable).nextRecord == 1 do throw <| IO.userError "record ids must start at 1"
  let t : ModelTable := (reserve (reserve (reserve emptyTable 0 false none).table 1 false none).table 2 false none).table
  unless encodeTable (decodeTable (encodeTable t)) == encodeTable t do
    throw <| IO.userError "reservation-table codec lost state"
  let kept := keepEdges t 1 [(4, .key 0), (4, .snapshot 9)]
  unless encodeTable (decodeTable (encodeTable kept)) == encodeTable kept do
    throw <| IO.userError "reservation-table codec lost kept edges"
  let empty (_ : Nat) : Id (List (Target Nat Nat × Option Nat)) := pure []
  let made := Id.run <| join empty never never never id noSnapTokens allLive noToken t 1 [1, 0] (some 0)
  let .ok jid := made.value | throw <| IO.userError "acyclic API join was rejected"
  let edges (r : Nat) : Id (List (Target Nat Nat × Option Nat)) := pure (if r == 1 then [(.key 0, none)] else [])
  let cycle := Id.run <| checkFetch edges never never never id noSnapTokens allLive noToken made.table 1 (.key 0)
  unless named cycle == some [1, 0, 1] do throw <| IO.userError "API cycle keys have the wrong whole-cycle order"
  let ended := finishRecord made.table 0
  unless ended.endedJoins == 1 && ended.finished == [0] && (finishRecord ended.table 0).endedJoins == 0 &&
      (finishRecord ended.table 0).finished.isEmpty && (endJoin ended.table jid).endedJoins == 0 do
    throw <| IO.userError "a finish debited or reported the same life twice"
  let nextLife := revive ended.table 0
  let made := Id.run <| join empty never never never id noSnapTokens allLive noToken nextLife 1 [1, 0] (some 0)
  unless (finishRecord made.table 0).endedJoins == 1 do throw <| IO.userError "a revived record did not finish again"
  let outliving := Id.run <| join empty never never never id noSnapTokens allLive noToken
    t 1 [1, 0] (some 0) (outlivesOwner := true)
  let ownerGone := (finishRecord outliving.table 0).table
  let quiet := Id.run <| checkFetch edges never never never id noSnapTokens allLive noToken ownerGone 1 (.key 0)
  unless quiet.value.isNone do throw <| IO.userError "an owner key with no live work closed a cycle"
  let fallback := Id.run <| checkFetch edges never never never id noSnapTokens (fun _ => pure .fallback) noToken
    ownerGone 1 (.key 0)
  unless named fallback == some [1, 0, 1] do throw <| IO.userError "a fallback did not keep its owner key"
  let dormant := Id.run <| suspendDormant (fun _ => pure .dormant) ownerGone 0
  let resumed := resumeJoins dormant.table [0, 0]
  unless dormant.endedJoins == 1 && resumed.value == 1 && (resumeJoins resumed.table [0]).value == 0 do
    throw <| IO.userError "a dormant owner-ended join did not leave and re-enter the counter exactly once"
  let revival := hold dormant.table 5 2 [(9, 2)] [0]
  unless revival.value == ({resumed := 1} : HoldResult) do
    throw <| IO.userError "a reviving hold did not resume its join"
  let first := Id.run <| join empty never never never id noSnapTokens allLive noToken t 1 [1, 0] (some 0)
  let second := Id.run <| join empty never never never id noSnapTokens allLive noToken first.table 2 [2, 1] (some 1)
  let f1 := finishRecord second.table 0
  let f2 := finishRecord f1.table 0
  let liveCount := 2 - f1.endedJoins - f2.endedJoins
  let closing (r : Nat) : Id (List (Target Nat Nat × Option Nat)) := pure (if r == 2 then [(.key 1, none)] else [])
  let checked := Id.run <| checkFetch closing never never never id noSnapTokens allLive noToken f2.table 2 (.key 1)
  unless f2.endedJoins == 0 && liveCount == 1 && named checked == some [2, 1, 2] do
    throw <| IO.userError "a duplicate finish debited a live join's counter share"
  IO.println "API idempotence/counter-debit check passed"
  IO.println "API checks: whole-cycle keys, owner-key lifetime, dormant joins and idempotent finishes passed"

def positive (name : String) (fallback : Nat) : IO Nat := do
  match ← IO.getEnv name with
  | none => return fallback
  | some value =>
    match value.toNat? with
    | some n => if n > 0 then return n else throw <| IO.userError s!"{name} must be positive"
    | none => throw <| IO.userError s!"{name} must be a positive integer"

def taskCount : IO (Nat × String) := do
  if (← IO.getEnv "STORE_ONCE_MODEL_TASKS").isSome then
    return (← positive "STORE_ONCE_MODEL_TASKS" 1, "STORE_ONCE_MODEL_TASKS")
  try
    let fields := (← IO.FS.readFile "/sys/fs/cgroup/cpu.max").trimAscii.toString.splitOn " "
    if let some quota := fields[0]?.bind String.toNat? then
      if let some period := fields[1]?.bind (fun s => s.trimAscii.toString.toNat?) then
        return (max 1 ((quota + period - 1) / period), "cgroup-v2 cpu.max")
  catch _ => pure ()
  try
    let quota := (← IO.FS.readFile "/sys/fs/cgroup/cpu/cpu.cfs_quota_us").trimAscii.toString.toNat?
    let period := (← IO.FS.readFile "/sys/fs/cgroup/cpu/cpu.cfs_period_us").trimAscii.toString.toNat?
    if let some q := quota then
      if let some p := period then return (max 1 ((q + p - 1) / p), "cgroup-v1 quota/period")
  catch _ => pure ()
  if (← IO.getEnv "LEAN_NUM_THREADS").isSome then return (← positive "LEAN_NUM_THREADS" 1, "LEAN_NUM_THREADS")
  let status ← IO.FS.readFile "/proc/self/status"
  let line := (status.splitOn "\n").find? (·.startsWith "Cpus_allowed_list:") |>.getD ""
  let ranges := (line.drop 18).toString.trimAscii.toString.splitOn ","
  let count := ranges.foldl (fun count range =>
    match range.splitOn "-" with
    | [one] => count + if one.toNat?.isSome then 1 else 0
    | [first, last] => count + last.toNat?.getD 0 - first.toNat?.getD 0 + 1
    | _ => count) 0
  return (max 1 count, "process affinity Cpus_allowed_list")

/--
One unit of the fixed phase: a system under the repair (`none`), a control with its designated property, or a
context control, whose outcome is only printed.
-/
structure FixedItem where
  sys : System
  impl : Impl
  property : Option Nat := none
  context : Bool := false

/--
Fixed systems whose full search does not fit the default tier's 500 s and 4 GiB (a quarter of a 16 GiB
CI runner that runs 4 tests at once). With 8 tasks on an 8-thread AMD EPYC 9B14, `siblingJoin`
reaches 23,993,048 states in 1,732 s at a 3.4 GiB peak, `jobEndedLag` 6,132,270 states in 413 s at a
0.9 GiB peak, and `reNoRoot2`, the re-entry case's system (`reentry` without its root request on key 2),
26,003,510 states in 1,931 s at a 5.1 GiB peak. The gate's steps grew the swept systems, and with 4 tasks on a
4-thread AMD EPYC 9B14 seven of them would hold the default tier past its budget: `retryAlias` 6,568,038 states in
677 s, `retryAliasAfterFailure` 6,568,038 in 657 s, `failedSource` 1,994,334 in 203 s, `shape5` 1,299,774 in 153 s,
`splitJoinCut` 1,091,452 in 102 s, `doubleFinish` 921,547 in 89 s and `mutualBesideJoin` 747,000 in 72 s; each
control of theirs also fails on a system that the default tier keeps. The hold family runs as one unit, with the
controls named on its systems, outside the default tier, since four of its systems are past the budget alone: on the
same node `holdMark` reaches 4,092,155 states in 629 s, `holdKey` 5,632,047 states in 802 s, `crossKeyLease`
16,849,916 states in 2,239 s, and `holdOtherRevive` more than 29 million states in an hour. Under
`STORE_ONCE_MODEL_FULL=1` each runs with its controls in its own shard (`fullOnlyHere`), claimed before that shard's
sweep so that the long search overlaps the sweep instead of following it.
-/
def fullOnly : List String :=
  ["siblingJoin", "jobEndedLag", "reNoRoot2", "retryAlias", "retryAliasAfterFailure", "failedSource", "shape5",
    "splitJoinCut", "doubleFinish", "mutualBesideJoin", "holdMark", "holdRevive", "holdRelive", "holdKey",
    "crossKeyLease", "holdOtherRevive", "holdReadMark", "holdDrainMark", "holdMarkKey0", "keptLinkHold2", "holdOwnEdge",
    "holdOwnEdgeKey0", "holdOwnEdgeKey2", "holdOwnEdgeInner", "holdOwnEdgeDetached", "holdOwnEdgeCreated",
    "holdOwnEdgeRevive", "epochHold", "holdCloseStack", "holdCloseDeep", "holdCloseKeyEdge", "holdCloseRoot",
    "holdCloseOwnEdge", "holdCloseShortcut", "holdCloseHeldHolder", "holdCloseLiveBelow", "holdCloseKeptEdge",
    "holdCloseFetchFirst", "holdCloseKeptOwn"]

/--
Fixed systems that no tier searches: they run alone, named by `STORE_ONCE_MODEL_SYSTEMS`. No shard holds
`reentry` beside its sweep, since it needs more than 64 GiB: it has more than 674,783,232 states, and
`reNoRoot2` takes 210 bytes per state. `tworepeat` is here for its schedule in `replayCases`; its search was
never measured. `holdOwnEdgeKey2Full` is here for its schedule too: its search outgrows the hold tier.
-/
def namedOnly : List String := ["reentry", "tworepeat", "holdOwnEdgeKey2Full"]

def fullOnlyHere (shardI shardN : Nat) (name : String) : Bool :=
  (fullOnly.findIdx? (· == name)).any fun i => i % shardN + 1 == shardI

def fixedItems (select : System → Bool) : Array FixedItem := Id.run do
  let selected := fixed.filter select
  let mut items := selected.map fun sys => ({sys := sys, impl := repaired} : FixedItem)
  for (impl, designated, properties) in controls do
    for sys in selected do
      if sys.name == designated then
        for property in properties do
          items := items.push {sys := sys, impl := {impl with propertyOnly := some property}, property := some property}
  for (impl, designated) in contextControls do
    for sys in selected do
      if sys.name == designated then items := items.push {sys := sys, impl := impl, context := true}
  return items

/-- With pulses in `parallel`, those tasks search the item's system together (`runSystem`). -/
def runFixedItem (item : FixedItem) (pulse : IO.Ref Stats) (parallel : Array (IO.Ref Stats) := #[]) :
    IO (Except String Stats) := do
  let start ← IO.monoMsNow
  let result ← runSystem item.sys item.impl (some pulse) parallel
  if item.context then
    match result.counterexample? with
    | some e => printCounterexample s!"context control {item.impl.name}" item.sys e
    | none =>
      IO.println s!"context control {item.impl.name} on {item.sys.name}: no violation in {result.stats.states} states"
    (← IO.getStdout).flush
    return .ok {}
  let some property := item.property | do
    if let some e := result.counterexample? then
      printCounterexample repaired.name item.sys e
      return .error s!"reservation model violates its contract on {item.sys.name}"
    let figures := if parallel.isEmpty then "" else
      (result.stats.layered?.map fun f => s!" search={result.search} ranks={f.ranksDone} peak-open-states={f.peakOpenStates}").getD ""
    IO.println s!"fixed {item.sys.name}: states={result.stats.states} transitions={result.stats.transitions} interleavings={result.stats.paths} elapsedMs={(← IO.monoMsNow) - start} differential={result.stats.compared} differentialMs={result.stats.comparedNs / 1000000} secondNames={result.stats.secondNames}{figures}"
    (← IO.getStdout).flush
    return .ok result.stats
  match result.counterexample? with
  | some e =>
    unless e.violation.property == property do
      printCounterexample s!"control {item.impl.name}: WRONG PROPERTY" item.sys e
      return .error s!"control {item.impl.name} failed property {e.violation.property}, not {property}, on {item.sys.name}"
    printCounterexample s!"control {item.impl.name}: EXPECTED FAILURE" item.sys e
    IO.println s!"control-time system={item.sys.name} {item.impl.name} property={property} elapsedMs={(← IO.monoMsNow) - start}"
    (← IO.getStdout).flush
    return .ok {}
  | none => return .error s!"control {item.impl.name} did not fail property {property} on {item.sys.name}"

partial def fixedWorker (items : Array FixedItem) (next : IO.Ref Nat) (progress : IO.Ref Totals)
    (pulse : IO.Ref Stats) (failures : IO.Ref (List String)) : IO Unit := do
  let i ← next.modifyGet fun i => (i, i + 1)
  let some item := items[i]? | return
  match ← runFixedItem item pulse with
  | .ok stats => if item.property.isNone && !item.context then progress.modify (·.add stats)
  | .error message => failures.modify (message :: ·)
  fixedWorker items next progress pulse failures

/-- Largest two-key size kept in the default tier; larger sizes run under `STORE_ONCE_MODEL_FULL=1`. -/
def defaultTwoKeyBound : Nat := 2

/--
Three-key step bound under `STORE_ONCE_MODEL_FULL=1`: the largest bound whose measured estimate fits
8 Jobs of 8 tasks within the default class's 84600 s. A 12-task Job on a 16-vCPU node gave no more
throughput: each system ran about 1.5 times as long as at 8 tasks.
-/
def defaultStepBound : Nat := 3

/-- Seconds per Job of 8 Jobs of 8 tasks for `defaultStepBound` and the next bound: average, then makespan bound. -/
def stepBoundEstimates : List (Nat × Nat × Nat) := [(3, 63429, 65126), (4, 83513, 85210)]

/--
Searches the sweep systems that `selects` (key count, index) picks. Dynamic claim across workers keeps straggler
systems from idling the rest of the pool. With pulses in `parallel`, one worker searches each system across those tasks.
A three-root form that `modelSystems` lists (`boundedForm`) is searched only bounded (`boundedStop`), with `bound?`
and across the tasks of `parallel`, as its named Job runs it.
-/
def runSweep (full : Bool) (twoBound bound : Nat) (selects : Nat → Nat → Bool) (worker : Nat) (traceSystems : Bool)
    (claim : IO.Ref Nat) (progress : IO.Ref Totals) (pulse : IO.Ref Stats) (parallel : Array (IO.Ref Stats) := #[])
    (bound? : Option Bound := none) : IO Unit := do
  let buckets := fun keys =>
    let opts := options keys
    (Array.range 4).map fun size => opts.filter fun p => p.1.size + p.2.size == size
  let catalogs := if full then #[(3, buckets 3), (2, buckets 2)] else #[(2, buckets 2)]
  let mut indices := Array.replicate 4 0
  let mut shardIndex := 0
  let mut nextClaim := 0
  let largest := if full then max twoBound (min 9 bound) else twoBound
  for size in (List.range (largest + 1)).reverse do
    let sizeStart ← IO.monoMsNow
    let before ← progress.get
    for (keys, opts) in catalogs do
      if size > (if keys == 2 then twoBound else min 9 bound) then continue
      for first in [0:4] do
        for second in [0:4] do
          if first + second > size then continue
          let third := size - first - second
          if (keys == 2 && third != 0) || (keys == 3 && third > 3) then continue
          let cs := if keys == 2 then #[(#[], #[])] else opts[third]!
          for a in opts[first]! do
            for b in opts[second]! do
              for c in cs do
                let ps := if keys == 2 then #[a.1, b.1] else #[a.1, b.1, c.1]
                let js := if keys == 2 then #[a.2, b.2] else #[a.2, b.2, c.2]
                for roots in rootMultisets keys do
                  let sys : System := {programs := ps, continuations := js, roots := roots}
                  if !canonical sys then continue
                  let index := indices[keys]!
                  indices := indices.set! keys (index + 1)
                  if !selects keys index then continue
                  let mine := shardIndex
                  shardIndex := shardIndex + 1
                  if mine < nextClaim then continue
                  let claimed ← claim.modifyGet fun c => if c <= mine then (true, mine + 1) else (false, c)
                  if !claimed then
                    nextClaim ← claim.get
                    continue
                  nextClaim := mine + 1
                  let formBound? := if boundedForm twoBound keys index then bound? else none
                  if boundedForm twoBound keys index && (parallel.isEmpty || bound?.isNone) then
                    throw <| IO.userError s!"the three-root form of {keys}:{index} is searched only bounded, across the tasks of its named Job (STORE_ONCE_MODEL_RUN)"
                  let boundWords := (formBound?.map fun b => s!" bounded-seconds={b.seconds} bounded-percent={b.percent}").getD ""
                  let started ← if traceSystems then IO.monoMsNow else pure 0
                  if traceSystems then
                    IO.println s!"sweep-start keys={keys} index={index} size={size}{boundWords} system={reprStr sys}"
                    (← IO.getStdout).flush
                  let result ← runSystem sys repaired (some pulse) parallel formBound?
                  if let some e := result.counterexample? then
                    printCounterexample repaired.name sys e
                    throw <| IO.userError "reservation model violates its contract"
                  if traceSystems then
                    let figures := match result.stats.layered? with
                      | some f => s!" ranks={f.ranksDone} peak-open-states={f.peakOpenStates}" ++
                        (if f.parallel then s!" wide-counts={f.wideCounts}" else "")
                      | none => ""
                    IO.println s!"sweep-done keys={keys} index={index} states={result.stats.states} transitions={result.stats.transitions} elapsedMs={(← IO.monoMsNow) - started} search={result.search} interleavings={result.stats.paths}{figures}{boundWords}"
                    (← IO.getStdout).flush
                  match formBound? with
                  | none => progress.modify (·.add result.stats)
                  | some b =>
                    let stop := result.stats.layered?.bind (·.stopped?)
                    let ends := result.stats.completeEnds + result.stats.stuckEnds
                    let unjudged := [2, 6].filter fun p => !checking repaired p || ends == 0
                    let figures := s!"keys={keys} index={index} R={(stop.map (·.1.repr)).getD "all"} stop={(stop.map (·.2)).getD "none"} states={result.stats.states} end-states={ends} judged-on-no-three-root-state={if unjudged.isEmpty then "none" else String.intercalate "," (unjudged.map toString)}"
                    IO.println s!"bounded {figures} seconds={b.seconds} percent={b.percent} complete-ends={result.stats.completeEnds} stuck-ends={result.stats.stuckEnds} open-states-left={(result.stats.layered?.map (·.openStates)).getD 0}"
                    (← IO.getStdout).flush
                    -- A bounded search's path counts stop at R, so the run's count of interleavings leaves them out.
                    progress.modify fun t =>
                      let added := t.add {result.stats with paths := 0}
                      {added with bounded := added.bounded.push figures}
    let after ← progress.get
    if worker == 0 then
      IO.println s!"sweep-size size={size} worker0-systems={after.systems - before.systems} worker0-states={after.states - before.states} elapsedMs={(← IO.monoMsNow) - sizeStart}"
      (← IO.getStdout).flush
  for (keys, _) in catalogs do
    let expected := universeSize keys (if keys == 2 then twoBound else min 9 bound)
    unless indices[keys]! == expected do
      throw <| IO.userError s!"enumerator/count mismatch: keys={keys} enumerated={indices[keys]!} expected={expected}"
    if worker == 0 then IO.println s!"universe keys={keys} systems={expected}"

def currentTotals (refs : Array (IO.Ref Totals)) (pulses : Array (IO.Ref Stats)) : IO Totals := do
  let mut totals : Totals := {}
  for ref in refs do totals := mergeTotals totals (← ref.get)
  for pulse in pulses do
    let stats ← pulse.get
    totals := {totals with states := totals.states + stats.states, transitions := totals.transitions + stats.transitions}
  return totals

/-- Each running layered or parallel search's figures, from its task's pulse (task 0's for the parallel search). -/
def layeredFigures (pulses : Array (IO.Ref Stats)) : IO String := do
  let mut out := ""
  for (pulse, task) in pulses.toList.zipIdx do
    if let some f := (← pulse.get).layered? then
      let (label, largest) := if f.parallel then ("parallel-search", "largest-rank") else (s!"layered-task{task}", "largest-open-rank")
      let wide := if f.parallel then s!" wide-counts={f.wideCounts}" else ""
      out := out ++ s!" {label}: rank={f.rank} ranks-done={f.ranksDone} open-states={f.openStates} peak-open-states={f.peakOpenStates} {largest}={f.largestOpenRank}{wide}"
  return out

def reportProgress (start tasks expected : Nat) (source : String)
    (refs : Array (IO.Ref Totals)) (pulses : Array (IO.Ref Stats)) : IO Unit := do
  let totals ← currentTotals refs pulses
  let elapsed := max 1 ((← IO.monoMsNow) - start)
  IO.println s!"progress tasks={tasks} task-source={source} systems-done={totals.systems}/{expected} states={totals.states} states-per-second={totals.states * 1000 / elapsed} transitions={totals.transitions} interleavings={totals.paths} peakKiB={← peakKiB}{← layeredFigures pulses}"
  (← IO.getStdout).flush

def endedOnMemoryExit : UInt8 := 3

partial def monitor (start tasks expected : Nat) (source : String) (refs : Array (IO.Ref Totals))
    (pulses : Array (IO.Ref Stats)) (charge : IO.Ref (Nat × Nat)) (done : IO.Ref Bool) (last : Nat) : IO Unit := do
  IO.sleep 250
  if ← done.get then return
  -- A search that the cgroup kills leaves no record; stopping first leaves the count that sizes the next Job.
  -- 85% leaves room for growth between reads and for reclaim that lags behind the charge.
  if let some m ← cgroupMemory then
    charge.modify fun (highest, _) => (max highest m.charge, m.limit)
    if m.charge * 20 ≥ m.limit * 17 then
      let totals ← currentTotals refs pulses
      let elapsed := max 1 ((← IO.monoMsNow) - start)
      IO.println s!"ended on memory: states={totals.states} states-per-second={totals.states * 1000 / elapsed} bytes-per-state={m.charge / max 1 totals.states} memory={m.charge} charged={m.current} file={m.file} shmem={m.shmem} dirty={m.dirty} writeback={m.writeback} limit={m.limit} rssPeakKiB={← peakKiB} systems-done={totals.systems}/{expected} elapsedMs={elapsed}{← layeredFigures pulses}"
      (← IO.getStdout).flush
      IO.Process.exit endedOnMemoryExit
  let now ← IO.monoMsNow
  let last ← if now - last >= 60000 then
      reportProgress start tasks expected source refs pulses
      pure now
    else pure last
  monitor start tasks expected source refs pulses charge done last

/-- A control's violation at the state that the whole schedule reaches. -/
structure ReplayFailure where
  control : String
  property : Nat
  message : String

/--
A schedule from the initial state. With `passes`, `repaired` takes every step and meets no violation;
`passes` is off for a schedule that only its control's transitions are known to reach.
-/
structure ReplayCase where
  system : String
  passes : Bool := true
  failures : List ReplayFailure := []
  schedule : List (Nat × Nat × PC)
  /-- A record whose continuation's request the schedule ends with a cycle error (`contError` 2). -/
  cycleAt : Option Nat := none

/--
`count-pending`'s and `edge-kept`'s schedules are those controls' first counterexamples on `reentry`. The
re-entry schedule ends with key 1's creation's join scan of key 0, whose store walk passes key 2 twice
before it closes; the two-repeat schedule ends with the same scan in `tworepeat`, whose walk passes keys
3 and 2 twice (key 5 stands between them since key 3's work cannot fetch key 2, which is on its stack).
The controls of these two schedules change the store's `cycleKeys`, which this file cannot replace, so
they list none. The `retryAlias` schedule ends with root request 2 joining key 1's second creation while
key 1 is on a live cycle: the failed first creation's continuation has joined key 0, and key 0's creation
has recorded its edge to key 1 without the lock but not yet checked it. The `keptLinkHold2` schedule
holds through the gate H's hold of C and X's hold of H, before C's join marks them, so X holds H with no
share; H ends, key 0's refused settle ends the life and keeps H's link, X's entry revives key 0, and the
schedule ends with V's refused admission, whose locked hold must search for H's kept link alone. The
`holdOwnEdgeKey2Full` schedule takes G's locked hold while the root join of key 1 counts and D's fetch of
key 0 waits for its check, and ends with D's check, which names the cycle `[1, 0, 2, 1]` through its own edge. The
`holdOwnEdgeKey2` schedule takes the same hold in the hold tier's form, where key 0's continuation made key
2, so key 2's creation's join of key 1 has key 0 on its stack, and ends with D's check naming the cycle. The three
`holdCloseKeyEdge` schedules take G's locked hold of D while join 7, D's join of key 0, counts, request 4's edge into
key 2 waits at `mark` or `counter` and request 10's edge into key 1 waits for its check: G's link adds join 7's chain
step `(2, 1)` on `[0, 2, 1, 0]`, so the hold must be refused. The cycle stays through request 10's edge: in the first,
request 4 clears its edge and request 10's check names it; in the second, request 4's own check names it. In the
third, request 4 reads the counter after join 7 counts and checks before request 10, whose pending edge it skips, so it
names nothing and request 10's check stays due.
The `holdCloseHeldHolder` schedule takes F's locked hold of G after G ended, while key 0's continuation's join of key 2
counts: G's link to D counts again, so D's kept edge into key 0 counts from key 2, and the hold must be refused.
The schedules after the first three `holdCloseKeyEdge` ones are the hold tier's counterexamples before rule P, each of
which ends with a step that must be refused. Ten end with a holder's move after its locked hold (kind 20): the moved
link makes a task's kept edge from its record's earlier life count from the holder's key again. `holdMark`'s ends with
H's locked inner hold of M, whose link closes M's join's cycle down to M's own edge. Variants 1 and 2 of
`holdCloseKeyEdge` take G's locked hold of D while join 7 counts, with request 4's edge read at `counter` or cleared at
`mark`: G's link adds join 7's chain step `(2, 1)`. Q1, `holdOwnEdgeKey2`'s, takes G's locked hold of D while key 2's
creation's edge into key 1 waits for its check. S8′'s, `holdCloseKeptOwn`'s, ends with H's locked hold of C while key
1's continuation's join of key 0 counts: H's link, at record 0's node in its second life, makes C's kept edge into key 1
count from key 0 again, and `[0, 1, 0]` closes.
-/
def replayCases : List ReplayCase := [
  {system := "joinerEnds", passes := false,
   failures := [{control := "edges-until-build-end", property := 3, message := "false cycle error [1, 0, 1]"}],
   schedule := [(1, 0, .read), (2, 0, .read), (2, 0, .miss), (1, 0, .miss), (0, 1, .creating), (0, 1, .creating),
     (4, 0, .read), (4, 0, .miss), (4, 0, .drain), (4, 0, .joinCons), (4, 0, .joinScan), (1, 1, .creating),
     (1, 1, .creating), (4, 0, .promise), (0, 2, .read), (7, 0, .read), (7, 0, .edge), (7, 0, .counter)]},
  {system := "reentry",
   schedule := [(0, 0, .read), (0, 0, .miss), (1, 0, .read), (1, 0, .miss), (2, 0, .read), (3, 0, .read),
     (3, 0, .miss), (0, 1, .creating), (0, 1, .creating), (5, 0, .read), (5, 0, .miss), (2, 0, .miss),
     (2, 0, .drain), (2, 0, .joinScan), (5, 0, .edge), (5, 0, .counter), (5, 0, .check), (7, 0, .read),
     (2, 1, .creating), (2, 1, .creating), (11, 0, .read), (3, 1, .creating), (3, 1, .creating), (3, 1, .creating),
     (2, 0, .promise), (2, 0, .endJoin), (11, 0, .miss), (3, 1, .creating), (0, 2, .read), (0, 2, .done),
     (0, 4, .read), (14, 0, .read), (14, 0, .miss), (14, 0, .drain), (14, 0, .joinCons), (14, 0, .joinScan),
     (11, 0, .edge), (11, 0, .counter), (2, 1, .creating), (14, 0, .promise), (2, 1, .creating), (14, 0, .read),
     (14, 0, .miss), (14, 0, .drain), (14, 0, .joinCons), (14, 0, .joinScan), (7, 0, .miss), (7, 0, .drain),
     (7, 0, .joinCons), (7, 0, .joinScan)]},
  {system := "tworepeat",
   schedule := [(0, 0, .read), (0, 0, .miss), (1, 0, .read), (1, 0, .miss), (2, 0, .read), (2, 0, .miss),
     (3, 0, .read), (3, 0, .miss), (0, 1, .creating), (0, 1, .creating), (5, 0, .read), (5, 0, .miss),
     (5, 0, .edge), (5, 0, .counter), (5, 0, .mark), (4, 1, .creating), (4, 1, .creating), (4, 1, .creating),
     (4, 1, .creating), (0, 2, .read), (0, 2, .done), (0, 4, .read), (17, 0, .read), (17, 0, .miss),
     (17, 0, .edge), (17, 0, .counter), (17, 0, .mark), (5, 1, .creating), (5, 1, .creating), (5, 1, .creating),
     (5, 1, .creating), (3, 1, .creating), (3, 1, .creating), (3, 1, .creating), (14, 0, .read), (14, 0, .edge),
     (14, 0, .counter), (14, 0, .mark), (2, 1, .creating), (2, 1, .creating), (20, 0, .read), (20, 0, .miss),
     (20, 0, .drain), (20, 0, .joinCons), (20, 0, .joinScan), (2, 1, .creating), (20, 0, .promise), (11, 0, .read),
     (11, 0, .edge), (11, 0, .counter), (20, 0, .read), (20, 0, .edge), (20, 0, .counter), (17, 0, .read),
     (17, 0, .miss), (17, 0, .drain), (17, 0, .joinCons), (17, 0, .joinScan), (7, 0, .read), (7, 0, .miss),
     (7, 0, .drain), (7, 0, .joinCons), (7, 0, .joinScan)]},
  {system := "reentry",
   failures := [{control := "count-pending", property := 3, message := "false cycle error [3, 2, 3]"}],
   schedule := [(0, 0, .read), (0, 0, .miss), (1, 0, .read), (1, 0, .miss), (2, 0, .read), (2, 0, .miss),
     (3, 0, .read), (3, 0, .miss), (0, 1, .creating), (0, 1, .creating), (0, 1, .creating),
     (0, 1, .creating), (5, 0, .read), (5, 0, .miss), (5, 0, .drain), (5, 0, .joinCons), (5, 0, .joinScan),
     (7, 0, .read), (7, 0, .edge), (7, 0, .counter), (7, 0, .check), (1, 1, .creating), (1, 1, .creating),
     (1, 1, .creating), (1, 1, .creating), (2, 1, .creating), (2, 1, .creating), (2, 1, .creating),
     (5, 0, .promise), (0, 2, .read), (0, 2, .done), (2, 1, .creating), (11, 0, .read), (11, 0, .miss),
     (11, 0, .drain), (11, 0, .joinCons), (11, 0, .joinScan), (3, 1, .creating), (3, 1, .creating),
     (3, 1, .creating), (11, 0, .promise), (11, 0, .read), (11, 0, .edge), (11, 0, .counter), (3, 1, .creating),
     (14, 0, .read), (14, 0, .edge)]},
  {system := "reentry",
   failures := [{control := "edge-kept", property := 3, message := "false cycle error [3, 2, 3]"}],
   schedule := [(0, 0, .read), (0, 0, .miss), (1, 0, .read), (1, 0, .miss), (2, 0, .read), (2, 0, .miss),
     (3, 0, .read), (3, 0, .miss), (0, 1, .creating), (0, 1, .creating), (0, 1, .creating),
     (0, 1, .creating), (5, 0, .read), (5, 0, .miss), (5, 0, .drain), (5, 0, .joinCons), (5, 0, .joinScan),
     (7, 0, .read), (7, 0, .edge), (7, 0, .counter), (7, 0, .check), (1, 1, .creating), (1, 1, .creating),
     (1, 1, .creating), (1, 1, .creating), (2, 1, .creating), (2, 1, .creating), (2, 1, .creating),
     (5, 0, .promise), (0, 2, .read), (0, 2, .done), (2, 1, .creating), (11, 0, .read), (11, 0, .miss),
     (11, 0, .drain), (11, 0, .joinCons), (11, 0, .joinScan), (3, 1, .creating), (3, 1, .creating),
     (3, 1, .creating), (11, 0, .promise), (11, 0, .read), (11, 0, .edge), (11, 0, .counter), (3, 1, .creating),
     (14, 0, .read), (14, 0, .edge), (14, 0, .counter), (14, 0, .check)]},
  {system := "retryAlias",
   schedule := [(0, 0, .read), (0, 0, .miss), (1, 0, .read), (1, 0, .miss), (2, 0, .read), (0, 1, .creating),
     (0, 1, .creating), (0, 1, .creating), (0, 1, .creating), (4, 0, .read), (4, 0, .miss), (4, 0, .drain),
     (4, 0, .joinCons), (4, 0, .joinScan), (6, 0, .read), (6, 0, .miss), (2, 0, .miss), (2, 0, .drain),
     (6, 0, .edge), (2, 0, .joinScan)]},
  {system := "keptLinkHold2",
   schedule := [(0, 0, .read), (0, 0, .miss), (1, 0, .read), (1, 0, .miss), (0, 1, .creating), (0, 1, .creating),
     (0, 1, .creating), (3, 0, .read), (1, 1, .creating), (6, 0, .read), (1, 11, .read), (1, 12, .read),
     (1, 21, .read), (1, 13, .read), (1, 15, .read), (2, 11, .read), (2, 12, .read), (3, 0, .miss), (2, 21, .read),
     (2, 13, .read), (3, 0, .drain), (3, 0, .joinCons), (3, 0, .joinScan), (6, 0, .edge), (6, 0, .counter),
     (1, 1, .creating), (3, 0, .promise), (0, 2, .read), (0, 2, .done), (0, 4, .read), (0, 5, .read), (1, 1, .creating),
     (1, 17, .read), (1, 18, .read), (6, 0, .check), (0, 6, .read), (0, 8, .read), (1, 2, .read), (1, 2, .done),
     (2, 15, .read), (2, 16, .read), (3, 11, .read), (3, 12, .read)]},
  {system := "holdCloseHeldHolder",
   schedule := [(0, 0, .read), (0, 0, .miss), (1, 0, .read), (1, 0, .miss), (0, 1, .creating), (0, 1, .creating),
     (0, 1, .creating), (3, 0, .read), (3, 0, .miss), (3, 0, .edge), (3, 0, .counter), (3, 0, .mark), (1, 1, .creating),
     (1, 4, .read), (2, 1, .creating), (2, 1, .creating), (2, 1, .creating), (0, 2, .read), (0, 2, .done),
     (0, 4, .read), (0, 5, .read), (0, 6, .read), (0, 7, .read), (1, 11, .read), (1, 12, .read), (1, 21, .read),
     (1, 13, .read), (1, 15, .read), (1, 17, .read), (9, 0, .read), (9, 0, .miss), (9, 0, .drain), (9, 0, .joinCons),
     (9, 0, .joinScan), (1, 18, .read), (2, 11, .read), (2, 12, .read), (2, 14, .read)]},
  {system := "holdOwnEdgeKey2Full", cycleAt := some 1,
   schedule := [(0, 0, .read), (0, 0, .miss), (1, 0, .read), (1, 0, .miss), (2, 0, .read), (2, 0, .miss),
     (2, 0, .drain), (2, 0, .joinScan), (3, 0, .read), (3, 0, .miss), (0, 1, .creating), (0, 1, .creating),
     (0, 1, .creating), (5, 0, .read), (5, 0, .miss), (5, 0, .drain), (5, 0, .joinCons), (5, 0, .joinScan),
     (1, 1, .creating), (1, 1, .creating), (2, 0, .promise), (1, 1, .creating), (8, 0, .read), (8, 0, .edge),
     (8, 0, .counter), (10, 0, .read), (10, 0, .edge), (10, 0, .counter), (10, 0, .check), (2, 1, .creating),
     (2, 1, .creating), (5, 0, .promise), (0, 2, .read), (0, 2, .done), (2, 1, .creating), (1, 11, .read),
     (1, 12, .read), (1, 14, .read), (8, 0, .check)]},
  {system := "holdOwnEdgeKey2", cycleAt := some 1,
   schedule := [(0, 0, .read), (0, 0, .miss), (1, 0, .read), (1, 0, .miss), (2, 0, .read), (0, 1, .creating),
     (0, 1, .creating), (0, 1, .creating), (4, 0, .read), (4, 0, .miss), (2, 0, .miss), (2, 0, .drain),
     (2, 0, .joinScan), (4, 0, .edge), (4, 0, .counter), (4, 0, .check), (1, 1, .creating), (7, 0, .read),
     (9, 0, .read), (9, 0, .miss), (9, 0, .drain), (9, 0, .joinCons), (9, 0, .joinScan), (7, 0, .edge),
     (7, 0, .counter), (1, 1, .creating), (9, 0, .promise), (1, 1, .creating), (2, 1, .creating), (2, 1, .creating),
     (2, 0, .promise), (2, 0, .endJoin), (2, 1, .creating), (0, 2, .read), (0, 2, .done), (1, 11, .read),
     (1, 12, .read), (1, 14, .read), (7, 0, .check)]},
  {system := "holdCloseKeyEdge", cycleAt := some 2,
   schedule := [(0, 0, .read), (0, 0, .miss), (1, 0, .read), (1, 0, .miss), (2, 0, .read), (2, 0, .miss),
     (0, 1, .creating), (4, 0, .read), (1, 1, .creating), (1, 1, .creating), (1, 1, .creating), (7, 0, .read),
     (2, 1, .creating), (2, 1, .creating), (4, 0, .miss), (4, 0, .edge), (4, 0, .counter), (7, 0, .miss),
     (7, 0, .drain), (7, 0, .joinCons), (7, 0, .joinScan), (0, 1, .creating), (7, 0, .promise), (0, 1, .creating),
     (2, 1, .creating), (10, 0, .read), (10, 0, .edge), (10, 0, .counter), (1, 11, .read), (1, 12, .read),
     (1, 14, .read), (4, 0, .mark), (10, 0, .check)]},
  {system := "holdCloseKeyEdge", cycleAt := some 0,
   schedule := [(0, 0, .read), (0, 0, .miss), (1, 0, .read), (1, 0, .miss), (2, 0, .read), (2, 0, .miss),
     (0, 1, .creating), (4, 0, .read), (1, 1, .creating), (1, 1, .creating), (1, 1, .creating), (7, 0, .read),
     (2, 1, .creating), (2, 1, .creating), (4, 0, .miss), (4, 0, .edge), (4, 0, .counter), (7, 0, .miss),
     (7, 0, .drain), (7, 0, .joinCons), (7, 0, .joinScan), (0, 1, .creating), (7, 0, .promise), (0, 1, .creating),
     (2, 1, .creating), (10, 0, .read), (10, 0, .edge), (10, 0, .counter), (1, 11, .read), (1, 12, .read),
     (1, 14, .read), (10, 0, .check), (4, 0, .mark), (4, 0, .check)]},
  {system := "holdCloseKeyEdge",
   schedule := [(0, 0, .read), (0, 0, .miss), (1, 0, .read), (1, 0, .miss), (2, 0, .read), (2, 0, .miss),
     (0, 1, .creating), (4, 0, .read), (1, 1, .creating), (1, 1, .creating), (1, 1, .creating), (7, 0, .read),
     (2, 1, .creating), (2, 1, .creating), (4, 0, .miss), (4, 0, .edge), (7, 0, .miss), (7, 0, .drain),
     (4, 0, .counter), (7, 0, .joinCons), (7, 0, .joinScan), (0, 1, .creating), (7, 0, .promise), (0, 1, .creating),
     (2, 1, .creating), (10, 0, .read), (10, 0, .edge), (10, 0, .counter), (1, 11, .read), (1, 12, .read),
     (1, 14, .read), (4, 0, .check)]},
  {system := "holdReadMark",
   schedule := [(0, 0, .read), (0, 0, .miss), (1, 0, .read), (1, 0, .miss), (0, 1, .creating), (3, 0, .read),
     (1, 1, .creating), (1, 1, .creating), (3, 0, .miss), (3, 0, .edge), (3, 0, .counter), (3, 0, .mark), (0, 2, .read),
     (0, 2, .done), (0, 4, .read), (1, 1, .creating), (6, 0, .read), (6, 0, .miss), (6, 0, .drain), (6, 0, .joinCons),
     (6, 0, .joinScan), (0, 1, .creating), (6, 0, .promise), (0, 1, .creating), (0, 6, .read), (0, 8, .read),
     (1, 11, .read), (1, 12, .read), (1, 14, .read), (1, 20, .read)]},
  {system := "holdRevive",
   schedule := [(0, 0, .read), (0, 0, .miss), (1, 0, .read), (1, 0, .miss), (0, 1, .creating), (3, 0, .read),
     (1, 1, .creating), (1, 1, .creating), (3, 0, .miss), (3, 0, .edge), (3, 0, .counter), (3, 0, .mark), (0, 2, .read),
     (0, 2, .done), (0, 4, .read), (1, 1, .creating), (6, 0, .read), (6, 0, .miss), (6, 0, .drain), (6, 0, .joinCons),
     (6, 0, .joinScan), (0, 1, .creating), (6, 0, .promise), (0, 1, .creating), (0, 6, .read), (0, 8, .read),
     (1, 11, .read), (1, 15, .read), (1, 16, .read), (1, 17, .read), (1, 18, .read), (0, 6, .read), (0, 8, .read),
     (2, 11, .read), (2, 12, .read), (2, 14, .read), (2, 20, .read)]},
  {system := "holdDrainMark",
   schedule := [(0, 0, .read), (0, 0, .miss), (1, 0, .read), (1, 0, .miss), (0, 1, .creating), (3, 0, .read),
     (1, 1, .creating), (1, 1, .creating), (3, 0, .miss), (3, 0, .edge), (3, 0, .counter), (3, 0, .mark), (0, 2, .read),
     (0, 2, .done), (0, 4, .read), (1, 1, .creating), (6, 0, .read), (6, 0, .miss), (6, 0, .drain), (6, 0, .joinCons),
     (6, 0, .joinScan), (0, 1, .creating), (6, 0, .promise), (0, 1, .creating), (0, 6, .read), (0, 8, .read),
     (1, 11, .read), (1, 12, .read), (1, 14, .read), (1, 20, .read)]},
  {system := "holdMarkKey0",
   schedule := [(0, 0, .read), (0, 0, .miss), (1, 0, .read), (1, 0, .miss), (0, 1, .creating), (3, 0, .read),
     (1, 1, .creating), (1, 1, .creating), (3, 0, .miss), (3, 0, .edge), (3, 0, .counter), (3, 0, .mark), (0, 2, .read),
     (0, 2, .done), (0, 4, .read), (1, 1, .creating), (6, 0, .read), (1, 11, .read), (1, 15, .read), (1, 12, .read),
     (1, 14, .read), (1, 17, .read), (6, 0, .miss), (6, 0, .drain), (6, 0, .joinCons), (6, 0, .joinScan),
     (0, 1, .creating), (6, 0, .promise), (0, 1, .creating), (1, 18, .read), (0, 6, .read), (0, 8, .read),
     (2, 11, .read), (2, 12, .read), (2, 14, .read), (2, 20, .read)]},
  {system := "keptLinkHold2",
   schedule := [(0, 0, .read), (0, 0, .miss), (1, 0, .read), (1, 0, .miss), (0, 1, .creating), (3, 0, .read),
     (1, 1, .creating), (1, 1, .creating), (3, 0, .miss), (3, 0, .edge), (3, 0, .counter), (3, 0, .mark), (0, 2, .read),
     (0, 2, .done), (0, 4, .read), (1, 1, .creating), (6, 0, .read), (6, 0, .miss), (6, 0, .drain), (6, 0, .joinCons),
     (6, 0, .joinScan), (0, 1, .creating), (6, 0, .promise), (0, 1, .creating), (0, 6, .read), (0, 8, .read),
     (1, 11, .read), (1, 12, .read), (1, 14, .read), (1, 20, .read)]},
  {system := "holdOwnEdge",
   schedule := [(0, 0, .read), (0, 0, .miss), (1, 0, .read), (1, 0, .miss), (2, 0, .read), (2, 0, .miss),
     (0, 1, .creating), (0, 1, .creating), (0, 1, .creating), (4, 0, .read), (4, 0, .miss), (4, 0, .drain),
     (4, 0, .joinCons), (4, 0, .joinScan), (1, 1, .creating), (1, 1, .creating), (1, 1, .creating), (7, 0, .read),
     (7, 0, .edge), (7, 0, .counter), (7, 0, .check), (1, 2, .read), (1, 2, .done), (1, 4, .read), (1, 5, .read),
     (1, 6, .read), (1, 8, .read), (9, 0, .read), (9, 0, .edge), (9, 0, .counter), (9, 0, .check), (2, 1, .creating),
     (2, 1, .creating), (4, 0, .promise), (2, 1, .creating), (1, 11, .read), (1, 12, .read), (1, 14, .read),
     (1, 20, .read)]},
  {system := "holdOwnEdgeDetached",
   schedule := [(0, 0, .read), (0, 0, .miss), (1, 0, .read), (1, 0, .miss), (2, 0, .read), (2, 0, .miss),
     (0, 1, .creating), (0, 1, .creating), (0, 1, .creating), (4, 0, .read), (4, 0, .miss), (4, 0, .drain),
     (4, 0, .joinCons), (4, 0, .joinScan), (1, 1, .creating), (1, 1, .creating), (1, 1, .creating), (1, 1, .creating),
     (8, 0, .read), (8, 0, .edge), (8, 0, .counter), (8, 0, .check), (1, 3, .read), (1, 3, .done), (1, 4, .read),
     (1, 5, .read), (1, 6, .read), (1, 8, .read), (2, 1, .creating), (2, 1, .creating), (4, 0, .promise),
     (2, 1, .creating), (10, 0, .read), (10, 0, .edge), (10, 0, .counter), (10, 0, .check), (2, 2, .read),
     (2, 2, .done), (1, 11, .read), (1, 12, .read), (1, 14, .read), (1, 20, .read)]},
  {system := "holdOwnEdgeCreated",
   schedule := [(0, 0, .read), (0, 0, .miss), (1, 0, .read), (1, 0, .miss), (1, 0, .drain), (1, 0, .joinScan),
     (2, 0, .read), (2, 0, .miss), (0, 1, .creating), (0, 1, .creating), (1, 0, .promise), (1, 0, .endJoin),
     (0, 1, .creating), (4, 0, .read), (4, 0, .miss), (4, 0, .edge), (4, 0, .counter), (4, 0, .mark), (6, 0, .read),
     (6, 0, .edge), (6, 0, .counter), (6, 0, .mark), (1, 1, .creating), (2, 1, .creating), (2, 1, .creating),
     (2, 1, .creating), (0, 2, .read), (0, 2, .done), (0, 4, .read), (0, 5, .read), (0, 6, .read), (0, 7, .read),
     (10, 0, .read), (10, 0, .miss), (10, 0, .drain), (10, 0, .joinCons), (10, 0, .joinScan), (1, 1, .creating),
     (10, 0, .promise), (1, 1, .creating), (1, 11, .read), (1, 12, .read), (1, 14, .read), (1, 20, .read)]},
  {system := "epochHold",
   schedule := [(0, 0, .read), (0, 0, .miss), (1, 0, .read), (1, 0, .miss), (1, 0, .drain), (1, 0, .joinScan),
     (2, 0, .read), (2, 0, .miss), (0, 1, .creating), (0, 1, .creating), (0, 1, .creating), (1, 0, .promise),
     (1, 0, .endJoin), (0, 1, .creating), (5, 0, .read), (5, 0, .miss), (5, 0, .edge), (5, 0, .counter), (5, 0, .mark),
     (0, 4, .read), (0, 5, .read), (6, 0, .read), (6, 0, .edge), (6, 0, .counter), (6, 0, .mark), (1, 1, .creating),
     (2, 1, .creating), (2, 1, .creating), (2, 1, .creating), (0, 3, .read), (0, 3, .done), (0, 6, .read),
     (0, 7, .read), (10, 0, .read), (10, 0, .miss), (10, 0, .drain), (10, 0, .joinCons), (10, 0, .joinScan),
     (1, 1, .creating), (10, 0, .promise), (1, 1, .creating), (1, 11, .read), (1, 12, .read), (1, 14, .read),
     (1, 20, .read)]},
  {system := "holdOwnEdgeRevive",
   schedule := [(0, 0, .read), (0, 0, .miss), (1, 0, .read), (1, 0, .miss), (0, 1, .creating), (0, 1, .creating),
     (0, 1, .creating), (3, 0, .read), (3, 0, .miss), (3, 0, .edge), (3, 0, .counter), (3, 0, .mark), (5, 0, .read),
     (5, 0, .edge), (5, 0, .counter), (5, 0, .mark), (1, 1, .creating), (2, 1, .creating), (2, 1, .creating),
     (2, 1, .creating), (0, 2, .read), (0, 2, .done), (0, 4, .read), (0, 5, .read), (0, 6, .read), (0, 7, .read),
     (9, 0, .read), (9, 0, .miss), (9, 0, .drain), (9, 0, .joinCons), (9, 0, .joinScan), (1, 1, .creating),
     (9, 0, .promise), (1, 1, .creating), (1, 11, .read), (1, 12, .read), (1, 14, .read), (1, 20, .read)]},
  {system := "holdMark",
   schedule := [(0, 0, .read), (0, 0, .miss), (1, 0, .read), (1, 0, .miss), (0, 1, .creating), (0, 1, .creating),
     (0, 1, .creating), (3, 0, .read), (3, 0, .miss), (3, 0, .drain), (3, 0, .joinCons), (3, 0, .joinScan),
     (1, 1, .creating), (1, 1, .creating), (3, 0, .promise), (1, 1, .creating), (6, 0, .read), (6, 0, .edge),
     (6, 0, .counter), (1, 11, .read), (1, 15, .read), (1, 12, .read), (1, 14, .read)]},
  {system := "holdCloseKeyEdge",
   schedule := [(0, 0, .read), (0, 0, .miss), (1, 0, .read), (1, 0, .miss), (2, 0, .read), (2, 0, .miss),
     (0, 1, .creating), (4, 0, .read), (1, 1, .creating), (1, 1, .creating), (1, 1, .creating), (7, 0, .read),
     (2, 1, .creating), (2, 1, .creating), (4, 0, .miss), (4, 0, .edge), (4, 0, .counter), (7, 0, .miss),
     (7, 0, .drain), (7, 0, .joinCons), (7, 0, .joinScan), (0, 1, .creating), (7, 0, .promise), (0, 1, .creating),
     (2, 1, .creating), (10, 0, .read), (10, 0, .edge), (10, 0, .counter), (1, 11, .read), (1, 12, .read),
     (1, 14, .read), (1, 2, .read), (1, 2, .done), (1, 4, .read)]},
  {system := "holdCloseKeyEdge",
   schedule := [(0, 0, .read), (0, 0, .miss), (1, 0, .read), (1, 0, .miss), (2, 0, .read), (2, 0, .miss),
     (0, 1, .creating), (4, 0, .read), (1, 1, .creating), (1, 1, .creating), (1, 1, .creating), (7, 0, .read),
     (2, 1, .creating), (2, 1, .creating), (4, 0, .miss), (4, 0, .edge), (4, 0, .counter), (4, 0, .mark), (7, 0, .miss),
     (7, 0, .drain), (7, 0, .joinCons), (7, 0, .joinScan), (0, 1, .creating), (7, 0, .promise), (0, 1, .creating),
     (2, 1, .creating), (10, 0, .read), (10, 0, .edge), (10, 0, .counter), (1, 11, .read), (1, 12, .read),
     (1, 14, .read), (1, 2, .read), (1, 2, .done), (1, 4, .read)]},
  {system := "holdOwnEdgeKey2",
   schedule := [(0, 0, .read), (0, 0, .miss), (1, 0, .read), (1, 0, .miss), (2, 0, .read), (2, 0, .miss),
     (0, 1, .creating), (4, 0, .read), (1, 1, .creating), (1, 1, .creating), (1, 1, .creating), (7, 0, .read),
     (7, 0, .miss), (7, 0, .drain), (7, 0, .joinCons), (7, 0, .joinScan), (0, 1, .creating), (7, 0, .promise),
     (0, 1, .creating), (9, 0, .read), (9, 0, .edge), (9, 0, .counter), (9, 0, .check), (2, 1, .creating),
     (2, 1, .creating), (4, 0, .miss), (4, 0, .edge), (4, 0, .counter), (2, 1, .creating), (1, 11, .read),
     (1, 12, .read), (1, 14, .read)]},
  {system := "holdCloseKeptOwn",
   schedule := [(0, 0, .read), (0, 0, .miss), (1, 0, .read), (1, 0, .miss), (2, 0, .read), (2, 0, .miss),
     (0, 1, .creating), (0, 1, .creating), (0, 1, .creating), (4, 0, .read), (4, 0, .miss), (4, 0, .drain),
     (4, 0, .joinCons), (4, 0, .joinScan), (1, 1, .creating), (1, 1, .creating), (4, 0, .promise), (0, 2, .read),
     (0, 2, .done), (0, 4, .read), (0, 5, .read), (0, 6, .read), (0, 8, .read), (1, 1, .creating), (7, 0, .read),
     (7, 0, .edge), (7, 0, .counter), (7, 0, .mark), (1, 2, .read), (1, 2, .done), (2, 1, .creating),
     (2, 1, .creating), (2, 1, .creating), (2, 4, .read), (2, 5, .read), (2, 6, .read), (2, 7, .read),
     (1, 11, .read), (1, 12, .read), (1, 14, .read), (1, 20, .read), (2, 11, .read), (2, 15, .read), (2, 16, .read),
     (2, 17, .read), (3, 11, .read), (3, 12, .read), (3, 14, .read)]}]

/-- `taken` counts the steps taken before the violation, or before the step that was not enabled. -/
inductive ReplayEnd where
  | passed (final : State)
  | stopped (violation : Violation) (taken : Nat)
  | diverged (taken : Nat) (step : Step)

def ReplayEnd.describe (e : ReplayEnd) (total : Nat) : String :=
  match e with
  | .passed _ => s!"passed {total} steps"
  | .stopped v taken => s!"stopped at a violation after {taken} of {total} steps: property {v.property}: {v.message}"
  | .diverged taken step => s!"diverged at step {taken + 1}: {reprStr step} is not enabled"

/-- Takes `schedule` from the initial state with the depth-first search's checks at each state. -/
def replaySchedule (sys : System) (impl : Impl) (schedule : List Step) : IO ReplayEnd := do
  let mut s := initial sys
  let mut taken := 0
  for step in schedule do
    match ← checkState sys impl false false s s.memoKey {} none with
    | .error (violation, _) => return .stopped violation taken
    | .ok (moves, _) =>
      let some (_, next) := moves.find? (·.1 == step) | return .diverged taken step
      s := next
      taken := taken + 1
  match ← checkState sys impl false false s s.memoKey {} none with
  | .error (violation, _) => return .stopped violation taken
  | .ok _ => return .passed s

/--
Replays each schedule under `repaired` and under each of its controls, prints each outcome and the counts,
and returns the replays that did not end as `replayCases` records.
-/
def runReplays : IO (List String) := do
  let mut passed := 0
  let mut failed := 0
  let mut mismatches : Array String := #[]
  for c in replayCases do
    let schedule := c.schedule.map fun (actor, kind, pc) => ({actor, kind, pc} : Step)
    let label := s!"{c.system} ({schedule.length} steps)"
    match fixed.find? (·.name == c.system) with
    | none =>
      IO.println s!"replay {label}: no fixed system {c.system}"
      mismatches := mismatches.push label
    | some sys =>
      if c.passes then
        let ended ← replaySchedule sys repaired schedule
        IO.println s!"replay {label} under {repaired.name}: {ended.describe schedule.length}"
        match ended with
        | .passed final =>
          if c.cycleAt.all fun r => final.records[r]?.any (·.contError == 2) then passed := passed + 1
          else
            IO.println s!"replay {label}: record {c.cycleAt}'s continuation did not end with a cycle error"
            mismatches := mismatches.push s!"{label} under {repaired.name}"
        | _ => mismatches := mismatches.push s!"{label} under {repaired.name}"
      for f in c.failures do
        let control := s!"{label} under control {f.control}"
        match controls.find? (fun (impl, system, properties) =>
            impl.name == f.control && system == c.system && properties.contains f.property) with
        | none =>
          IO.println s!"replay {control}: no such control for property {f.property}"
          mismatches := mismatches.push control
        | some (impl, _) =>
          let ended ← replaySchedule sys {impl with propertyOnly := some f.property} schedule
          let asRecorded := match ended with
            | .stopped v taken => v.property == f.property && v.message == f.message && taken == schedule.length
            | _ => false
          if asRecorded then
            IO.println s!"replay {control}: {ended.describe schedule.length}; as recorded"
            failed := failed + 1
          else
            IO.println s!"replay {control}: {ended.describe schedule.length}; recorded: property {f.property}: {f.message} after all {schedule.length} steps"
            mismatches := mismatches.push control
  IO.println s!"replays: {passed} schedules passed with the transition function, {failed} schedules failed under their controls"
  return mismatches.toList

def failReplays (mismatches : List String) : IO Unit := do
  unless mismatches.isEmpty do
    throw <| IO.userError s!"replays that did not end as recorded: {String.intercalate "; " mismatches}"

/-!
Serial route-backed frontier candidate, isolated from the original search entry points.
-/
namespace RouteFrontier

structure Open where
  paths : Nat
  parent : UInt64
  route : ByteArray

abbrev Layer := Std.HashMap MemoKey Open

def insert (layer : Layer) (key : MemoKey) (paths : Nat) (parent : UInt64) (route : ByteArray) : Layer × Bool :=
  if layer.contains key then
    (layer.modify key (fun known =>
      if routeBefore route known.route then {paths := known.paths + paths, parent, route}
      else {known with paths := known.paths + paths}), false)
  else (layer.insert key {paths, parent, route}, true)

def readRouteIndex (route : ByteArray) (pos : Nat) : Except String (Nat × Nat) := do
  if pos ≥ route.size then throw s!"missing route index at byte {pos}"
  let byte := route.get! pos
  if byte < 255 then return (byte.toNat, pos + 1)
  if pos + 9 > route.size then throw s!"truncated extended route index at byte {pos}"
  let index := (List.range 8).foldl (fun n k => n * 256 + (route.get! (pos + 1 + k)).toNat) 0
  if index < 255 then throw s!"noncanonical extended route index at byte {pos}"
  return (index, pos + 9)

def reconstruct (sys : System) (impl : Impl) (key : MemoKey) (rank : Nat) (entry : Open)
    (withTrace : Bool := true) : Except String (List Step × State) := do
  let mut state := initial sys
  let mut parent := state.fingerprint
  let mut pos := 0
  let mut steps : Array Step := #[]
  while pos < entry.route.size do
    let (index, after) ← readRouteIndex entry.route pos
    -- checkState discards both incoming observations before it generates the ordered moves.
    let source := {state with log := #[], secondNames := 0}
    let moves ← match movesOf sys impl source with
      | .ok moves => pure moves
      | .error v => throw s!"route movesOf failed at byte {pos}: property {v.property}: {v.message}"
    let some (step, next) := moves[index]? |
      throw s!"route index {index} is out of range {moves.size} at byte {pos}"
    unless next.rank > source.rank do throw s!"route move does not raise rank at byte {pos}"
    unless next.prune == sys.prune do throw s!"route move changed prune at byte {pos}"
    parent := source.fingerprint
    state := {next with log := #[]}
    if withTrace then steps := steps.push step
    pos := after
  unless state.memoKey == key do throw "route endpoint has another full memo key"
  unless state.rank == rank do throw s!"route endpoint rank {state.rank} differs from {rank}"
  unless parent == entry.parent do throw "route endpoint has another parent fingerprint"
  unless state.prune == sys.prune do throw "route endpoint changed prune"
  return (steps.toList, state)

def replayViolation (sys : System) (impl : Impl) (decodeCheck : Bool) (key : MemoKey)
    (rank : Nat) (entry : Open) (violation : Violation) (step? : Option Step) :
    IO (Except String Counterexample) := do
  let (steps, state) ← match reconstruct sys impl key rank entry with
    | .error message => return .error message
    | .ok result => pure result
  match ← checkState sys impl decodeCheck true state key {} none with
  | .error (found, found?) =>
    if found.property == violation.property && found.message == violation.message && found? == step? then
      return .ok {violation := found, trace := steps ++ found?.toList, state}
    return .error s!"route replay meets a different property/message/optional-Step: {reprStr found} {reprStr found?}"
  | .ok _ => return .error "route replay does not meet the violation again"

def exploreLayered (sys : System) (impl : Impl) (decodeCheck : Bool) (pulse? : Option (IO.Ref Stats)) :
    IO (Except Counterexample Stats) := do
  let first := initial sys
  let start := first.rank
  let mut layers : Array Layer := (Array.replicate (start + 1) ({} : Layer)).set! start
    (({} : Layer).insert first.memoKey {paths := 1, parent := first.fingerprint, route := .empty})
  let mut stats : Stats := {}
  let mut paths := 0
  let mut held := 1
  let mut peak := 1
  let mut sizes : Array (Nat × Nat) := #[]
  let mut rank := start
  while rank < layers.size do
    let layer := layers[rank]!
    layers := layers.set! rank {}
    unless layer.isEmpty do
      sizes := sizes.push (rank, layer.size)
      let mut largest := layers.foldl (fun n l => max n l.size) layer.size
      for (key, entry) in layer do
        let (_, state) ← IO.ofExcept (reconstruct sys impl key rank entry false)
        let figures : LayeredFigures :=
          {rank, ranksDone := sizes.size - 1, openStates := held, peakOpenStates := peak, largestOpenRank := largest}
        stats := {stats with layered? := some figures}
        match ← checkState sys impl decodeCheck true state key stats pulse? with
        | .error (violation, step?) =>
          printRanks sys impl stats.states peak sizes
          return .error (← IO.ofExcept (← replayViolation sys impl decodeCheck key rank entry violation step?))
        | .ok (moves, checked) =>
          stats := checked
          if moves.isEmpty then paths := paths + entry.paths
          for i in [0:moves.size] do
            let some (_, next) := moves[i]? | throw <| IO.userError "route frontier move index missing"
            unless i < 18446744073709551616 do throw <| IO.userError "move index exceeds route encoding"
            let r := next.rank
            if r ≥ layers.size then layers := layers ++ Array.replicate (r + 1 - layers.size) ({} : Layer)
            let before := layers[r]!.size
            layers := layers.modify r fun layer =>
              (insert layer next.memoKey entry.paths state.fingerprint (pushIndex entry.route i)).1
            if layers[r]!.size > before then
              held := held + 1
              peak := max peak held
              largest := max largest layers[r]!.size
      held := held - layer.size
    rank := rank + 1
  printRanks sys impl stats.states peak sizes
  return .ok {stats with paths}

end RouteFrontier

/-!
Representation qualification on fixed schedules of the original systems; no system search is run.
-/
namespace RouteQualification

private def require (label : String) (condition : Bool) : IO Unit := do
  IO.println s!"routequal-comparison {label} matched={condition}"
  unless condition do throw <| IO.userError s!"routequal assertion failed: {label}"

private def rejected (label : String) (result : Except String α) : IO Unit := do
  match result with
  | .error message => IO.println s!"routequal-comparison {label} rejected=true reason={message}"
  | .ok _ => throw <| IO.userError s!"routequal accepted invalid input: {label}"

private def liftResult (result : Except String α) : IO α :=
  IO.ofExcept result

structure TableObservation where
  logical : Array Nat
  rest : Array Nat
  reservations : Array (Nat × Nat)
  records : List (Nat × WorkRecord Nat)
  live : Array (Nat × List Nat)
  joins : List (Nat × Join Nat)
  kept : List (Nat × List (Target Nat Nat))
  keptLinks : List (Nat × List Nat)
  holders : List (Nat × List (Nat × Nat) × List (Nat × Nat))
  keyHolders : Array (Nat × List Nat)
  jobRecords : List (Nat × List Nat)
  index : Array Nat
  deriving BEq, Repr

private def indexObservation (index : JoinIndex Nat) : Array Nat :=
  let out := pushSets #[index.through] index.byKey.toArray
  let out := pushSets out index.byTarget.toArray
  let out := pushSets out index.byScope.toArray
  let out := pushSets out index.byOwner.toArray
  index.untasked.toList.foldl (·.push ·) (out.push index.untasked.size)

private def tableObservation (t : ModelTable) : TableObservation := {
  logical := encodeTable t
  rest := encodeRest t
  reservations := t.reservations.toArray
  records := t.records.toList
  live := t.live.toArray
  joins := t.joins.toList
  kept := t.kept.toList
  keptLinks := t.keptLinks.toList
  holders := t.holders.toList.map fun (id, hs) => (id, hs.links, hs.members.toList)
  keyHolders := t.keyHolders.toArray.map fun (key, ids) => (key, ids.toList)
  jobRecords := t.jobRecords.toList
  index := indexObservation t.index
}

structure RuntimeObservation where
  outcome : List Nat
  table : TableObservation
  writes : Array Nat
  keyBuckets : Array (List Nat)
  tokenBuckets : Array (List Nat)
  deriving BEq, Repr

private def bucketNames (buckets : Array (IO.Ref (List (Nat × α)))) : BaseIO (Array (List Nat)) :=
  buckets.mapM fun bucket => do return (← bucket.get).map (·.1)

private def observeRuntime (outcome : List Nat) (writes : Array Nat)
    (cells : CellTable Nat Nat Unit) : BaseIO RuntimeObservation := do
  return {outcome, writes, table := tableObservation (← cells.toTable),
          keyBuckets := ← bucketNames cells.keys.buckets, tokenBuckets := ← bucketNames cells.tokens.buckets}

structure AppliedObservation where
  name : String
  before : TableObservation
  after : TableObservation
  outcome : List Nat
  runtime : RuntimeObservation
  deriving BEq, Repr

private def observeApplied (impl : Impl) (a : Applied) : IO AppliedObservation := do
  let ((outcome, writes), cells) ←
    ((a.runtime.run (Array.replicate setters.size 0)).run impl.rehashLosesKey).run (← runtimeCells a.before)
  let table ← cells.toTable
  require s!"applied-{a.name}-pure-runtime-differential" (divergence a.outcome a.after outcome table).isNone
  return {name := a.name, before := tableObservation a.before, after := tableObservation a.after,
          outcome := a.outcome, runtime := ← observeRuntime outcome writes cells}

private def compareTables (label : String) (a b : State) : IO Unit := do
  require s!"{label}-full-key-bytes" (a.memoKey.bytes == b.memoKey.bytes)
  require s!"{label}-prune-false" (!a.prune && !b.prune)
  require s!"{label}-logical-table" (encodeTable a.table == encodeTable b.table)
  require s!"{label}-table-rest" (encodeRest a.table == encodeRest b.table)
  require s!"{label}-concrete-table-iteration" (tableObservation a.table == tableObservation b.table)
  require s!"{label}-incoming-log-cleared" (a.log.isEmpty && b.log.isEmpty)
  require s!"{label}-incoming-secondNames" (a.secondNames == b.secondNames)
  let ac ← runtimeCells a.table
  let bc ← runtimeCells b.table
  require s!"{label}-ofTable-bucket-order-and-roundtrip"
    ((← observeRuntime [] #[] ac) == (← observeRuntime [] #[] bc))

private def violationIs (a : Violation) (stepA : Option Step) (b : Violation) (stepB : Option Step) : Bool :=
  a.property == b.property && a.message == b.message && stepA == stepB

private def compareExpansion (label : String) (sys : System) (impl : Impl) (a b : State) : IO Unit := do
  compareTables label a b
  let reference ← checkState sys impl false true a a.memoKey {} none
  let candidate ← checkState sys impl false true b b.memoKey {} none
  match reference, candidate with
  | .error (v, step?), .error (w, other?) =>
    require s!"{label}-exact-violation" (violationIs v step? w other?)
    IO.println s!"routequal-violation {label} property={v.property} message={v.message} step={reprStr step?}"
  | .ok (am, ast), .ok (bm, bst) =>
    require s!"{label}-ordered-successor-Steps" (am.map (·.1) == bm.map (·.1))
    require s!"{label}-ordered-successor-keys" (am.map (·.2.memoKey.bytes) == bm.map (·.2.memoKey.bytes))
    require s!"{label}-ordered-successor-secondNames" (am.map (·.2.secondNames) == bm.map (·.2.secondNames))
    require s!"{label}-checkState-counts-writes-secondNames"
      ((ast.states, ast.transitions, ast.completeEnds, ast.stuckEnds, ast.compared, ast.writes, ast.secondNames) ==
       (bst.states, bst.transitions, bst.completeEnds, bst.stuckEnds, bst.compared, bst.writes, bst.secondNames))
    for i in [0:am.size] do
      let some (_, an) := am[i]? | throw <| IO.userError "reference successor absent"
      let some (_, bn) := bm[i]? | throw <| IO.userError "candidate successor absent"
      require s!"{label}-successor-{i}-concrete-table" (tableObservation an.table == tableObservation bn.table)
      require s!"{label}-successor-{i}-applied-count" (an.log.size == bn.log.size)
      for j in [0:an.log.size] do
        let some aa := an.log[j]? | throw <| IO.userError "reference Applied absent"
        let some ba := bn.log[j]? | throw <| IO.userError "candidate Applied absent"
        let ao ← observeApplied impl aa
        let bo ← observeApplied impl ba
        require s!"{label}-successor-{i}-applied-{j}-ordered-runtime-observation" (ao == bo)
        IO.println s!"routequal-runtime {label} move={i} applied={j} observation={reprStr ao}"
    IO.println s!"routequal-expansion {label} moves={am.size} compared={ast.compared} writes={reprStr ast.writes} secondNames={ast.secondNames}"
  | _, _ => throw <| IO.userError s!"routequal expansion outcome differs: {label}"

structure ReferencePath where
  points : Array Opened
  steps : List Step
  stats : Stats

private def follow (sys : System) (impl : Impl) (schedule : List Step) : IO ReferencePath := do
  let first := initial sys
  let mut s := first
  let mut route := ByteArray.empty
  let mut points : Array Opened := #[{state := first, paths := 1, parent := first.fingerprint, route}]
  let mut stats : Stats := {}
  for step in schedule do
    let (moves, checked) ← match ← checkState sys impl false true s s.memoKey stats none with
      | .error (v, step?) => throw <| IO.userError s!"fixed schedule stopped before {reprStr step}: {reprStr v} {reprStr step?}"
      | .ok result => pure result
    let enabled := moves.filter (·.1 == step)
    unless enabled.size == 1 do throw <| IO.userError s!"fixed Step is not uniquely enabled: {reprStr step}"
    let some i := moves.findIdx? (·.1 == step) | throw <| IO.userError "fixed Step index missing"
    unless i < 18446744073709551616 do throw <| IO.userError "fixed move index exceeds route encoding"
    route := pushIndex route i
    let some (_, next) := moves[i]? | throw <| IO.userError "fixed Step successor missing"
    points := points.push {state := {next with log := #[]}, paths := 1, parent := s.fingerprint, route}
    s := next
    stats := checked
  return {points, steps := schedule, stats}

private def referenceInsert (layer : Layer) (key : MemoKey) (made : Opened) : Layer :=
  if layer.contains key then
    layer.modify key fun known =>
      if routeBefore made.route known.route then {made with paths := known.paths + made.paths}
      else {known with paths := known.paths + made.paths}
  else layer.insert key made

private def reconstructed (label : String) (sys : System) (impl : Impl) (key : MemoKey)
    (rank : Nat) (entry : RouteFrontier.Open) : IO (List Step × State) := do
  let began ← IO.monoNanosNow
  let result := RouteFrontier.reconstruct sys impl key rank entry
  let answer ← liftResult result
  IO.println s!"routequal-reconstruction {label} nanos={(← IO.monoNanosNow) - began} routeBytes={entry.route.size}"
  return answer

private def compareStored (label : String) (sys : System) (impl : Impl) (reference : Opened) : IO Unit := do
  let key := reference.state.memoKey
  let (layer, fresh) := RouteFrontier.insert ({} : RouteFrontier.Layer) key
    reference.paths reference.parent reference.route
  require s!"{label}-new-key" fresh
  let some entry := layer[key]? | throw <| IO.userError "candidate insertion lost key"
  let (_, state) ← reconstructed label sys impl key reference.state.rank entry
  compareExpansion label sys impl reference.state state

private def mergeFixture (sys : System) : IO Unit := do
  let read0 : Step := ⟨0, 0, .read⟩
  let read1 : Step := ⟨1, 0, .read⟩
  let a ← follow sys repaired [read0, read1]
  let b ← follow sys repaired [read1, read0]
  let some early := a.points[2]? | throw <| IO.userError "early fixed endpoint absent"
  let some late := b.points[2]? | throw <| IO.userError "late fixed endpoint absent"
  require "merge-real-distinct-routes" (early.route != late.route)
  require "merge-earlier-route-order" (routeBefore early.route late.route)
  require "merge-genuine-equal-key" (early.state.memoKey.bytes == late.state.memoKey.bytes)
  require "merge-real-distinct-parent-fingerprints" (early.parent != late.parent)
  let key := early.state.memoKey
  let later := {late with paths := 18446744073709551633}
  let earlier := {early with paths := 23}
  let mut full := referenceInsert {} key later
  let (candidate, fresh) := RouteFrontier.insert {} key later.paths later.parent later.route
  require "merge-later-first-is-new" fresh
  let some first := candidate[key]? | throw <| IO.userError "later candidate absent"
  require "merge-later-first-metadata" (first.route == later.route && first.parent == later.parent && first.paths == later.paths)
  let (firstTrace, firstState) ← reconstructed "merge-later-first" sys repaired key late.state.rank first
  require "merge-later-first-trace" (firstTrace == b.steps)
  compareExpansion "merge-later-first" sys repaired later.state firstState
  full := referenceInsert full key earlier
  let (candidate, fresh) := RouteFrontier.insert candidate key earlier.paths earlier.parent earlier.route
  require "merge-earlier-arrival-is-duplicate" (!fresh && candidate.size == 1)
  let some replaced := candidate[key]? | throw <| IO.userError "replaced candidate absent"
  require "merge-earlier-route-replaced" (replaced.route == earlier.route && replaced.route != first.route)
  require "merge-earlier-parent-replaced" (replaced.parent == earlier.parent && replaced.parent != first.parent)
  require "merge-Nat-over-UInt64-sum" (replaced.paths == 18446744073709551656)
  full := referenceInsert full key {late with paths := 5}
  let (candidate, fresh) := RouteFrontier.insert candidate key 5 late.parent late.route
  require "merge-repeat-duplicate-counted" (!fresh && candidate.size == 1)
  let some entry := candidate[key]? | throw <| IO.userError "final candidate absent"
  let some expected := full[key]? | throw <| IO.userError "full-State reference absent"
  require "merge-reference-selects-earlier-independently"
    (expected.route == early.route && expected.parent == early.parent && expected.paths == 18446744073709551661)
  require "merge-final-parent-route-count"
    (entry.route == expected.route && entry.parent == expected.parent && entry.paths == expected.paths)
  let (steps, state) ← reconstructed "merge-final" sys repaired key expected.state.rank entry
  require "merge-final-exact-trace" (steps == a.steps)
  compareExpansion "merge-final" sys repaired expected.state state
  IO.println s!"routequal-merge earlyParent={early.parent} lateParent={late.parent} paths={entry.paths} earlyRoute={reprStr early.route.data} lateRoute={reprStr late.route.data}"
  rejected "reconstruction-truncated-index" <| RouteFrontier.reconstruct sys repaired key early.state.rank
    {entry with route := ByteArray.empty.push 255}
  rejected "reconstruction-out-of-range-index" <| RouteFrontier.reconstruct sys repaired key early.state.rank
    {entry with route := ByteArray.empty.push 254}
  rejected "reconstruction-noncanonical-index" <| RouteFrontier.reconstruct sys repaired key early.state.rank
    {entry with route := ⟨#[255, 0, 0, 0, 0, 0, 0, 0, 0]⟩}
  rejected "reconstruction-wrong-key" <| RouteFrontier.reconstruct sys repaired (initial sys).memoKey early.state.rank entry
  rejected "reconstruction-wrong-rank" <| RouteFrontier.reconstruct sys repaired key (early.state.rank + 1) entry
  rejected "reconstruction-wrong-parent" <| RouteFrontier.reconstruct sys repaired key early.state.rank
    {entry with parent := entry.parent ^^^ 1}

private def historyFixture (sys : System) (pulse : IO.Ref Stats) : IO Unit := do
  let rows := replayCases.filter (·.system == sys.name)
  require "history-single-saved-schedule" (rows.length == 1)
  let some row := rows.head? | throw <| IO.userError "KeptOwn saved schedule absent"
  let schedule := row.schedule.map fun (actor, kind, pc) => ({actor, kind, pc} : Step)
  let reference ← follow sys repaired schedule
  require "history-all-reference-states-prune-false" (reference.points.all fun p => !p.state.prune)
  require "history-kept-edge-actually-observed" (reference.points.any fun p =>
    p.state.table.kept.toList.any fun (_, targets) => targets.contains (.key 1))
  require "history-revival-actually-observed" (reference.points.any fun p => p.state.records.any (·.lives > 0))
  require "history-earlier-life-trail-retained-after-revival" (reference.points.any fun p =>
    p.state.trail.any fun e => p.state.records[e.source]?.any fun r => e.life < r.lives)
  require "history-holder-row-actually-observed" (reference.points.any fun p => p.state.holdRows.contains (1, 0))
  let some final := reference.points.back? | throw <| IO.userError "KeptOwn endpoint absent"
  require "history-final-record0-revived" (final.state.records[0]?.any fun r => r.key == 0 && r.lives > 0)
  require "history-final-H-hold-rejected" (final.state.cells[3]?.any (·.phase == 7))
  require "history-final-old-C-edge-kept" (final.state.table.kept.toList.any fun (_, targets) => targets.contains (.key 1))
  for (point, i) in reference.points.toList.zipIdx do
    compareStored s!"KeptOwn-prefix-{i}" sys repaired point
  pulse.set reference.stats
  IO.println s!"routequal-history fixedSteps={schedule.length} retainedReferenceStates={reference.points.size} candidateSideCache=false"

private def controlSchedule : List Step :=
  ([(0, 0, .read), (1, 0, .read), (1, 0, .miss), (0, 0, .miss),
   (0, 1, .creating), (3, 0, .read), (1, 1, .creating), (1, 1, .creating),
   (3, 0, .miss), (1, 1, .creating), (6, 0, .read), (6, 0, .miss),
   (1, 11, .read), (1, 12, .counter), (6, 0, .drain), (6, 0, .joinCons),
   (6, 0, .joinScan), (3, 0, .edge), (0, 1, .creating), (6, 0, .promise),
   (1, 2, .read), (1, 2, .done), (1, 4, .read), (1, 5, .read),
   (1, 6, .read), (1, 8, .read), (1, 12, .read), (1, 21, .read),
   (1, 13, .read), (1, 15, .read), (1, 16, .read)] : List (Nat × Nat × PC)).map
     fun (actor, kind, pc) => {actor, kind, pc}

private def violationFixture (pulse : IO.Ref Stats) : IO Unit := do
  let systems := fixed.filter (·.name == "holdReadMark")
  require "violation-single-original-system" (systems.size == 1)
  let some sys := systems[0]? | throw <| IO.userError "holdReadMark absent"
  let choices := controls.filter fun (impl, system, properties) =>
    impl.name == "markReadBeforeAdmit" && system == sys.name && properties.contains 3
  require "violation-single-original-control" (choices.size == 1)
  let some (impl, _) := choices[0]? | throw <| IO.userError "designated control absent"
  let impl := {impl with propertyOnly := some 3}
  require "violation-original-prune-false" (!sys.prune)
  let reference ← follow sys impl controlSchedule
  require "violation-recorded-trace-length" (reference.steps.length == 31)
  for (point, i) in reference.points.toList.zipIdx do compareStored s!"control-prefix-{i}" sys impl point
  let some endpoint := reference.points.back? | throw <| IO.userError "control endpoint absent"
  let key := endpoint.state.memoKey
  let found ← checkState sys impl false true endpoint.state key {} none
  let (violation, step?) ← match found with
    | .error pair => pure pair
    | .ok _ => throw <| IO.userError "recorded genuine property-3 witness did not fail"
  require "violation-exact-recorded-property-message-Step"
    (violation.property == 3 && violation.message == "a closing join or fetch missed its live join cycle" && step?.isNone)
  let (layer, _) := RouteFrontier.insert {} key 1 endpoint.parent endpoint.route
  let some entry := layer[key]? | throw <| IO.userError "control frontier entry absent"
  let replayed ← liftResult (← RouteFrontier.replayViolation sys impl false key endpoint.state.rank entry violation step?)
  require "violation-exact-replayed-trace" (replayed.trace == reference.steps ++ step?.toList)
  compareTables "violation-replayed-state" endpoint.state replayed.state
  require "violation-exact-replayed-property-message"
    (replayed.violation.property == violation.property && replayed.violation.message == violation.message)
  rejected "violation-reject-wrong-property" (← RouteFrontier.replayViolation sys impl false key endpoint.state.rank entry
    {violation with property := 5} step?)
  rejected "violation-reject-wrong-message" (← RouteFrontier.replayViolation sys impl false key endpoint.state.rank entry
    {violation with message := violation.message ++ " not the recorded message"} step?)
  rejected "violation-reject-wrong-optional-Step" (← RouteFrontier.replayViolation sys impl false key endpoint.state.rank entry
    violation (some ⟨0, 0, .read⟩))
  rejected "violation-reject-broken-route" (← RouteFrontier.replayViolation sys impl false key endpoint.state.rank
    {entry with route := ByteArray.empty.push 255} violation step?)
  IO.println s!"routequal-exact-violation property={violation.property} message={violation.message} optionalStep={reprStr step?} trace={reprStr replayed.trace}"
  pulse.set reference.stats

def run (pulse : IO.Ref Stats) : IO Unit := do
  let systems := fixed.filter (·.name == "holdCloseKeptOwn")
  require "fixture-single-original-KeptOwn" (systems.size == 1)
  let some sys := systems[0]? | throw <| IO.userError "original KeptOwn absent"
  require "fixture-unmodified-family-config" (!sys.prune && !sys.splitCheck && repaired.propertyOnly.isNone)
  mergeFixture sys
  historyFixture sys pulse
  violationFixture pulse

end RouteQualification

def main : IO Unit := do
  let start ← IO.monoMsNow
  IO.println s!"routequal-entry mode=fixed-routes scope=representation-qualification original-system-coverage=false executableStartMonoMs={start}"
  IO.println "required-input-pins source-cut=962f2b9574e95ec25ad0ef4ccc6fc2abb4454598 stack-sha256=09c60f5df6ae60209202383c36c31029669d119f6840e62614c7a5fb952014d2 runtime-v8-patch-sha256=f3fc4d8258cc5fdc896a4f26523a631ccc02e112b39b3b171e3ca2e5ddf58817 model-v8-patch-sha256=55b189bfd6abdf1f2044bf6c5bb259b9bb327633a962f6f1b62503336ab792bb baseline-gitblob=1c6bdec31a955a42cc7b2fa7e079f1b4369521e3"
  IO.println "required-toolchain name=v4.36-machcsl-r24 commit=2a14131aee4428ebb5fa4265d3249ddd21b29f72 archive-sha256=10eae74a681e6349d2ac039cbee698002a3c8582449f9b6c405b7770f6e038b3 external-runner=0c48ff1c7e60b08a572eb72925b09e78d2f3e044"
  unless (← IO.getEnv "STORE_ONCE_MODEL_ROUTEQUAL") == some "fixed-routes" do
    IO.println "routequal-terminal reason=rejected-configuration complete=false whole-issue-pass=false"
    (← IO.getStdout).flush
    throw <| IO.userError "STORE_ONCE_MODEL_ROUTEQUAL must be exactly fixed-routes"
  for name in ["STORE_ONCE_MODEL_QUALIFY", "STORE_ONCE_MODEL_FULL", "STORE_ONCE_MODEL_TWO_BOUND",
      "STORE_ONCE_MODEL_BOUND", "STORE_ONCE_MODEL_SHARD", "STORE_ONCE_MODEL_SET_ASIDE",
      "STORE_ONCE_MODEL_RUN", "STORE_ONCE_MODEL_REPLAY", "STORE_ONCE_MODEL_COUNT_LIMBS",
      "STORE_ONCE_MODEL_TRACE_SYSTEMS", "STORE_ONCE_MODEL_DECODE_CHECK", "STORE_ONCE_MODEL_RANK_CHECK",
      "STORE_ONCE_MODEL_SEARCH", "STORE_ONCE_MODEL_TASKS", "STORE_ONCE_MODEL_SYSTEMS"] ++ loweringSettings do
    if (← IO.getEnv name).isSome then
      IO.println s!"routequal-terminal reason=rejected-configuration setting={name} complete=false whole-issue-pass=false"
      (← IO.getStdout).flush
      throw <| IO.userError s!"{name} must be unset for fixed-route representation qualification"
  IO.println "routequal-options search=none search-threads=1 rankCheck=true decodeCheck=false bound=none global-checks=not-run replay-battery=not-run fixed-systems=holdCloseKeptOwn,holdReadMark"
  IO.println "routequal-counts merge-weights=storage-fixture-only not-enumerated-paths=true timings=observations-only"
  let progress ← IO.mkRef ({} : Totals)
  let pulse ← IO.mkRef ({} : Stats)
  let charge ← IO.mkRef ((0, 0) : Nat × Nat)
  let done ← IO.mkRef false
  let reporter ← IO.asTask (prio := .dedicated) <|
    monitor start 1 1 "routequal-fixed-representation" #[progress] #[pulse] charge done start
  try
    RouteQualification.run pulse
  finally
    done.set true
    IO.ofExcept (← IO.wait reporter)
  let (observedChargeHigh, observedLimit) ← charge.get
  IO.println s!"routequal-terminal reason=fixed-route-comparisons-returned complete=true scope=representation-qualification original-system-coverage=false whole-issue-pass=false executableElapsedMs={(← IO.monoMsNow) - start} observedChargeHighBytes={observedChargeHigh} observedLimitBytes={observedLimit}"
  (← IO.getStdout).flush
