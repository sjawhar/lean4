import Lake

/-!
LINUX-3839: drives the build store's runtime (`StoreReservations`) through its API, in orders that no
lakefile can force (Lake's job constructors hold a share of their record across a hold and its entry,
so their holds never find the record's work ended) and on routes that the store's model does not have
(snapshot edges). The script `lifeApi` checks the life rule's runtime parts:
* `presentWork`: the `jobEnded` reader counts a record only while work of its present life runs.
* `holdWhileWorkRuns`: a hold while that work runs puts its links in the present life; nothing moves.
* `keptThenMoved`: a hold after that work ended keeps its links, and the holder's entry, which revives
  the record, moves them into the revived life.
* `cycleBeforeEntry`: a hold that closes a cycle while the work runs is rejected by its own search,
  before its entry takes a share.
* `cycleAfterMove`: a hold after the work ended, while a join counts, is rejected by the check in the
  holder's own section after its entry, which also gives its share back.
* `stackSameLife`, `stackLaterLife`: an owner's stack key counts while its record is in the life that
  reserved the next key, and not after that life ended and a lease revived the record.
* `wrongInputs`: a token of no task of this build, and a context outside every record.
* `snapshotThroughBind`: a snapshot hit of a bind task's job reaches the inner job that the bind
  publishes later, so the check of that inner job reports the cycle through the snapshot.
* `keptLinkHold`: a hold of a task whose links its record's ended life kept makes them count again
  through the hold, so its check runs, though every record above the holder is the held task's own.
* `olderAttempt`: an edge into a key reaches every record of the key whose work runs, so a cycle
  passes a failed attempt's running task while the key's newer record has ended.
* `admittedHoldEpoch`: a hold through the open gate makes a task that a check found not counting
  count again, so a later join's check counts that task's edge.
* `holdForeignCycle`: a hold's check leaves a cycle that passes none of its links, here one through
  another fetch's edge whose own check has not run, to that check.
* `holdThroughPending`: a hold's check counts another fetch's pending edge, so it reports a cycle
  through its own link and that edge, and leaves the edge's mark alone.
* `holdOwnEdge`: a hold of a task that has ended while its record's job, whose token it is, still runs
  leaves a cycle through that task's edge, which the job keeps counting, to the fetch that closes it.
* `entrantOnlyRecord`: a search does not visit a record whose only share is an entrant's that waits
  for its settle.
* `manyKeys`: reserves past a rehash of the table's key cells and past its first chunk of record
  cells; every key still finds its own record, with its work, and no two records share an id.
* `scheduleB`: a revival does not bring back the record's job closure of the life that set it.
* `rootStackKey`: a root join's stack keys other than its joined key count through no record's work.
* `startRecord`, `s8Closure`, `s8Inner`, `s8Snapshot`, `newSnapRace`, `faKept`: a hold's check runs where
  the hold makes an edge count from a key (also through a record's job closure), from a live snapshot or
  from a join's joined record that it did not count from, and refuses through what the hold made count;
  `newSnapRace` takes the three orders of a snapshot hit and a hold that the API can force.
* `creationSplice`, `joinScanSplice`, `joinSecondSplice`, `publishFirstWalk`: the fetch's check, a join's
  own scan, joinM's second check and publishJob's check name the node-simple cycle of the walk that they
  judged, through what they checked; a key repeats where that cycle passes two nodes of it.
* `chainTokenNode`: the search for a new step of a join's chain passes a task's node that a hold entered,
  though that task's record's key is inside the step.
* `missedPerElement`: the search for one element that a hold made count does not skip the nodes where
  another element's search met nothing.
* `sameLifeSplice`: a fetch's check names the cycle of the table's nodes that it judged when that cycle passes a
  task's creation node and its record's node in one life.
* `r3aRevert`: an inner job's hold makes a key a new closer of a join through a holder above the bind task, so its
  check runs and refuses, though every edge below already counted from that key.
* `sharedHolderStep`: a hold's link that gives its holder's record no step that another counting link of that record
  did not give counts as nothing that the hold made count, so its check leaves a covered cycle through it alone.
* `sharedEdgeStep`, `keptEdgeGoal`: a revived task's edge, read at its record's node, is new only where no other edge
  of that node gave the same step, and only that node meets it; so a hold leaves a covered cycle through an older edge
  of the same record and target, or through another life's kept edge, alone.
* `innerHolderNode`: a name that a hold's check gives passes a holder's node once, also where the walk entered that
  holder by a hold and the join's chain passes it again.
* `emptyStamps`, through the test's `join` (Lake's stacks always hold the owner's key): a join whose stack holds no
  key of its owner's record or that record's parents stamps none of its stack keys, so none of them counts.
* `pendingPairStep`: a revived task's edge is new at its record's node even where another fetch's pending edge gives
  the same step, since that fetch's own check drops only its own edge; so the hold refuses the cycle through it.
* `revivedPairToken`: one (d) element stands for every edge of a record node into one target, so the search meets it
  through whichever revived task's edge the node lists first, and the name prefers the cycle that passes it.
* `droppedEntry`: rule 1 also walks up from the record of a revived task's edge whose (d) step a settled edge of the
  same record and target covers, so a hold whose other new steps are new from no entry point still runs its check.

The separate script `lifeApiRow22` checks a same-record hold in a later life whose task already counts through another
holder and has a kept edge but no kept links.
-/

open Lake DSL

package storeOnceLifeApi

def keyA : BuildKey := .module `A
def keyB : BuildKey := .module `B
def keyC : BuildKey := .module `C
def keyK : BuildKey := .module `K
def keyY : BuildKey := .module `Y
def keyD : BuildKey := .module `D
def keyG : BuildKey := .module `G
def keyL : BuildKey := .module `L
def keyR : BuildKey := .module `R
def keyW : BuildKey := .module `W
def keyX : BuildKey := .module `X
def keyZ : BuildKey := .module `Z
def keyF : BuildKey := .module `F
def keyH : BuildKey := .module `H
def keyI : BuildKey := .module `I
def keyM : BuildKey := .module `M
def keyO : BuildKey := .module `O
def keyQ : BuildKey := .module `Q
def keyT : BuildKey := .module `T
def keyE : BuildKey := .module `E
def keyN : BuildKey := .module `N
def keyP : BuildKey := .module `P
def key0 : BuildKey := .module `K0
def key1 : BuildKey := .module `K1
def key2 : BuildKey := .module `K2
def key3 : BuildKey := .module `K3
def key4 : BuildKey := .module `K4

/-- Prints one check of the case `label` and counts it in `tally` (passed, failed). -/
def expect (tally : IO.Ref (Nat × Nat)) (label name : String) (ok : Bool) : IO Unit := do
  tally.modify fun (passed, failed) => if ok then (passed + 1, failed) else (passed, failed + 1)
  IO.println s!"{if ok then "ok  " else "FAIL"} {label}: {name}"

/-- A reservation of `key` from `parent?`'s work, as `fetchOrReserve` makes it. -/
def reserve (res : StoreReservations) (key : BuildKey) (parent? : Option StoreWork := none) :
    IO StoreWork := do
  let fresh ← StoreWork.new 0 key
  let id? ← res.locked do
    let u ← StoreReservations.onTable (ReservationTable.reserveM (.of key) false (parent?.map (·.id)))
    let .reserved id := u.value | return none
    (← get).table.setWork id {fresh with id}
    return some id
  let some id := id? | throw <| IO.userError s!"{key} is already reserved"
  return {fresh with id}

/-- A request from `res`'s context for `key`, which another request reserved, as `fetchOrReserve` joins it. -/
def join (res : StoreReservations) (key : BuildKey) (stack : List BuildKey) :
    IO (Except (List BuildKey) Nat) := do
  let r? ← res.locked do
    let u ← StoreReservations.onTable (ReservationTable.reserveM (.of key) false (res.work?.map (·.id)))
    let .mustJoin reserved := u.value | return none
    res.close
    let some joined ← (← get).inLife? reserved | return none
    some <$> res.joinRecord key joined stack
  let some r := r? | throw <| IO.userError s!"{key} has no reservation to join"
  return r

def workEnded (res : StoreReservations) (w : StoreWork) : IO Bool :=
  res.locked do StoreReservations.jobEnded (← get) w.id

/-- The shares that `w`'s state word holds. -/
def shares (w : StoreWork) : IO Nat := return StoreWork.sharesOf (← w.state.get)

/-- `r`'s links, `holder`'s kept links and `r`'s life in the table, read after a section that closes. -/
def tableView (res : StoreReservations) (r holder : Nat) :
    IO (List (Nat × Nat) × Option (List Nat) × Option Nat) :=
  res.locked do
    res.close
    StoreReservations.onTable do
      let links ← ReservationTable.TableStore.links r
      let kept ← ReservationTable.TableStore.keptLinks? holder
      let life := (← ReservationTable.TableStore.record? r).map (·.life)
      return (links, kept, life)

def taskId : Option WorkToken → Nat
  | some (.task id) => id
  | _ => 0

/--
The record's creation returned no job and left without a settle: its life is still on, but no work of
it runs, as when a leaver's refused settle has not run yet.
-/
def endWork (w : StoreWork) : IO Unit := do
  w.creating.set false
  w.state.modify (· - 16)

def withWork (res : StoreReservations) (w : StoreWork) : StoreReservations :=
  {res with work? := some w}

/--
The failure of `w`'s creation as `fetchOrReserve` records it: the reservation goes, and the tasks that
the creation started keep running in its life.
-/
def failCreation (res : StoreReservations) (w : StoreWork) (key : BuildKey) : IO Unit := do
  res.locked do
    w.creating.set false
    res.install (← StoreReservations.onTable (ReservationTable.failM (.of key) w.id))
  res.leave w

/-- The end of `w`'s creation with no job, its reservation released as a publish releases it. -/
def completeCreation (res : StoreReservations) (w : StoreWork) (key : BuildKey) : IO Unit := do
  res.locked do
    StoreReservations.onTable (ReservationTable.completeM (.of key) w.id)
    w.creating.set false
  res.leave w

/-- A store hit of `key` from the context `ctx`, whose work is `source`, as `recordFetch` records it. -/
def hit (res ctx : StoreReservations) (source : StoreWork) (key : BuildKey) :
    IO (Option (List BuildKey)) :=
  res.recordEdge source fun mark => .key key ctx.scope mark

/-- The records of `key` in a life, read after a section that closes. -/
def liveRecords (res : StoreReservations) (key : BuildKey) : IO (List Nat) :=
  res.locked do
    res.close
    StoreReservations.onTable do return (← ReservationTable.TableStore.live? (.of key)).getD []

/-- Polls `w`'s state word until `p` holds of it; false after ten seconds. -/
def awaitWord (w : StoreWork) (p : Nat → Bool) : BaseIO Bool := do
  let start ← IO.monoMsNow
  while !p (← w.state.get) do
    if (← IO.monoMsNow) - start ≥ 10000 then return false
    IO.sleep 1
  return true

def presentWork (tally : IO.Ref (Nat × Nat)) : IO Unit := do
  let label := "presentWork"
  let res ← StoreReservations.new
  let wA ← reserve res keyA
  expect tally label "a running creation is work" !(← workEnded res wA)
  wA.creating.set false
  expect tally label "the creation's share is work after `creating` clears" !(← workEnded res wA)
  wA.state.modify (· - 16)
  expect tally label "no share and no job: ended, though the life is on" (← workEnded res wA)
  wA.state.set (16 + 1)
  expect tally label "an entrant waiting for its settle is no work of the life" (← workEnded res wA)
  wA.state.set (16 + 1 + 2)
  expect tally label "an entered share is work" !(← workEnded res wA)

def holdWhileWorkRuns (tally : IO.Ref (Nat × Nat)) : IO Unit := do
  let label := "holdWhileWorkRuns"
  let res ← StoreReservations.new
  let wB ← reserve res keyB
  let wA ← reserve res keyA
  let (_, tokT, _) ← (withWork res wB).withToken [] (enter := true)
  let (_, tokH, cycle?) ← (withWork res wA).withToken tokT.toList (enter := true)
  let (links, kept, life) ← tableView res wA.id (taskId tokH)
  expect tally label "no cycle" cycle?.isNone
  expect tally label "the links count with life 0"
    (links == [(taskId tokH, taskId tokT)] && kept.isNone && life == some 0)
  expect tally label "the entry took a share of life 0" ((← shares wA) == 2 && (← wA.life) == 0)

def keptThenMoved (tally : IO.Ref (Nat × Nat)) : IO Unit := do
  let label := "keptThenMoved"
  let res ← StoreReservations.new
  let wB ← reserve res keyB
  let wA ← reserve res keyA
  let (_, tokT, _) ← (withWork res wB).withToken [] (enter := true)
  endWork wA
  let (_, tokH, cycle?) ← (withWork res wA).withToken tokT.toList (enter := true)
  let (links, kept, life) ← tableView res wA.id (taskId tokH)
  expect tally label "no cycle" cycle?.isNone
  expect tally label "the entry revived the record into life 1" ((← wA.life) == 1 && life == some 1)
  expect tally label "the links moved into life 1" (links == [(taskId tokH, taskId tokT)] && kept.isNone)
  expect tally label "the holder's share is life 1's work" (!(← workEnded res wA) && (← shares wA) == 1)

/-- `t`, a task of `B`, joins `A`; then a task of `A` holds `t`, which closes the cycle `A → t → A`. -/
def holdCycle (tally : IO.Ref (Nat × Nat)) (label : String) (workEndedAtHold : Bool) :
    IO (StoreReservations × StoreWork × Option WorkToken × Option (List BuildKey)) := do
  let res ← StoreReservations.new
  let wB ← reserve res keyB
  let wA ← reserve res keyA
  let (resT, tokT, _) ← (withWork res wB).withToken [] (enter := true)
  let j ← join resT keyA [keyA, keyB]
  expect tally label "t's join of A is accepted" (j matches .ok _)
  if workEndedAtHold then endWork wA
  let (_, tokH, cycle?) ← (withWork res wA).withToken tokT.toList (enter := true)
  IO.println s!"     {label}: cycle {cycle?}"
  return (res, wA, tokH, cycle?)

def cycleBeforeEntry (tally : IO.Ref (Nat × Nat)) : IO Unit := do
  let label := "cycleBeforeEntry"
  let (res, wA, tokH, cycle?) ← holdCycle tally label false
  let (links, kept, _) ← tableView res wA.id (taskId tokH)
  expect tally label "the hold's own search rejects it" cycle?.isSome
  expect tally label "no entry: only the creation's share" ((← shares wA) == 1)
  expect tally label "the rejected links are gone" (links.isEmpty && kept.isNone)

def cycleAfterMove (tally : IO.Ref (Nat × Nat)) : IO Unit := do
  let label := "cycleAfterMove"
  let (res, wA, tokH, cycle?) ← holdCycle tally label true
  let (links, kept, life) ← tableView res wA.id (taskId tokH)
  expect tally label "the holder's own section after its entry rejects it" cycle?.isSome
  expect tally label "the entry's share is given back" ((← shares wA) == 0)
  expect tally label "the moved links are gone" (links.isEmpty && kept.isNone)
  expect tally label "the revived life ended with the share's release" ((← wA.life) == 2 && life == some 1)

/--
`C`'s task C2 joins `A`, and its edge into `A` counts while `C`'s creation runs. `A`'s creation reserves
`B`, whose task B1 joins `C` with the stack `[C, B, A]`. With `revive`, `A`'s life ends and a lease
revives it before B1's join.
-/
def stackLives (tally : IO.Ref (Nat × Nat)) (label : String) (revive : Bool) :
    IO (Except (List BuildKey) Nat) := do
  let res ← StoreReservations.new
  let wA ← reserve res keyA
  let wC ← reserve res keyC
  let (resC2, _, _) ← (withWork res wC).withToken [] (enter := true)
  let j1 ← join resC2 keyA [keyA, keyC]
  expect tally label "C2's join of A is accepted" (j1 matches .ok _)
  let wB ← reserve res keyB (parent? := some wA)
  let (resB1, _, _) ← (withWork res wB).withToken [] (enter := true)
  if revive then
    wA.creating.set false
    res.leave wA
    (withWork res wA).enterWork
    let (_, _, life) ← tableView res wA.id 0
    expect tally label "A's life ended and a lease revived it, whose work runs"
      ((← wA.life) == 1 && life == some 1 && !(← workEnded res wA))
  let j2 ← join resB1 keyC [keyC, keyB, keyA]
  if let .error cycle := j2 then IO.println s!"     {label}: cycle {cycle}"
  return j2

def stackSameLife (tally : IO.Ref (Nat × Nat)) : IO Unit := do
  let label := "stackSameLife"
  let j ← stackLives tally label false
  expect tally label "B1's join of C closes the cycle through A's stack key" (j matches .error _)

def stackLaterLife (tally : IO.Ref (Nat × Nat)) : IO Unit := do
  let label := "stackLaterLife"
  let j ← stackLives tally label true
  expect tally label "B1's join of C is accepted: A's stack key stands for its ended life" (j matches .ok _)

def wrongInputs (tally : IO.Ref (Nat × Nat)) : IO Unit := do
  let label := "wrongInputs"
  let res ← StoreReservations.new
  let wA ← reserve res keyA
  endWork wA
  let (_, tokH, cycle?) ← (withWork res wA).withToken [.task 999999] (enter := true)
  let (links, kept, _) ← tableView res wA.id (taskId tokH)
  expect tally label "a token of no task of this build is no hold" (cycle?.isNone && links.isEmpty && kept.isNone)
  expect tally label "the entry still revives and enters" ((← wA.life) == 1 && (← shares wA) == 1)
  let (_, token?, cycle?) ← res.withToken [.task 999999] (enter := true)
  expect tally label "outside every record: no token and no cycle" (token?.isNone && cycle?.isNone)

/--
K's bind task B starts I, a task of K that joins Y. Y's creation takes a snapshot hit of K's job, whose token
is B, while B's inner job is still unpublished; then B's callback returns I as its inner job. The snapshot
reaches only B's token closure, which reaches I only through B's link and inner job, so the cycle
`Y → B → I → Y` is the inner job's check's to report, as `storeOnceLatch`'s `snapshotThroughBind` shows at
Lake level.
-/
def snapshotThroughBind (tally : IO.Ref (Nat × Nat)) : IO Unit := do
  let label := "snapshotThroughBind"
  let res ← StoreReservations.new
  let wK ← reserve res keyK
  let wY ← reserve res keyY
  let (resB, tokB, _) ← (withWork res wK).withToken [] (enter := true)
  let (resI, tokI, _) ← resB.withToken [] (enter := true)
  let j ← join resI keyY [keyY, keyK]
  expect tally label "I's join of Y is accepted" (j matches .ok _)
  let done : IO.Promise (JobResult Unit) ← IO.Promise.new
  let task := done.result?.map (·.getD (Job.pure ()).task.get)
  let job : Job Unit := {Job.ofTask task with token? := tokB}
  let snap ← res.newSnap job.toOpaque
  let atSnapshot ← res.recordEdge wY fun mark => .snapshot snap .creation mark
  expect tally label "Y's snapshot hit closes nothing while B's inner job is unpublished" atSnapshot.isNone
  let cycle? ← resB.resolveInner tokI
  IO.println s!"     {label}: cycle {cycle?}"
  expect tally label "the check of B's inner job reports the cycle through Y's snapshot" cycle?.isSome
  done.resolve (Job.pure ()).task.get

/--
T, a task of C, joins D. H, a task of A, holds T, and X, a task of B, holds H. D's creation returns and
leaves its job task Dt running; T ends, then H, then A's life, which keeps H's link to T, while X keeps H
and T counting. Dt fetches A while A has no life, and a lease revives A. V, a task of A's new life, holds
H: through V's link and H's kept link, Dt's edge into A meets T's join of D. V's record is H's, so only
H's kept link makes V's hold check.
-/
def keptLinkHold (tally : IO.Ref (Nat × Nat)) : IO Unit := do
  let label := "keptLinkHold"
  let res ← StoreReservations.new
  let wA ← reserve res keyA
  let wB ← reserve res keyB
  let wC ← reserve res keyC
  let wD ← reserve res keyD
  let (resT, tokT, _) ← (withWork res wC).withToken [] (enter := true)
  let j ← join resT keyD [keyD, keyC]
  expect tally label "T's join of D is accepted" (j matches .ok _)
  let (resH, tokH, atH) ← (withWork res wA).withToken tokT.toList (enter := true)
  let (_, _, atX) ← (withWork res wB).withToken tokH.toList (enter := true)
  expect tally label "H's hold of T and X's hold of H close nothing" (atH.isNone && atX.isNone)
  let (resDt, _, _) ← (withWork res wD).withToken [] (enter := true)
  wD.creating.set false
  res.leave wD
  resT.finishWork
  resH.finishWork
  wA.creating.set false
  res.leave wA
  let (_, kept, life) ← tableView res wA.id (taskId tokH)
  expect tally label "A's life ended and kept H's link to T"
    (kept == some [taskId tokT] && life == some 0 && (← wA.life) == 1)
  let tEnded ← match resT.scope with
    | .task cell => cell.done.get
    | _ => pure false
  let tCounts := ((← res.token (taskId tokT)).map (·.live)).getD false
  expect tally label "T has ended and still counts through H and X" (tEnded && tCounts)
  let atEdge ← res.recordEdge wD fun mark => .key keyA resDt.scope mark
  expect tally label "Dt's edge into A closes nothing while A has no life" atEdge.isNone
  (withWork res wA).enterWork
  let (_, _, cycle?) ← (withWork res wA).withToken tokH.toList (enter := true)
  IO.println s!"     {label}: cycle {cycle?}"
  expect tally label "V's hold of H reports the cycle through H's kept link" cycle?.isSome

/--
K's first record K1 fails while its task J runs, and K's second record K2 ends. A's creation hits K, J hits W's stored
job, and W's task T joins A. The cycle `A → K → W → A` passes K1, which is not K's newest record, and no stack of the
join holds K, so only the visit of each record of K whose work runs finds it.
-/
def olderAttempt (tally : IO.Ref (Nat × Nat)) : IO Unit := do
  let label := "olderAttempt"
  let res ← StoreReservations.new
  let wK1 ← reserve res keyK
  let (resJ, _, _) ← (withWork res wK1).withToken [] (enter := true)
  failCreation res wK1 keyK
  let wK2 ← reserve res keyK
  completeCreation res wK2 keyK
  let wW ← reserve res keyW
  let (resT, _, _) ← (withWork res wW).withToken [] (enter := true)
  completeCreation res wW keyW
  let wA ← reserve res keyA
  let atA ← hit res (withWork res wA) wA keyK
  let atJ ← hit res resJ wK1 keyW
  expect tally label "A's hit of K and J's hit of W close nothing while no join counts"
    (atA.isNone && atJ.isNone)
  expect tally label "K2 has ended, and K1 is K's one record in a life" ((← liveRecords res keyK) == [wK1.id])
  let j ← join resT keyA [keyA, keyW]
  if let .error cycle := j then IO.println s!"     {label}: cycle {cycle}"
  expect tally label "T's join of A closes the cycle through K1's task J" (j matches .error _)

/--
U, a task of C, hits Y's stored job and ends, while another task of C keeps C's life. X's creation hits C. A root join
of X walks C's edges and finds U counting no more; the join ends and the gate opens. H, a task of R, then holds U
through the gate, and T, a task of Y, joins X: H's hold makes U's edge into Y count, which closes `X → C → Y → X`.
-/
def admittedHoldEpoch (tally : IO.Ref (Nat × Nat)) : IO Unit := do
  let label := "admittedHoldEpoch"
  let res ← StoreReservations.new
  let wY ← reserve res keyY
  let (resT, _, _) ← (withWork res wY).withToken [] (enter := true)
  let wC ← reserve res keyC
  let (resU, tokU, _) ← (withWork res wC).withToken [] (enter := true)
  let _ ← (withWork res wC).withToken [] (enter := true)
  let wX ← reserve res keyX
  let wR ← reserve res keyR
  let atU ← hit res resU wC keyY
  resU.finishWork
  completeCreation res wC keyC
  let atX ← hit res (withWork res wX) wX keyC
  expect tally label "U's hit of Y and X's hit of C close nothing while no join counts"
    (atU.isNone && atX.isNone)
  let j0 ← join res keyX [keyX]
  expect tally label "the root join of X is accepted" (j0 matches .ok _)
  if let .ok id := j0 then
    res.locked do res.install (← StoreReservations.onTable (ReservationTable.endJoinM id))
  expect tally label "the root join's end opens the gate" ((← res.liveJoins.get) == 0 && (← res.gate.get) == 0)
  let logged ← res.logLength
  let (_, _, atH) ← (withWork res wR).withToken tokU.toList (enter := true)
  expect tally label "H's hold of U passes the open gate" (atH.isNone && (← res.logLength) == logged + 1)
  let j ← join resT keyX [keyX, keyY]
  if let .error cycle := j then IO.println s!"     {label}: cycle {cycle}"
  expect tally label "T's join of X closes the cycle through U's edge, which H's hold makes count"
    (j matches .error _)

/--
T, a task of B, joins A. V, a task of A, has ended. A's creation conses an edge into B, as a store hit conses it before
its counter read, and that edge's own check has not run: the edge and T's join make the cycle `B → A → B`, which that
check reports. H, a task of L, then holds V; H's check meets that cycle, which passes none of H's links.
-/
def holdForeignCycle (tally : IO.Ref (Nat × Nat)) : IO Unit := do
  let label := "holdForeignCycle"
  let res ← StoreReservations.new
  let wA ← reserve res keyA
  let wB ← reserve res keyB
  let wL ← reserve res keyL
  let (resV, tokV, _) ← (withWork res wA).withToken [] (enter := true)
  resV.finishWork
  let (resT, _, _) ← (withWork res wB).withToken [] (enter := true)
  let j ← join resT keyA [keyA, keyB]
  expect tally label "T's join of A is accepted" (j matches .ok _)
  wA.addEdge (.key keyB .creation (← IO.mkRef (1 : UInt8)))
  let (_, _, cycle?) ← (withWork res wL).withToken tokV.toList (enter := true)
  IO.println s!"     {label}: cycle {cycle?}"
  expect tally label "H's hold is accepted: the cycle through A's unchecked edge passes none of its links"
    cycle?.isNone

/--
T, a task of B, joins A. A's creation conses an edge into L whose own check has not run. H, a task of L, then holds T,
so T's join counts from L. H's check counts the pending edge, so it reports `A → L`, which closes the cycle through
H's own link, to H, and it leaves the edge's mark for the edge's own check.
-/
def holdThroughPending (tally : IO.Ref (Nat × Nat)) : IO Unit := do
  let label := "holdThroughPending"
  let res ← StoreReservations.new
  let wA ← reserve res keyA
  let wB ← reserve res keyB
  let wL ← reserve res keyL
  let (resT, tokT, _) ← (withWork res wB).withToken [] (enter := true)
  let j ← join resT keyA [keyA, keyB]
  expect tally label "T's join of A is accepted" (j matches .ok _)
  let mark ← IO.mkRef (1 : UInt8)
  wA.addEdge (.key keyL .creation mark)
  let (_, _, cycle?) ← (withWork res wL).withToken tokT.toList (enter := true)
  IO.println s!"     {label}: cycle {cycle?}"
  expect tally label "H's hold reports the cycle through its link and A's pending edge" cycle?.isSome
  expect tally label "the hold's check leaves A's edge pending and unflagged" ((← mark.get) == 1)

/--
D, a task of A, hits K and ends while A's job, whose token is D, still runs, so D's edge into K counts
through that job. T, a task of K, joins R, and R's creation conses an edge into A whose own check has not
run: the cycle `R → A → K → R` passes D's edge and that edge. G, a task of A, then holds D while T's join
counts; G's check meets that cycle, which passes none of G's links, and R's own fetch of A reports it.
-/
def holdOwnEdge (tally : IO.Ref (Nat × Nat)) : IO Unit := do
  let label := "holdOwnEdge"
  let res ← StoreReservations.new
  let wA ← reserve res keyA
  let wK ← reserve res keyK
  let wR ← reserve res keyR
  let (resD, tokD, _) ← (withWork res wA).withToken [] (enter := true)
  let atD ← hit res resD wA keyK
  resD.finishWork
  let done : IO.Promise (JobResult Unit) ← IO.Promise.new
  let task := done.result?.map (·.getD (Job.pure ()).task.get)
  let job : Job Unit := {Job.ofTask task with token? := tokD}
  wA.job?.set (some job.toOpaque)
  -- `bPublished` with no `bDone`: the job's finish map has not run, so A's life outlasts its last share.
  wA.state.modify (· ||| 4)
  completeCreation res wA keyA
  let dEnded ← match resD.scope with
    | .task cell => cell.done.get
    | _ => pure false
  expect tally label "D has ended, and A's running job keeps A's work on"
    (atD.isNone && dEnded && !(← workEnded res wA))
  let (resT, _, _) ← (withWork res wK).withToken [] (enter := true)
  let j ← join resT keyR [keyR, keyK]
  expect tally label "T's join of R is accepted" (j matches .ok _)
  wR.addEdge (.key keyA .creation (← IO.mkRef (1 : UInt8)))
  let (_, _, atG) ← (withWork res wA).withToken tokD.toList (enter := true)
  IO.println s!"     {label}: G's cycle {atG}"
  expect tally label "G's hold is accepted: the cycle through D's edge, which A's job keeps, passes none of its links"
    atG.isNone
  let atR ← hit res (withWork res wR) wR keyA
  IO.println s!"     {label}: R's cycle {atR}"
  expect tally label "R's own fetch of A reports the cycle" atR.isSome
  done.resolve (Job.pure ()).task.get

/--
X's creation hits R. U, a task of R, hits Y's stored job; H, a task of G, holds U; U ends, so U's edge into Y counts
through H. A root join of Z keeps the gate closed. While the table's lock is held, R's creation gives up its last
share, whose settle then waits for the lock, and an entrant takes a share from none and waits for its settle too. In
that section T, a task of Y, joins X: R is in a life but no work of it runs, so the search does not visit R and does
not follow U's edge from there.
-/
def entrantOnlyRecord (tally : IO.Ref (Nat × Nat)) : IO Unit := do
  let label := "entrantOnlyRecord"
  let res ← StoreReservations.new
  let _ ← reserve res keyZ
  let wY ← reserve res keyY
  let (resT, _, _) ← (withWork res wY).withToken [] (enter := true)
  let wX ← reserve res keyX
  let wR ← reserve res keyR
  let wG ← reserve res keyG
  let (resU, tokU, _) ← (withWork res wR).withToken [] (enter := true)
  let j0 ← join res keyZ [keyZ]
  expect tally label "the root join of Z is accepted" (j0 matches .ok _)
  let atX ← hit res (withWork res wX) wX keyR
  let atU ← hit res resU wR keyY
  let (_, _, atH) ← (withWork res wG).withToken tokU.toList (enter := true)
  resU.finishWork
  expect tally label "the hits and H's hold of U close nothing" (atX.isNone && atU.isNone && atH.isNone)
  res.locked do
    StoreReservations.onTable (ReservationTable.completeM (.of keyR) wR.id)
    wR.creating.set false
  let (entrant, j, leaver, enterer) ← res.locked do
    let leaver ← IO.asTask (prio := .dedicated) do res.leave wR
    let left ← awaitWord wR fun w => StoreWork.sharesOf w == 0
    let enterer ← IO.asTask (prio := .dedicated) do (withWork res wR).enterWork
    -- One share, in a life, not joinable: the entrant's, before its settle.
    let entered ← awaitWord wR fun w => StoreWork.sharesOf w == 1 && (w &&& 3) == 1
    res.close
    let j ← resT.joinRecord keyX wX [keyX, keyY]
    return (left && entered, j, leaver, enterer)
  discard <| IO.wait leaver
  discard <| IO.wait enterer
  expect tally label "R's creation gave up its last share and an entrant took one from none" entrant
  if let .error cycle := j then IO.println s!"     {label}: cycle {cycle}"
  expect tally label "T's join of X is accepted: the search does not visit R" (j matches .ok _)
  expect tally label "the settles ended R's life and revived it for the entrant"
    ((← wR.life) == 1 && (← shares wR) == 1)

def manyKeys (tally : IO.Ref (Nat × Nat)) : IO Unit := do
  let label := "manyKeys"
  let res ← StoreReservations.new
  let fresh : ReservationTable.CellTable StoreKey StoreSnap StoreWork ← ReservationTable.CellTable.empty
  let keys := (List.range 4200).map fun i => BuildKey.module (.mkSimple s!"M{i}")
  let works ← keys.mapM (reserve res)
  let ids := works.map (·.id)
  expect tally label "no two records share an id"
    ((ids.foldl (·.insert ·) (∅ : Std.HashSet Nat)).size == keys.length)
  let (found, grown) ← res.locked do
    let found ← StoreReservations.onTable <| (keys.zip ids).allM fun (key, id) => do
      let reserved ← ReservationTable.TableStore.reservation? (StoreKey.of key)
      let recordKey ← ReservationTable.TableStore.key? id
      let work ← (← get).work? id
      return reserved == some id && recordKey == some (StoreKey.of key) && work.map (·.id) == some id
    let table := (← get).table
    return (found, table.keys.buckets.size > fresh.keys.buckets.size && table.records.chunks.size > 1)
  expect tally label "the key cells rehashed and the record cells began a second chunk" grown
  expect tally label "every key finds its own record, which has its key and its work" found

/-- `w`'s creation conses an edge into `key` whose own check has not run, as a store hit conses it before its counter
read. -/
def pendingEdge (w : StoreWork) (key : BuildKey) : IO Unit := do
  w.addEdge (.key key .creation (← IO.mkRef (1 : UInt8)))

/-- A job of the tasks that `token?` names, whose task runs until `done` resolves. -/
def runningJob (token? : Option WorkToken) (done : IO.Promise (JobResult Unit)) : Job Unit :=
  {Job.ofTask (done.result?.map (·.getD (Job.pure ()).task.get)) with token? := token?}

/--
The end of `w`'s creation, which published a job of `token?` that runs until `done` resolves, as `publishJob` and the
creation's leave make it while no join counts: the table's job lists the job's tasks, and the job keeps the life on.
-/
def publishRunning (res : StoreReservations) (w : StoreWork) (key : BuildKey) (token? : Option WorkToken)
    (done : IO.Promise (JobResult Unit)) : IO Unit := do
  let ids ← res.ownIds token?
  res.locked do
    StoreReservations.onTable (ReservationTable.completeM (.of key) w.id ids)
    w.job?.set (some (runningJob token? done).toOpaque)
    w.state.modify (· ||| 4)
    w.creating.set false
  res.leave w

/-- Runs `act` in a lease on `w`'s record, as a raw task runs `toFn`: the lease's entry revives an ended life. -/
def inLease (res : StoreReservations) (w : StoreWork) (act : StoreReservations → IO α) : IO α := do
  match ← (withWork res w).lease fun resL => EIO.toBaseIO (act resL) with
  | .ok a => return a
  | .error e => throw e

/-- The cycle that a join was refused with. -/
def refusal : Except (List BuildKey) Nat → Option (List BuildKey)
  | .error cycle => some cycle
  | .ok _ => none

/--
t, a task of K2 and K2's job, hits K3, whose task xj runs; t ends with K2's life, and a task of K4
holds it. K0's creation hits K2, K1's creation joins K0, and xj joins K1. A lease's entry revives K2, whose new life
does not reach the job of the life that set it, so K0's second hit of K2 closes nothing.
-/
def scheduleB (tally : IO.Ref (Nat × Nat)) : IO Unit := do
  let label := "scheduleB"
  let res ← StoreReservations.new
  let w3 ← reserve res key3
  let (resXj, _, _) ← (withWork res w3).withToken [] (enter := true)
  completeCreation res w3 key3
  let w2 ← reserve res key2
  let (resT, tokT, _) ← (withWork res w2).withToken [] (enter := true)
  let atT ← hit res resT w2 key3
  res.locked do
    StoreReservations.onTable (ReservationTable.completeM (.of key2) w2.id [taskId tokT])
    w2.creating.set false
  res.leave w2
  resT.finishWork
  let w4 ← reserve res key4
  let (_, _, atU) ← (withWork res w4).withToken tokT.toList (enter := true)
  let w0 ← reserve res key0
  let at0 ← hit res (withWork res w0) w0 key2
  let w1 ← reserve res key1
  let j1 ← join (withWork res w1) key0 [key0, key1]
  let jX ← join resXj key1 [key1, key3]
  expect tally label "the hits and the hold close nothing, and both joins are accepted"
    (atT.isNone && atU.isNone && at0.isNone && (j1 matches .ok _) && (jX matches .ok _))
  let ended ← liveRecords res key2
  (withWork res w2).enterWork
  let (_, _, life) ← tableView res w2.id 0
  expect tally label "K2's life ended, and a lease's entry revived it into life 1" (ended.isEmpty && life == some 1)
  let cycle? ← hit res (withWork res w0) w0 key2
  IO.println s!"     {label}: cycle {cycle?}"
  expect tally label "K0's second hit of K2 closes nothing: life 1 does not reach life 0's job" cycle?.isNone

/--
Through the test's `join`, the only way to give a root join a stack key besides its joined key: (i) K's creation
hits X, and a root join of K has the stack `[K, X]`; (ii) X's life ends, the root join is accepted, an entrant revives
X, and K's creation hits X. No record's work made X's edge on that stack.
-/
def rootStackKey (tally : IO.Ref (Nat × Nat)) : IO Unit := do
  let label := "rootStackKey"
  let res ← StoreReservations.new
  let wK ← reserve res keyK
  discard <| reserve res keyX
  let atK ← hit res (withWork res wK) wK keyX
  let j ← join res keyK [keyK, keyX]
  if let some cycle := refusal j then IO.println s!"     {label}: (i) cycle {cycle}"
  expect tally label "(i) the root join of K with the stack [K, X] is accepted" (atK.isNone && (j matches .ok _))
  let res ← StoreReservations.new
  let wK ← reserve res keyK
  let wX ← reserve res keyX
  completeCreation res wX keyX
  let j ← join res keyK [keyK, keyX]
  (withWork res wX).enterWork
  let (_, _, life) ← tableView res wX.id 0
  expect tally label "(ii) the root join [K, X] is accepted after X's life ended, and an entrant revived X"
    ((j matches .ok _) && life == some 1)
  let cycle? ← hit res (withWork res wK) wK keyX
  IO.println s!"     {label}: (ii) cycle {cycle?}"
  expect tally label "(ii) K's hit of X is accepted" cycle?.isNone

/--
K's failed attempt stays in a life while its task T′ holds D, whose task hits C. C's creation joins K's new record
with the stack `[K, C]`, and then H, a task of the new record, holds D: D's edge counted from key K through T′, but
newly counts from the join's joined record, where the join's cycles start.
-/
def startRecord (tally : IO.Ref (Nat × Nat)) : IO Unit := do
  let label := "startRecord"
  let res ← StoreReservations.new
  let wC ← reserve res keyC
  let wD ← reserve res keyD
  let (resD, tokD, _) ← (withWork res wD).withToken [] (enter := true)
  let atD ← hit res resD wD keyC
  let wOld ← reserve res keyK
  let (_, _, atOld) ← (withWork res wOld).withToken tokD.toList (enter := true)
  failCreation res wOld keyK
  let wK ← reserve res keyK
  let live ← liveRecords res keyK
  let j ← join (withWork res wC) keyK [keyK, keyC]
  expect tally label "the failed attempt stays in a life beside K's new record, which C's creation joins"
    (atD.isNone && atOld.isNone && live.contains wOld.id && live.contains wK.id && (j matches .ok _))
  let (_, _, cycle?) ← (withWork res wK).withToken tokD.toList (enter := true)
  IO.println s!"     {label}: cycle {cycle?}"
  expect tally label "H's hold of D reports [K, C, K] through its link at the joined record"
    (cycle? == some [keyK, keyC, keyK])

/--
D's task hits Y and ends with D's life, so its edge into Y is kept; F′, a task of F, and G and G′, tasks of
G, hold D; G ends unheld. X's job is G's token. K0's creation hits X, and Y's task joins K0. F, a task of F, then holds
G: through X's job closure, D's kept edge newly counts from key X, and from no other key.
-/
def s8Closure (tally : IO.Ref (Nat × Nat)) : IO Unit := do
  let label := "s8Closure"
  let res ← StoreReservations.new
  let w0 ← reserve res key0
  let wY ← reserve res keyY
  let (resYt, _, _) ← (withWork res wY).withToken [] (enter := true)
  let wD ← reserve res keyD
  let (resD, tokD, _) ← (withWork res wD).withToken [] (enter := true)
  let atD ← hit res resD wD keyY
  let wF ← reserve res keyF
  discard <| (withWork res wF).withToken tokD.toList (enter := true)
  let wG ← reserve res keyG
  let (resG, tokG, _) ← (withWork res wG).withToken tokD.toList (enter := true)
  discard <| (withWork res wG).withToken tokD.toList (enter := true)
  resD.finishWork
  completeCreation res wD keyD
  resG.finishWork
  let wX ← reserve res keyX
  let done : IO.Promise (JobResult Unit) ← IO.Promise.new
  publishRunning res wX keyX tokG done
  let at0 ← hit res (withWork res w0) w0 keyX
  let j ← join resYt key0 [key0, keyY]
  expect tally label "the hits close nothing, and Y's task's join of K0 is accepted"
    (atD.isNone && at0.isNone && (j matches .ok _))
  let (_, _, cycle?) ← (withWork res wF).withToken tokG.toList (enter := true)
  IO.println s!"     {label}: cycle {cycle?}"
  expect tally label "F's hold of G reports a cycle through X's job closure"
    (cycle? == some [key0, keyX, keyD, keyY, key0] || cycle? == some [key0, keyX, keyG, keyY, key0])
  done.resolve (Job.pure ()).task.get

/--
I, a task of I, hits Y and is held by B2, a task of B; X's job is the token of B, a bind task of B. K0's
creation hits X, and Y's task joins K0. B's callback then returns I as its inner job: through X's job closure, I's edge
newly counts from key X.
-/
def s8Inner (tally : IO.Ref (Nat × Nat)) : IO Unit := do
  let label := "s8Inner"
  let res ← StoreReservations.new
  let w0 ← reserve res key0
  let wY ← reserve res keyY
  let (resYt, _, _) ← (withWork res wY).withToken [] (enter := true)
  let wI ← reserve res keyI
  let (resI, tokI, _) ← (withWork res wI).withToken [] (enter := true)
  let atI ← hit res resI wI keyY
  let wB ← reserve res keyB
  discard <| (withWork res wB).withToken tokI.toList (enter := true)
  let (resB, tokB, _) ← (withWork res wB).withToken [] (enter := true)
  let wX ← reserve res keyX
  let done : IO.Promise (JobResult Unit) ← IO.Promise.new
  publishRunning res wX keyX tokB done
  let at0 ← hit res (withWork res w0) w0 keyX
  let j ← join resYt key0 [key0, keyY]
  expect tally label "the hits close nothing, and Y's task's join of K0 is accepted"
    (atI.isNone && at0.isNone && (j matches .ok _))
  let cycle? ← resB.resolveInner tokI
  IO.println s!"     {label}: cycle {cycle?}"
  expect tally label "B's inner job reports a cycle through X's job closure"
    (cycle? == some [key0, keyX, keyI, keyY, key0] || cycle? == some [key0, keyX, keyB, keyY, key0])
  done.resolve (Job.pure ()).task.get

/--
The records of `s8Snapshot`: Y's creation joins K0; D's task hits Y, and a task of F holds D; t, a task of T with input D,
ends with T's life, so its link to D is kept and t is dead. Returns K0's and F's works, t's token, and whether the
setup closed nothing.
-/
def snapRecords (res : StoreReservations) : IO (StoreWork × StoreWork × Option WorkToken × Bool) := do
  let w0 ← reserve res key0
  let wY ← reserve res keyY
  let j ← join (withWork res wY) key0 [key0, keyY]
  let wD ← reserve res keyD
  let (resD, tokD, _) ← (withWork res wD).withToken [] (enter := true)
  let atD ← hit res resD wD keyY
  let wF ← reserve res keyF
  let (_, _, atF) ← (withWork res wF).withToken tokD.toList (enter := true)
  let wT ← reserve res keyT
  let (resT, tokT, atT) ← (withWork res wT).withToken tokD.toList (enter := true)
  completeCreation res wT keyT
  resT.finishWork
  return (w0, wF, tokT, (j matches .ok _) && atD.isNone && atF.isNone && atT.isNone)

def snapHit (res : StoreReservations) (w0 : StoreWork) (snap : StoreSnap) : IO (Option (List BuildKey)) :=
  res.recordEdge w0 fun mark => .snapshot snap .creation mark

/--
`newSnapRace`'s order (C): K0's creation's snapshot hit of t's job is checked and settles while
t is dead, then F, a task of F, holds t. D's edge then newly counts from the snapshot, and from no key.
-/
def s8Snapshot (tally : IO.Ref (Nat × Nat)) : IO Unit := do
  let label := "s8Snapshot"
  let res ← StoreReservations.new
  let (w0, wF, tokT, quiet) ← snapRecords res
  let done : IO.Promise (JobResult Unit) ← IO.Promise.new
  let snap ← res.newSnap (runningJob tokT done).toOpaque
  let atSnap ← snapHit res w0 snap
  expect tally label "the setup and the snapshot hit, while t is dead, close nothing" (quiet && atSnap.isNone)
  let (_, _, cycle?) ← (withWork res wF).withToken tokT.toList (enter := true)
  IO.println s!"     {label}: cycle {cycle?}"
  expect tally label "F's hold of t reports a cycle through the snapshot"
    (cycle? == some [key0, keyT, keyY, key0] || cycle? == some [key0, keyD, keyY, key0])
  done.resolve (Job.pure ()).task.get

/--
`newSnapRace`'s orders (A), `newSnap`, then F's hold of t, then the snapshot edge's `recordEdge`, and (B), F's hold,
then `newSnap` and `recordEdge`, on `s8Snapshot`'s records: the hold meets no snapshot edge, and the snapshot edge's own
check reports the cycle.
-/
def newSnapRace (tally : IO.Ref (Nat × Nat)) : IO Unit := do
  for snapFirst in [true, false] do
    let label := if snapFirst then "newSnapRace (A)" else "newSnapRace (B)"
    let res ← StoreReservations.new
    let (w0, wF, tokT, quiet) ← snapRecords res
    let done : IO.Promise (JobResult Unit) ← IO.Promise.new
    let job := (runningJob tokT done).toOpaque
    let early ← if snapFirst then do pure (some (← res.newSnap job)) else pure none
    let (_, _, atF) ← (withWork res wF).withToken tokT.toList (enter := true)
    let snap ← match early with
      | some snap => pure snap
      | none => res.newSnap job
    let cycle? ← snapHit res w0 snap
    IO.println s!"     {label}: cycle {cycle?}"
    expect tally label "F's hold of t closes nothing" (quiet && atF.isNone)
    expect tally label "the snapshot edge's own check reports the cycle"
      (cycle? == some [key0, keyD, keyY, key0] || cycle? == some [key0, keyT, keyY, key0])
    done.resolve (Job.pure ()).task.get

/--
K1's job task pt joins K0; G, a task of G, hits K1 and ends unheld after G's creation, while G2
keeps G's life; K3's task hits K1; K0's creation hits G, then conses an edge into K3 whose check has not run. F, a task
of a record whose work has ended, so that its links wait as kept links, holds G: G's edge newly counts at G's record,
which K0 reaches, though no record that K0 reaches lists F's link.
-/
def faKept (tally : IO.Ref (Nat × Nat)) : IO Unit := do
  let label := "faKept"
  let res ← StoreReservations.new
  let w1 ← reserve res key1
  let (resPt, _, _) ← (withWork res w1).withToken [] (enter := true)
  completeCreation res w1 key1
  let wG ← reserve res keyG
  let (resG, tokG, _) ← (withWork res wG).withToken [] (enter := true)
  discard <| (withWork res wG).withToken [] (enter := true)
  let atG ← hit res resG wG key1
  completeCreation res wG keyG
  resG.finishWork
  let w3 ← reserve res key3
  let (resT3, _, _) ← (withWork res w3).withToken [] (enter := true)
  let at3 ← hit res resT3 w3 key1
  let w0 ← reserve res key0
  let at0 ← hit res (withWork res w0) w0 keyG
  let j ← join resPt key0 [key0, key1]
  expect tally label "the hits close nothing, and pt's join of K0 is accepted"
    (atG.isNone && at3.isNone && at0.isNone && (j matches .ok _))
  pendingEdge w0 key3
  let wF ← reserve res keyF
  endWork wF
  let (_, _, cycle?) ← (withWork res wF).withToken tokG.toList (enter := true)
  IO.println s!"     {label}: cycle {cycle?}"
  expect tally label "F's hold of G reports [K0, G, K1, K0] through G's edge at G's record"
    (cycle? == some [key0, keyG, key1, key0])

/--
The splice's records: K's task t hits `into` and ends with K's life, so t keeps that edge; M, a task of X, holds t, and
X's job lists M; K0's creation hits K. Returns K0's and K's works and the promise that ends X's job.
-/
def spliceRecords (res : StoreReservations) (into : BuildKey) :
    IO (StoreWork × StoreWork × IO.Promise (JobResult Unit)) := do
  let w0 ← reserve res key0
  let wK ← reserve res keyK
  let (resT, tokT, _) ← (withWork res wK).withToken [] (enter := true)
  discard <| hit res resT wK into
  let wX ← reserve res keyX
  let (_, tokM, _) ← (withWork res wX).withToken tokT.toList (enter := true)
  resT.finishWork
  completeCreation res wK keyK
  let done : IO.Promise (JobResult Unit) ← IO.Promise.new
  publishRunning res wX keyX tokM done
  discard <| hit res (withWork res w0) w0 keyK
  return (w0, wK, done)

/--
The splice, for a fetch's check: C's task Tc joins K0 while K's life has ended. A lease's entry revives K into
life 1, and the lease hits X: the walk goes K0 → K's record in life 1 → X → t's creation node, of K's life 0, through
X's job → t's kept edge into C. The cycle passes K at two nodes of two lives.
-/
def creationSplice (tally : IO.Ref (Nat × Nat)) : IO Unit := do
  let label := "creationSplice"
  let res ← StoreReservations.new
  let wC ← reserve res keyC
  let (resTc, _, _) ← (withWork res wC).withToken [] (enter := true)
  completeCreation res wC keyC
  let (_, wK, done) ← spliceRecords res keyC
  let j ← join resTc key0 [key0, keyC]
  expect tally label "Tc's join of K0 is accepted" (j matches .ok _)
  let cycle? ← inLease res wK fun resL => hit res resL wK keyX
  IO.println s!"     {label}: cycle {cycle?}"
  expect tally label "the lease's hit of X reports [K0, K, X, K, C, K0]"
    (cycle? == some [key0, keyK, keyX, keyK, keyC, key0])
  done.resolve (Job.pure ()).task.get

/--
The splice, for a join's own scan: `creationSplice`'s records, and Y's creation hits X. A lease's entry revives
K into life 1, and the lease joins Y with the stack `[Y, K]`: the scan goes Y → X → t's creation node → C → K0 → K's
record in life 1, a closer of the join.
-/
def joinScanSplice (tally : IO.Ref (Nat × Nat)) : IO Unit := do
  let label := "joinScanSplice"
  let res ← StoreReservations.new
  let wC ← reserve res keyC
  let (resTc, _, _) ← (withWork res wC).withToken [] (enter := true)
  completeCreation res wC keyC
  let (_, wK, done) ← spliceRecords res keyC
  let wY ← reserve res keyY
  let atY ← hit res (withWork res wY) wY keyX
  let j ← join resTc key0 [key0, keyC]
  expect tally label "Y's hit of X closes nothing, and Tc's join of K0 is accepted" (atY.isNone && (j matches .ok _))
  let j2 ← inLease res wK fun resL => join resL keyY [keyY, keyK]
  IO.println s!"     {label}: cycle {refusal j2}"
  expect tally label "the lease's join of Y reports [Y, X, K, C, K0, K, Y]"
    (refusal j2 == some [keyY, keyX, keyK, keyC, key0, keyK, keyY])
  done.resolve (Job.pure ()).task.get

/--
The splice, for joinM's second check: t's kept edge goes into O. A lease of O joins K0 with the stack `[K0, O]`;
the lease ends while K0's life goes on, so the join counts by its fallback, which keeps O a closer, and O's life ends.
Y's creation hits X. A lease of K then joins Y with the stack `[Y, K]`: its own scan stops at O, which has no record in
a life, and the check of its own edge into Y goes K0 → K's record in life 1 → Y → X → t's creation node → O.
-/
def joinSecondSplice (tally : IO.Ref (Nat × Nat)) : IO Unit := do
  let label := "joinSecondSplice"
  let res ← StoreReservations.new
  let wO ← reserve res keyO
  let (_, wK, done) ← spliceRecords res keyO
  let wY ← reserve res keyY
  let atY ← hit res (withWork res wY) wY keyX
  let j ← inLease res wO fun resL => join resL key0 [key0, keyO]
  completeCreation res wO keyO
  let life ← match j with
    | .ok id => res.locked do StoreReservations.joinLife (← get) id
    | .error _ => pure ReservationTable.JoinLife.ended
  let liveO ← liveRecords res keyO
  expect tally label "O's lease's join of K0 counts by its fallback after O's life ended"
    (atY.isNone && life == .fallback && liveO.isEmpty)
  let j2 ← inLease res wK fun resL => join resL keyY [keyY, keyK]
  IO.println s!"     {label}: cycle {refusal j2}"
  expect tally label "the lease's join of Y reports [K0, K, Y, X, K, O, K0]"
    (refusal j2 == some [key0, keyK, keyY, keyX, keyK, keyO, key0])
  done.resolve (Job.pure ()).task.get

/--
publishJob's check: C's task Tc joins K0; K0's creation hits X, and X's creation conses an edge into C whose check has
not run; T, a task of Z, which no edge reaches, hits C. K0's creation then publishes a job whose token is T.
-/
def publishFirstWalk (tally : IO.Ref (Nat × Nat)) : IO Unit := do
  let label := "publishFirstWalk"
  let res ← StoreReservations.new
  let w0 ← reserve res key0
  let wC ← reserve res keyC
  let (resTc, _, _) ← (withWork res wC).withToken [] (enter := true)
  completeCreation res wC keyC
  let wX ← reserve res keyX
  let wZ ← reserve res keyZ
  let (resT, tokT, _) ← (withWork res wZ).withToken [] (enter := true)
  let atT ← hit res resT wZ keyC
  let at0 ← hit res (withWork res w0) w0 keyX
  let j ← join resTc key0 [key0, keyC]
  expect tally label "the hits close nothing, and Tc's join of K0 is accepted"
    (atT.isNone && at0.isNone && (j matches .ok _))
  pendingEdge wX keyC
  let store ← IO.mkRef ({} : BuildStore)
  let job : Job (BuildData key0) :=
    {task := Task.pure (.error 0 {}), caption := "", kind := .anonymous, token? := tokT}
  let cycle? := match ← res.publishJob key0 w0 job store with
    | .error cycle => some cycle
    | .ok _ => none
  IO.println s!"     {label}: cycle {cycle?}"
  expect tally label "the check of K0's job reports [K0, Z, C, K0] through its job step"
    (cycle? == some [key0, keyZ, keyC, key0])

/--
D's task joins K0, and X, a task of X, holds D. T, another task of X, hits H and is held by Q, a task of Q, and K0's
creation hits Q. H, a task of H, then holds X, so H is a new closer of D's join through the step from H to X: the only
walk from K0 to an edge into H passes T's node, which Q's hold entered, though T's record's key X is inside that step.
-/
def chainTokenNode (tally : IO.Ref (Nat × Nat)) : IO Unit := do
  let label := "chainTokenNode"
  let res ← StoreReservations.new
  let w0 ← reserve res key0
  let wX ← reserve res keyX
  let wH ← reserve res keyH
  let (resT, tokT, _) ← (withWork res wX).withToken [] (enter := true)
  let atT ← hit res resT wX keyH
  let wQ ← reserve res keyQ
  let (_, _, atQ) ← (withWork res wQ).withToken tokT.toList (enter := true)
  let at0 ← hit res (withWork res w0) w0 keyQ
  let wD ← reserve res keyD
  let (resD, tokD, _) ← (withWork res wD).withToken [] (enter := true)
  let j ← join resD key0 [key0, keyD]
  let (_, tokX, atX) ← (withWork res wX).withToken tokD.toList (enter := true)
  expect tally label "the hits and the holds close nothing, and D's join of K0 is accepted"
    (atT.isNone && atQ.isNone && at0.isNone && (j matches .ok _) && atX.isNone)
  let (_, _, cycle?) ← (withWork res wH).withToken tokX.toList (enter := true)
  IO.println s!"     {label}: cycle {cycle?}"
  expect tally label "H's hold of X reports [K0, Q, H, X, D, K0] through the new step of D's join's chain"
    (cycle? == some [key0, keyQ, keyH, keyX, keyD, key0])

/--
Two joins of K0, by tasks of K1 and then of K2. G, a task of G, hits K2 and ends unheld after G's creation, while G2
keeps G's life; K0's creation hits G. F, a task of F, which K0 does not reach, holds G: the search for F's link meets
nothing from K0, and the search for G's edge at G's record still starts from K0 for the younger join, whose closer K2
that edge enters.
-/
def missedPerElement (tally : IO.Ref (Nat × Nat)) : IO Unit := do
  let label := "missedPerElement"
  let res ← StoreReservations.new
  let w1 ← reserve res key1
  let (resP1, _, _) ← (withWork res w1).withToken [] (enter := true)
  let w2 ← reserve res key2
  let (resP2, _, _) ← (withWork res w2).withToken [] (enter := true)
  let wG ← reserve res keyG
  let (resG, tokG, _) ← (withWork res wG).withToken [] (enter := true)
  discard <| (withWork res wG).withToken [] (enter := true)
  let atG ← hit res resG wG key2
  completeCreation res wG keyG
  resG.finishWork
  let w0 ← reserve res key0
  let at0 ← hit res (withWork res w0) w0 keyG
  let j1 ← join resP1 key0 [key0, key1]
  let j2 ← join resP2 key0 [key0, key2]
  expect tally label "the hits close nothing, and both joins of K0 are accepted"
    (atG.isNone && at0.isNone && (j1 matches .ok _) && (j2 matches .ok _))
  let wF ← reserve res keyF
  let (_, _, cycle?) ← (withWork res wF).withToken tokG.toList (enter := true)
  IO.println s!"     {label}: cycle {cycle?}"
  expect tally label "F's hold of G reports [K0, G, K2, K0] for the younger join"
    (cycle? == some [key0, keyG, key2, key0])

/--
C's task Tc joins K0. In R's present life, its task t hits Y and its task t2 hits C; K0's
creation takes a snapshot hit of a job whose token is t, and has no edge into R. Y's job task then hits R: the walk
goes K0 → t's creation node → Y → R's record, which reads t2's edge into C, which t's creation node does not.
-/
def sameLifeSplice (tally : IO.Ref (Nat × Nat)) : IO Unit := do
  let label := "sameLifeSplice"
  let res ← StoreReservations.new
  let w0 ← reserve res key0
  let wC ← reserve res keyC
  let (resTc, _, _) ← (withWork res wC).withToken [] (enter := true)
  completeCreation res wC keyC
  let wR ← reserve res keyR
  let (resT, tokT, _) ← (withWork res wR).withToken [] (enter := true)
  let (resT2, _, _) ← (withWork res wR).withToken [] (enter := true)
  completeCreation res wR keyR
  let wY ← reserve res keyY
  let (resYj, _, _) ← (withWork res wY).withToken [] (enter := true)
  completeCreation res wY keyY
  let atT ← hit res resT wR keyY
  let atT2 ← hit res resT2 wR keyC
  let done : IO.Promise (JobResult Unit) ← IO.Promise.new
  let snap ← res.newSnap (runningJob tokT done).toOpaque
  let atSnap ← snapHit res w0 snap
  let j ← join resTc key0 [key0, keyC]
  expect tally label "the hits close nothing, and Tc's join of K0 is accepted"
    (atT.isNone && atT2.isNone && atSnap.isNone && (j matches .ok _))
  let cycle? ← hit res resYj wY keyR
  IO.println s!"     {label}: cycle {cycle?}"
  expect tally label "Y's job task's hit of R reports [K0, R, Y, R, C, K0]"
    (cycle? == some [key0, keyR, keyY, keyR, keyC, key0])
  done.resolve (Job.pure ()).task.get

/--
T's task joins K0 with the stack `[K0, T]`; T1, a task of K1, and I, a task of I, hold T. X's
job lists T1, and X, a task of X, holds B, a bind task of X; K0's creation conses an edge into X whose check has not
run. B's callback returns I as its inner job: X becomes a new closer of T's join through B's new link to I, while T's
own edge already counted from X through X's job and T1.
-/
def r3aRevert (tally : IO.Ref (Nat × Nat)) : IO Unit := do
  let label := "r3aRevert"
  let res ← StoreReservations.new
  let w0 ← reserve res key0
  let wT ← reserve res keyT
  let (resT, tokT, _) ← (withWork res wT).withToken [] (enter := true)
  let j ← join resT key0 [key0, keyT]
  let w1 ← reserve res key1
  let (_, tokT1, at1) ← (withWork res w1).withToken tokT.toList (enter := true)
  let wI ← reserve res keyI
  let (_, tokI, atI) ← (withWork res wI).withToken tokT.toList (enter := true)
  let wX ← reserve res keyX
  let (resB, tokB, _) ← (withWork res wX).withToken [] (enter := true)
  let (_, _, atX) ← (withWork res wX).withToken tokB.toList (enter := true)
  let done : IO.Promise (JobResult Unit) ← IO.Promise.new
  publishRunning res wX keyX tokT1 done
  expect tally label "T's join of K0 is accepted, and the holds close nothing"
    ((j matches .ok _) && at1.isNone && atI.isNone && atX.isNone)
  pendingEdge w0 keyX
  let cycle? ← resB.resolveInner tokI
  IO.println s!"     {label}: cycle {cycle?}"
  expect tally label "B's inner job is refused: X is a new closer of T's join"
    (cycle? == some [key0, keyX, keyI, keyT, key0] || cycle? == some [key0, keyX, keyT, key0])
  done.resolve (Job.pure ()).task.get

/--
Y's task joins K0 with the stack `[K0, Y]`. D's task hits Y, and X2, a task of X, holds D; K0's creation conses an
edge into X whose check has not run, so the cycle `[K0, X, Y, K0]` through X2's link waits for that check. X, another
task of X, then holds D and E, whose task hits Z: X's link to D gives X's record no step that X2's did not, and E's
edge closes nothing, so X's hold leaves that cycle to the pending edge's check.
-/
def sharedHolderStep (tally : IO.Ref (Nat × Nat)) : IO Unit := do
  let label := "sharedHolderStep"
  let res ← StoreReservations.new
  let w0 ← reserve res key0
  let wY ← reserve res keyY
  let (resYt, _, _) ← (withWork res wY).withToken [] (enter := true)
  let wD ← reserve res keyD
  let (resD, tokD, _) ← (withWork res wD).withToken [] (enter := true)
  let atD ← hit res resD wD keyY
  let wX ← reserve res keyX
  let (_, _, atX2) ← (withWork res wX).withToken tokD.toList (enter := true)
  let wE ← reserve res keyE
  let (resE, tokE, _) ← (withWork res wE).withToken [] (enter := true)
  let atE ← hit res resE wE keyZ
  let j ← join resYt key0 [key0, keyY]
  expect tally label "the hits and X2's hold close nothing, and Y's task's join of K0 is accepted"
    (atD.isNone && atX2.isNone && atE.isNone && (j matches .ok _))
  pendingEdge w0 keyX
  let (_, _, cycle?) ← (withWork res wX).withToken (tokD.toList ++ tokE.toList) (enter := true)
  IO.println s!"     {label}: cycle {cycle?}"
  expect tally label "X's hold of D and E is accepted: the cycle through K0's pending edge is that edge's check's"
    cycle?.isNone

/--
C's task Tc joins K0. G's job runs; its task G2 hits C, and G, another task of G, hits C and ends unheld, so its edge
no longer counts. K0's creation conses an edge into G whose check has not run, so the cycle `[K0, G, C, K0]` through
G2's edge waits for that check. F, a task of F, which K0 does not reach, then holds G: G's edge gives G's record no
step that G2's did not, so F's hold leaves that cycle to the pending edge's check.
-/
def sharedEdgeStep (tally : IO.Ref (Nat × Nat)) : IO Unit := do
  let label := "sharedEdgeStep"
  let res ← StoreReservations.new
  let w0 ← reserve res key0
  let wC ← reserve res keyC
  let (resTc, _, _) ← (withWork res wC).withToken [] (enter := true)
  completeCreation res wC keyC
  let wG ← reserve res keyG
  let (resG2, tokG2, _) ← (withWork res wG).withToken [] (enter := true)
  let (resG, tokG, _) ← (withWork res wG).withToken [] (enter := true)
  let atG2 ← hit res resG2 wG keyC
  let atG ← hit res resG wG keyC
  let done : IO.Promise (JobResult Unit) ← IO.Promise.new
  publishRunning res wG keyG tokG2 done
  resG.finishWork
  let j ← join resTc key0 [key0, keyC]
  expect tally label "the hits close nothing, and Tc's join of K0 is accepted"
    (atG2.isNone && atG.isNone && (j matches .ok _))
  pendingEdge w0 keyG
  let wF ← reserve res keyF
  let (_, _, cycle?) ← (withWork res wF).withToken tokG.toList (enter := true)
  IO.println s!"     {label}: cycle {cycle?}"
  expect tally label "F's hold of G is accepted: the cycle through K0's pending edge is that edge's check's"
    cycle?.isNone
  done.resolve (Job.pure ()).task.get

/--
C's task Tc joins K0. t′, a task of R, hits C, and X, a task of X, holds t′; t′ ends and R's life ends, so t′ keeps its
edge into C. A task of R's next life keeps R's record counting; t, a task of that life, hits C and ends unheld. K0's
creation conses an edge into X whose check has not run, so the cycle `[K0, X, C, K0]` through t′'s kept edge waits for
that check. F, a task of F, which K0 does not reach, then holds t: t's edge is new only at R's record node, which K0
does not reach, so F's hold leaves that cycle to the pending edge's check.
-/
def keptEdgeGoal (tally : IO.Ref (Nat × Nat)) : IO Unit := do
  let label := "keptEdgeGoal"
  let res ← StoreReservations.new
  let w0 ← reserve res key0
  let wC ← reserve res keyC
  let (resTc, _, _) ← (withWork res wC).withToken [] (enter := true)
  completeCreation res wC keyC
  let wR ← reserve res keyR
  let (resOld, tokOld, _) ← (withWork res wR).withToken [] (enter := true)
  let atOld ← hit res resOld wR keyC
  let wX ← reserve res keyX
  let (_, _, atX) ← (withWork res wX).withToken tokOld.toList (enter := true)
  resOld.finishWork
  completeCreation res wR keyR
  discard <| (withWork res wR).withToken [] (enter := true)
  let (resT, tokT, _) ← (withWork res wR).withToken [] (enter := true)
  let atT ← hit res resT wR keyC
  resT.finishWork
  let (_, _, life) ← tableView res wR.id 0
  let kept ← res.locked do
    res.close
    StoreReservations.onTable do return (← ReservationTable.TableStore.kept? (taskId tokOld)).getD []
  let j ← join resTc key0 [key0, keyC]
  expect tally label "t′'s edge into C is kept from R's life 0, R is in life 1, and Tc's join of K0 is accepted"
    (atOld.isNone && atX.isNone && atT.isNone && kept.length == 1 && life == some 1 && (j matches .ok _))
  pendingEdge w0 keyX
  let wF ← reserve res keyF
  let (_, _, cycle?) ← (withWork res wF).withToken tokT.toList (enter := true)
  IO.println s!"     {label}: cycle {cycle?}"
  expect tally label "F's hold of t is accepted: the cycle through t′'s kept edge is the pending edge's check's"
    cycle?.isNone

/--
T's task joins K0 with the stack `[K0, T]`; H2, a task of B, holds T and hits A. Y, a task of Z with no share, holds H2
while Z's life runs; Z's life ends, so Y's link is kept, and an entrant revives Z, whose job then lists Y. K0's creation
conses an edge into Z whose check has not run. H1, a task of A, then holds H2, so A is a new closer of T's join through
the step from A to B: the walk K0 → Z → Y's creation node → (Y, H2) → H2's node → A enters H2's node by a hold, and
the join's chain from A down to T passes H2 again. Erasure from that step cuts at H2's node and keeps the cycle
A → (H1, H2) → H2's node → A, which passes H2's node once.
-/
def innerHolderNode (tally : IO.Ref (Nat × Nat)) : IO Unit := do
  let label := "innerHolderNode"
  let res ← StoreReservations.new
  let w0 ← reserve res key0
  let wT ← reserve res keyT
  let (resT, tokT, _) ← (withWork res wT).withToken [] (enter := true)
  let j ← join resT key0 [key0, keyT]
  let wB ← reserve res keyB
  let (resH2, tokH2, atH2) ← (withWork res wB).withToken tokT.toList (enter := true)
  let wA ← reserve res keyA
  let atEdge ← hit res resH2 wB keyA
  let wZ ← reserve res keyZ
  let (_, tokY, atY) ← (withWork res wZ).withToken tokH2.toList
  completeCreation res wZ keyZ
  discard <| (withWork res wZ).withToken [] (enter := true)
  let ids ← res.ownIds tokY
  let done : IO.Promise (JobResult Unit) ← IO.Promise.new
  res.locked do
    StoreReservations.onTable (ReservationTable.completeM (.of keyZ) wZ.id ids)
    wZ.job?.set (some (runningJob tokY done).toOpaque)
    wZ.state.modify (· ||| 4)
  let kept ← res.locked do
    res.close
    StoreReservations.onTable do return (← ReservationTable.TableStore.keptLinks? (taskId tokY)).getD []
  expect tally label "T's join is accepted, H2's hold and hit and Y's hold close nothing, and Y's link to H2 is kept"
    ((j matches .ok _) && atH2.isNone && atEdge.isNone && atY.isNone && kept == [taskId tokH2])
  pendingEdge w0 keyZ
  let (_, _, cycle?) ← (withWork res wA).withToken tokH2.toList (enter := true)
  IO.println s!"     {label}: cycle {cycle?}"
  expect tally label "H1's hold is refused, naming [A, B, A] through T's join's new step from A to B"
    (cycle? == some [keyA, keyB, keyA])
  done.resolve (Job.pure ()).task.get

/--
A's task joins C with the stack `[C, N, P]`, which holds no key of A's record or its parents: N is an inline key with
no record, and P has a record of its own that runs. C's creation then hits N, and then P: no record on the join's stack
made either edge there, so neither is a closer of the join and neither hit closes anything.
-/
def emptyStamps (tally : IO.Ref (Nat × Nat)) : IO Unit := do
  let label := "emptyStamps"
  let res ← StoreReservations.new
  let wC ← reserve res keyC
  let wA ← reserve res keyA
  discard <| reserve res keyP
  let (resTA, _, _) ← (withWork res wA).withToken [] (enter := true)
  let j ← join resTA keyC [keyC, keyN, keyP]
  expect tally label "A's task's join of C with the stack [C, N, P] is accepted" (j matches .ok _)
  let atN ← hit res (withWork res wC) wC keyN
  IO.println s!"     {label}: N's cycle {atN}"
  expect tally label "C's hit of N is accepted: the inline key N does not count as a stack key" atN.isNone
  let atP ← hit res (withWork res wC) wC keyP
  IO.println s!"     {label}: P's cycle {atP}"
  expect tally label "C's hit of P is accepted: P, unstamped, does not count as a stack key" atP.isNone

/--
G, a task of G, hits C and ends unheld, and K0's creation hits G, while no join counts; G's job, whose task G3 runs,
keeps G's life. Tc, a task of C, joins K0. G2, another task of G, fetches C: its edge is consed and its check has not
run, so it is the cycle `[K0, G, C, K0]`'s only cover. F, a task of F, which K0 does not reach, then holds G, so G's edge
counts again at G's record. G2's check then runs (the pending row goes, and `recordEdge` conses and checks it as the
fetch's own check does) and drops G2's edge, so only G's edge carries the cycle: F's hold must refuse it.
-/
def pendingPairStep (tally : IO.Ref (Nat × Nat)) : IO Unit := do
  let label := "pendingPairStep"
  let res ← StoreReservations.new
  let w0 ← reserve res key0
  let wC ← reserve res keyC
  let (resTc, _, _) ← (withWork res wC).withToken [] (enter := true)
  completeCreation res wC keyC
  let wG ← reserve res keyG
  let (resG, tokG, _) ← (withWork res wG).withToken [] (enter := true)
  let (resG2, _, _) ← (withWork res wG).withToken [] (enter := true)
  let (_, tokG3, _) ← (withWork res wG).withToken [] (enter := true)
  let atG ← hit res resG wG keyC
  let done : IO.Promise (JobResult Unit) ← IO.Promise.new
  publishRunning res wG keyG tokG3 done
  resG.finishWork
  let at0 ← hit res (withWork res w0) w0 keyG
  let j ← join resTc key0 [key0, keyC]
  expect tally label "the hits close nothing, and Tc's join of K0 is accepted"
    (atG.isNone && at0.isNone && (j matches .ok _))
  let edgeG2 : StoreEdge := .key keyC resG2.scope (← IO.mkRef (1 : UInt8))
  wG.addEdge edgeG2
  let wF ← reserve res keyF
  let (_, _, atF) ← (withWork res wF).withToken tokG.toList (enter := true)
  IO.println s!"     {label}: F's cycle {atF}"
  expect tally label "F's hold of G is refused, naming [K0, G, C, K0] through G's edge at G's record"
    (atF == some [key0, keyG, keyC, key0])
  wG.dropEdge edgeG2
  let atG2 ← hit res resG2 wG keyC
  IO.println s!"     {label}: G2's cycle {atG2}"
  expect tally label "G2's own check reports [K0, G, C, K0] through its own edge"
    (atG2 == some [key0, keyG, keyC, key0])
  let atProbe ← hit res (withWork res w0) w0 keyG
  IO.println s!"     {label}: K0's second hit of G: cycle {atProbe}"
  expect tally label "K0's second hit of G closes nothing: no cycle through G's edge is left" atProbe.isNone
  done.resolve (Job.pure ()).task.get

/--
K1's task joins K0 with the stack `[K0, K1, K2, K3]`, where K1's record is K2's child and K2's is K3's. K3's creation
hits K1, K1's creation hits R and C's creation hits K3. R's job runs t3; t and then t2, tasks of R, hit C and end
unheld, so R's node lists t2's edge into C first. K0's creation conses an edge into K3 whose check has not run, so the
cycle `[K0, K3, K2, K1, K0]` waits for that check. F, a task of F, which K0 does not reach, then holds t and t2: one
(d) element stands for R's step into C, and the search meets it through t2's edge. The walk
K0 → K3 → K1 → R → C closes at K3 into the chain K3 → K2 → K1 → K0, and passes K3's and K1's record nodes twice.
Erasure from the (d) step keeps no join step; of the chain's positions, erasure from K3's gives the covered cycle
`[K0, K3, K2, K1, K0]`, and erasure from K2's gives the cycle through the (d) step, which the name prefers.
-/
def revivedPairToken (tally : IO.Ref (Nat × Nat)) : IO Unit := do
  let label := "revivedPairToken"
  let res ← StoreReservations.new
  let w0 ← reserve res key0
  let w3 ← reserve res key3
  let w2 ← reserve res key2 (parent? := some w3)
  let w1 ← reserve res key1 (parent? := some w2)
  let (resJ, _, _) ← (withWork res w1).withToken [] (enter := true)
  let wC ← reserve res keyC
  let wR ← reserve res keyR
  let at3 ← hit res (withWork res w3) w3 key1
  let at1 ← hit res (withWork res w1) w1 keyR
  let atC ← hit res (withWork res wC) wC key3
  let (resT1, tokT1, _) ← (withWork res wR).withToken [] (enter := true)
  let (resT2, tokT2, _) ← (withWork res wR).withToken [] (enter := true)
  let (_, tokT3, _) ← (withWork res wR).withToken [] (enter := true)
  let atT1 ← hit res resT1 wR keyC
  let atT2 ← hit res resT2 wR keyC
  let done : IO.Promise (JobResult Unit) ← IO.Promise.new
  publishRunning res wR keyR tokT3 done
  resT1.finishWork
  resT2.finishWork
  let j ← join resJ key0 [key0, key1, key2, key3]
  expect tally label "the hits close nothing, and K1's task's join of K0 is accepted"
    (at3.isNone && at1.isNone && atC.isNone && atT1.isNone && atT2.isNone && (j matches .ok _))
  pendingEdge w0 key3
  let wF ← reserve res keyF
  let (_, _, cycle?) ← (withWork res wF).withToken (tokT1.toList ++ tokT2.toList) (enter := true)
  IO.println s!"     {label}: cycle {cycle?}"
  expect tally label "F's hold is refused, naming [K2, K1, R, C, K3, K2] through the (d) step that t2's edge gives"
    (cycle? == some [key2, key1, keyR, keyC, key3, key2])
  done.resolve (Job.pure ()).task.get

/--
Tc, a task of C, joins K0. D, a running task of D, hits C. X2 and H, tasks of X, hold D; X's job is H, which has no
edges and ends unheld, so it is outside X's job closure, while X2 keeps running. G and G2, tasks of G, hit Y; G's
creation ends, G ends unheld and G2 keeps running, so G2's settled edge covers G's step into Y at G's record. K0's
creation conses an edge into X whose check has not run. F, a task of F whose work has ended, so that its links wait
as kept links, holds G and H: G's step into Y is no element, and from key X, which K0 reaches, no edge is new, since
D's edge counted through X2's link and H has none; G's edge is new by identity from key G, so rule 1 holds and the
check refuses the cycle through H's link or X's job.
-/
def droppedEntry (tally : IO.Ref (Nat × Nat)) : IO Unit := do
  let label := "droppedEntry"
  let res ← StoreReservations.new
  let w0 ← reserve res key0
  let wC ← reserve res keyC
  let (resTc, _, _) ← (withWork res wC).withToken [] (enter := true)
  completeCreation res wC keyC
  let wD ← reserve res keyD
  let (resD, tokD, _) ← (withWork res wD).withToken [] (enter := true)
  let atD ← hit res resD wD keyC
  completeCreation res wD keyD
  let wX ← reserve res keyX
  let (_, _, atX2) ← (withWork res wX).withToken tokD.toList (enter := true)
  let (resH, tokH, atH) ← (withWork res wX).withToken tokD.toList (enter := true)
  let doneX : IO.Promise (JobResult Unit) ← IO.Promise.new
  publishRunning res wX keyX tokH doneX
  resH.finishWork
  let wG ← reserve res keyG
  let (resG, tokG, _) ← (withWork res wG).withToken [] (enter := true)
  let (resG2, _, _) ← (withWork res wG).withToken [] (enter := true)
  let atG ← hit res resG wG keyY
  let atG2 ← hit res resG2 wG keyY
  completeCreation res wG keyG
  resG.finishWork
  let j ← join resTc key0 [key0, keyC]
  expect tally label "the hits and X's holds close nothing, and Tc's join of K0 is accepted"
    (atD.isNone && atX2.isNone && atH.isNone && atG.isNone && atG2.isNone && (j matches .ok _))
  pendingEdge w0 keyX
  let wF ← reserve res keyF
  endWork wF
  let (_, _, cycle?) ← (withWork res wF).withToken (tokG.toList ++ tokH.toList) (enter := true)
  IO.println s!"     {label}: cycle {cycle?}"
  expect tally label "F's hold is refused, naming [K0, X, X, C, K0] or [K0, X, D, C, K0]"
    (cycle? == some [key0, keyX, keyX, keyC, key0] || cycle? == some [key0, keyX, keyD, keyC, key0])
  doneX.resolve (Job.pure ()).task.get

script lifeApi do
  let tally ← IO.mkRef (0, 0)
  for run in [presentWork, holdWhileWorkRuns, keptThenMoved, cycleBeforeEntry, cycleAfterMove,
      stackSameLife, stackLaterLife, wrongInputs, snapshotThroughBind, keptLinkHold, olderAttempt,
      admittedHoldEpoch, holdForeignCycle, holdThroughPending, holdOwnEdge, entrantOnlyRecord, manyKeys,
      scheduleB, rootStackKey, startRecord, s8Closure, s8Inner, s8Snapshot, newSnapRace, faKept,
      creationSplice, joinScanSplice, joinSecondSplice, publishFirstWalk, chainTokenNode, missedPerElement,
      sameLifeSplice, r3aRevert, sharedHolderStep, sharedEdgeStep, keptEdgeGoal, innerHolderNode, emptyStamps,
      pendingPairStep, revivedPairToken, droppedEntry] do
    run tally
  let (passed, failed) ← tally.get
  IO.println s!"store life API: {passed + failed} checks, {failed} failed"
  return if failed == 0 then 0 else 1

/--
C joins K1 in K0's first life. F, a task of K2, keeps C counting after C and K0's job end, so C's own edge into K1 is
kept. K1's task hits stored K0 while K0 has no live record. E enters K0's second life, then H holds C from that life:
K0 becomes a new holder closer of C's still-counted join of K1. The cycle starts at its joined key, K1.
-/
def row22KeptOwn (tally : IO.Ref (Nat × Nat)) : IO Unit := do
  let label := "row22KeptOwn"
  let res ← StoreReservations.new
  let w0 ← reserve res key0
  let w1 ← reserve res key1
  let w2 ← reserve res key2
  let (resC, tokC, _) ← (withWork res w0).withToken [] (enter := true)
  let (resT, tokT, _) ← (withWork res w1).withToken [] (enter := true)
  let j ← join resC key1 [key1, key0]
  expect tally label "C's join of reserved K1 is accepted" (j matches .ok _)
  let (_, tokF, atF) ← (withWork res w2).withToken tokC.toList (enter := true)
  expect tally label "F's hold of C closes nothing" atF.isNone
  let store ← IO.mkRef ({} : BuildStore)
  let done1 : IO.Promise (JobResult (BuildData key1)) ← IO.Promise.new
  let job1 : Job (BuildData key1) := {
    task := done1.result?.map (·.getD (.error 0 {})), caption := "", kind := .anonymous, token? := tokT}
  let .ok promise1? ← res.publishJob key1 w1 job1 store
    | throw <| IO.userError "row22KeptOwn: K1's publication was refused"
  if let some promise := promise1? then promise.resolve (.ok job1)
  res.leavePublished w1 job1.task
  resC.finishWork
  let job : Job (BuildData key0) :=
    {task := Task.pure (.error 0 {}), caption := "", kind := .anonymous}
  let .ok promise? ← res.publishJob key0 w0 job store
    | throw <| IO.userError "row22KeptOwn: K0's publication was refused"
  if let some promise := promise? then promise.resolve (.ok job)
  res.leavePublished w0 job.task
  let (links0, keptLinksC, oldLife) ← tableView res w0.id (taskId tokC)
  let kept ← res.locked do
    res.close
    StoreReservations.onTable do return (← ReservationTable.TableStore.kept? (taskId tokC)).getD []
  let keptIs1 := match kept with
    | [.key k] => k.key == key1
    | _ => false
  let (cDone, cMarked, cHolders) ← match resC.scope with
    | .task cell => do
      let done ← cell.done.get
      let marked ← cell.reachesJoin.get
      let holders ← cell.holders.get
      pure (done, marked, holders)
    | _ => pure (false, false, [])
  let cCounts := ((← res.token (taskId tokC)).map (·.live)).getD false
  let offLiveList ← liveRecords res key0
  expect tally label "K0's life 0 ended; C counts through F with its own edge kept and no kept links"
    (oldLife == some 0 && (← w0.life) == 1 && (← shares w0) == 0 && offLiveList.isEmpty &&
      (← w0.edges.get).isEmpty && links0.isEmpty && keptLinksC.isNone && keptIs1 &&
      cDone && cMarked && cCounts && cHolders == [taskId tokF])
  let stored0 := ((← store.get).getHashed? (StoreKey.of key0).hash key0).isSome
  let atT ← hit res resT w1 key0
  expect tally label "T's hit of stored K0 closes nothing while K0 has no live record" (stored0 && atT.isNone)
  let (_, _, atE) ← (withWork res w0).withToken [] (enter := true)
  let (links1, _, life1) ← tableView res w0.id (taskId tokC)
  let joinCounts ← match j with
    | .ok id => res.locked do
      let s ← get
      let life ← StoreReservations.joinLife s id
      let joins ← StoreReservations.onTable ReservationTable.TableStore.joins
      return (joins[id]?).any fun joined =>
        joined.counted && joined.target == w1.id && joined.owner? == some w0.id &&
          joined.scope? == some (taskId tokC) && life == .live
    | .error _ => pure false
  expect tally label "E keeps K0's life 1 running; C's join of K1 still counts and the gate is closed"
    (atE.isNone && life1 == some 1 && (← w0.life) == 1 && (← shares w0) == 1 &&
      !(← workEnded res w0) && links1.isEmpty && (← w0.edges.get).isEmpty &&
      joinCounts && (← res.liveJoins.get) == 1 && (← res.gate.get) % 2 == 1)
  let (_, tokH, cycle?) ← (withWork res w0).withToken tokC.toList (enter := true)
  IO.println s!"     {label}: cycle {cycle?}"
  expect tally label "H's hold is refused, naming [K1, K0, K1]" (cycle? == some [key1, key0, key1])
  let (linksAfter, keptH, _) ← tableView res w0.id (taskId tokH)
  expect tally label "H took no share and its refused link is gone"
    ((← shares w0) == 1 && linksAfter.isEmpty && keptH.isNone)
  done1.resolve (.error 0 {})

script lifeApiRow22 do
  let tally ← IO.mkRef (0, 0)
  row22KeptOwn tally
  let (passed, failed) ← tally.get
  IO.println s!"store life API (row22KeptOwn): {passed + failed} checks, {failed} failed"
  return if failed == 0 then 0 else 1
