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
* `manyKeys`: reserves past a rehash of the table's key cells and past its first chunk of record
  cells; every key still finds its own record, with its work, and no two records share an id.
-/

open Lake DSL

package storeOnceLifeApi

def keyA : BuildKey := .module `A
def keyB : BuildKey := .module `B
def keyC : BuildKey := .module `C
def keyK : BuildKey := .module `K
def keyY : BuildKey := .module `Y
def keyD : BuildKey := .module `D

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

script lifeApi do
  let tally ← IO.mkRef (0, 0)
  for run in [presentWork, holdWhileWorkRuns, keptThenMoved, cycleBeforeEntry, cycleAfterMove,
      stackSameLife, stackLaterLife, wrongInputs, snapshotThroughBind, keptLinkHold, manyKeys] do
    run tally
  let (passed, failed) ← tally.get
  IO.println s!"store life API: {passed + failed} checks, {failed} failed"
  return if failed == 0 then 0 else 1
