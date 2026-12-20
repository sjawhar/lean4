import Lake

/-!
LINUX-3839: edge and join lifetimes through constructor tokens, held joins, ended work,
public leases, internal runners, snapshot hits and outer stack frames.
-/

open System Lean Lake DSL

package storeOnceEdges

structure RevivalState where
  r1Ready : IO.Promise Unit
  startR1 : IO.Promise Unit
  r1Unblocked : IO.Ref Bool
  r2Ready : IO.Promise Unit
  startR2 : IO.Promise Unit
  r2Unblocked : IO.Ref Bool
  r2Entered : IO.Ref Bool
  revivalBlocked : IO.Ref Bool
  r2BeforeRevival : IO.Ref Bool
  r1 : Job Unit
  r2 : Job Unit

structure HeldState where
  first : IO.Ref (Option (Job Unit))
  second : IO.Ref (Option (Job Unit))
  handed : IO.Ref (Option (Job Unit))
  handedOn : IO.Ref (Option (Job (Job Unit)))
  chained : IO.Ref (Option (Job (Job Unit)))
  watched : IO.Ref (Option OpaqueJob)
  watchedNext : IO.Ref (Option OpaqueJob)
  snapshot : IO.Ref (Option BuildStore)
  revival : IO.Ref (Option RevivalState)

def variant : IO String := return (← IO.getEnv "LATCH_CASE").getD ""

def gateFile (name : String) : IO FilePath := do
  let some dir ← IO.getEnv "STORE_ONCE_GATE_DIR"
    | throw <| IO.userError "STORE_ONCE_GATE_DIR is not set"
  return FilePath.mk dir / name

def signal (name : String) : IO Unit := do
  IO.FS.writeFile (← gateFile name) ""

def event (line : String) : IO Unit := do
  IO.FS.withFile (← gateFile "events.log") .append (·.putStrLn line)

-- `IO.sleep` keeps its pool worker, while a pool task blocked in `IO.wait` lets the task manager
-- start another; so each latch polls on a dedicated thread and its caller waits for it. The
-- `FetchM` form runs inline (`toFnInline`): the caller holds its record while it waits, and `toFn`
-- would lease a new cell.
def onDedicated (loop : IO α) : IO α := do
  match ← IO.wait (← IO.asTask (prio := .dedicated) loop) with
  | .ok a => return a
  | .error e => throw e

def onDedicatedFetch (loop : FetchM α) : FetchM α :=
  .ofFn fun fetch pkg? stack store ctx log => do
    IO.wait (← BaseIO.asTask (prio := .dedicated) (loop.toFnInline fetch pkg? stack store ctx log))

def waitFor (name : String) : IO Unit := onDedicated do
  let path ← gateFile name
  let start ← IO.monoMsNow
  while !(← path.pathExists) do
    if (← IO.monoMsNow) - start ≥ 60000 then
      throw <| IO.userError s!"{← variant}: gate timed out: {name}"
    IO.sleep 10

def waitFinished (label : String) (job : Job α) : IO Unit := onDedicated do
  let start ← IO.monoMsNow
  while !(← IO.hasFinished job.task) do
    if (← IO.monoMsNow) - start ≥ 60000 then
      throw <| IO.userError s!"{← variant}: task latch timed out: {label}"
    IO.sleep 10
  event s!"{label} ended"

def waitStored (ref : IO.Ref (Option (Job Unit))) : IO (Job Unit) := onDedicated do
  let start ← IO.monoMsNow
  while true do
    if let some job ← ref.get then return job
    if (← IO.monoMsNow) - start ≥ 60000 then
      throw <| IO.userError s!"{← variant}: stored job latch timed out"
    IO.sleep 10
  throw <| IO.userError s!"{← variant}: stored job latch ended"

def recordingRaise (name : String) (act : FetchM α) : FetchM α := do
  try act catch pos =>
    signal s!"raised-{name}"
    event s!"fetch raised {name}"
    throw pos

def waitCounts (pkg : Package) (name : Name) (made joined : Nat) :
    FetchM Bool := onDedicatedFetch do
  let key := (pkg.facet name).key
  let raised ← gateFile s!"raised-{name}"
  let start ← IO.monoMsNow
  while true do
    let (gotMade, gotJoined, _) ← reservationCounts key
    if gotMade ≥ made && gotJoined ≥ joined then
      event s!"counts {key} reservations={gotMade} joins={gotJoined}"
      return true
    if ← raised.pathExists then return false
    if (← IO.monoMsNow) - start ≥ 60000 then
      error s!"{← variant}: counts latch timed out: {key}, reservations={gotMade}, joins={gotJoined}"
    IO.sleep 10
  return false

def waitNoLive (key : BuildKey) : FetchM Unit := onDedicatedFetch do
  let start ← IO.monoMsNow
  while true do
    let (_, _, live) ← reservationCounts key
    if live == 0 then
      event s!"no live record {key}"
      return
    if (← IO.monoMsNow) - start ≥ 60000 then
      error s!"{← variant}: record latch timed out: {key}, live={live}"
    IO.sleep 10

package_data state : HeldState
package_data k : Unit
package_data l : Unit
package_data a : Unit
package_data b : Unit
package_data c : Unit
package_data m : Unit
package_data w : Unit
package_data x : Unit
package_data y : Unit
package_data z : Unit
package_data l2 : Unit
package_data o : Unit
package_data p : Unit
package_data q : Unit

-- A completed memoized job shares local refs without a lakefile initializer or a live work edge.
@[«package_facet»] def stateFacet : PackageFacetDecl :=
  ⟨`package.state, mkFacetJobConfig fun _ => do
    let first ← IO.mkRef (none : Option (Job Unit))
    let second ← IO.mkRef (none : Option (Job Unit))
    let handed ← IO.mkRef (none : Option (Job Unit))
    let handedOn ← IO.mkRef (none : Option (Job (Job Unit)))
    let chained ← IO.mkRef (none : Option (Job (Job Unit)))
    let watched ← IO.mkRef (none : Option OpaqueJob)
    let watchedNext ← IO.mkRef (none : Option OpaqueJob)
    let snapshot ← IO.mkRef (none : Option BuildStore)
    let revival ← IO.mkRef (none : Option RevivalState)
    return .pure {first, second, handed, handedOn, chained, watched, watchedNext, snapshot, revival}⟩

def sharedState (pkg : Package) : FetchM HeldState := do
  (← (pkg.facet `state).fetch).await

def stored (ref : IO.Ref (Option (Job Unit))) : FetchM (Job Unit) := do
  let some job ← ref.get | error "missing stored job"
  return job

def storedC (pkg : Package) : FetchM (Job (Job Unit)) := do
  let some c ← (← sharedState pkg).handedOn.get | error "missing C"
  return c

def storedD (pkg : Package) : FetchM (Job (Job Unit)) := do
  let some d ← (← sharedState pkg).chained.get | error "missing D"
  return d

def waitC (pkg : Package) : FetchM Unit := do
  waitFinished "C" (← storedC pkg)

def waitWatched (pkg : Package) (label : String) : FetchM Unit := do
  let some job ← (← sharedState pkg).watched.get | error "missing watched job"
  waitFinished label job

def snapshotFetchK (snapshot : BuildStore) (pkg : Package) : FetchM (Job Unit) := do
  unless (snapshot.getInfo? (pkg.facet `k) (α := Unit)).isSome do
    error "expected a snapshot hit on K"
  fetchFrom snapshot (pkg.facet `k)

def snapshotFetchL (snapshot : BuildStore) (pkg : Package) : FetchM (Job Unit) := do
  unless (snapshot.getInfo? (pkg.facet `l) (α := Unit)).isSome do
    error "expected a snapshot hit on L"
  fetchFrom snapshot (pkg.facet `l)

def snapshotFetchX (snapshot : BuildStore) (pkg : Package) : FetchM (Job Unit) := do
  unless (snapshot.getInfo? (pkg.facet `x) (α := Unit)).isSome do
    error "expected a snapshot hit on X"
  fetchFrom snapshot (pkg.facet `x)

def waitL2Published (pkg : Package) : FetchM Unit := onDedicatedFetch do
  let start ← IO.monoMsNow
  while true do
    if ((← getBuildStoreSnapshot).getInfo? (pkg.facet `l2) (α := Unit)).isSome then return
    if (← IO.monoMsNow) - start ≥ 60000 then
      error s!"{← variant}: L2 publication latch timed out"
    IO.sleep 10

def joinA (pkg : Package) : FetchM (Job Unit) := do
  discard <| waitCounts pkg `a 1 0
  recordingRaise "a" (pkg.facet `a).fetch

-- `c` returns A's joined job as its value, so later constructors can hand that job on.
def startC (pkg : Package) : FetchM (Job (Job Unit)) := do
  let _ : OptDataKind (Job Unit) := .anonymous
  let c ← Job.async (prio := .dedicated) do return ← joinA pkg
  (← sharedState pkg).handedOn.set (some c)
  return c

def startRaw (act : FetchM Unit) (gate? : Option String := none) : FetchM (Job Unit) :=
  .ofFn fun fetch pkg? stack store ctx log => do
    let run : BaseIO (JobResult Unit) := do
      if let some gate := gate? then
        if let .error e ← EIO.toBaseIO (waitFor gate) then
          return .error 0 {log := ⟨#[.error e.toString]⟩}
      match ← act.toFn fetch pkg? stack store ctx {} with
      | .ok _ log => return .ok () {log}
      | .error pos log => return .error pos {log}
    let task ← IO.asTask (prio := .dedicated) do run
    let task := task.map (sync := true) fun
      | .ok result => result
      | .error e => .error 0 {log := ⟨#[.error e.toString]⟩}
    return .ok (Job.ofTask task) log

def startRawPromised (ready start : IO.Promise Unit) (unblocked : IO.Ref Bool)
    (act : FetchM Unit) : FetchM (Job Unit) :=
  .ofFn fun fetch pkg? stack store ctx log => do
    let run : BaseIO (JobResult Unit) := do
      ready.resolve ()
      discard <| IO.wait start.result!
      unblocked.set true
      match ← act.toFn fetch pkg? stack store ctx {} with
      | .ok _ log => return .ok () {log}
      | .error pos log => return .error pos {log}
    let task ← IO.asTask (prio := .dedicated) do run
    let task := task.map (sync := true) fun
      | .ok result => result
      | .error e => .error 0 {log := ⟨#[.error e.toString]⟩}
    return .ok (Job.ofTask task) log

def finishedSnapshot (v : String) : Bool :=
  v == "snapshotFinished" || v == "snapshotFinishedHeld"

def isSnapshot (v : String) : Bool :=
  finishedSnapshot v || v == "snapshotUnfinished" || v == "snapshotUnfinishedReordered" ||
  v == "snapshotHeldDetached"

def chainedJoin (v : String) : Bool :=
  v == "handedOnAcrossKeys-joinDuringCreation-chain" ||
  v == "handedOnAcrossKeys-joinDuringCreation-chainRevived"

def joinDuring (v : String) : Bool :=
  v == "handedOnAcrossKeys-joinDuringCreation" || chainedJoin v

def holdsWhileRunning (v : String) : Bool :=
  v == "handedOnAcrossKeys-holdWhileRunning" || v == "handedOnAcrossKeys-holdWhileRunning-joiningKey"

def isAcross (v : String) : Bool :=
  v == "handedOnAcrossKeys-storedFirst" || v == "handedOnAcrossKeys-joinFirst" ||
  v == "handedOnAcrossKeys-zipHolder" || v == "handedOnAcrossKeys-secondHolder" ||
  v == "handedOnAcrossKeys-fetchesEndedKey" || v == "handedOnAcrossKeys-fetchesEndedChain" ||
  v == "handedOnAcrossKeys-storeHitHolder" || joinDuring v || holdsWhileRunning v ||
  v == "handedOnAcrossKeys-chainCycle" || v == "handedOnAcrossKeys-outerKey" ||
  v == "handedOnAcrossKeys-holderChain"

def endedChain (v : String) : Bool :=
  v == "handedOnAcrossKeys-fetchesEndedChain" || v == "handedOnAcrossKeys-chainCycle"

def polledByA (v : String) : Bool :=
  v == "handedOnByBind" || v == "awaitedInBody"

def heldLater (v : String) : Bool :=
  v == "laterHold" || v == "laterHoldChain" || v == "laterHoldChain-three" ||
  v == "innerCombineHold"

def isInternalRunner (v : String) : Bool :=
  v == "internalRunnerEndedJoin-async" || v == "internalRunnerEndedJoin-mapM" ||
  v == "internalRunnerEndedJoin-bindM" || v == "internalRunnerEndedJoin-sync" ||
  v == "internalRunnerEndedJoin-ensureJob" || v == "internalRunnerEndedJoin-runFetchM" ||
  v == "internalRunnerEndedJoin-runJobM" || v == "internalRunnerEndedJoin-runSpawnM"

def startInternalJoin (pkg : Package) (v : String) : FetchM (Job Unit) := do
  match v with
  | "internalRunnerEndedJoin-async" =>
    Job.async (prio := .dedicated) do
      discard <| joinA pkg
      signal "fetch-returned"
  | "internalRunnerEndedJoin-mapM" =>
    (Job.pure ()).mapM (prio := .dedicated) fun _ => do
      discard <| joinA pkg
      signal "fetch-returned"
  | "internalRunnerEndedJoin-bindM" =>
    (Job.pure ()).bindM (prio := .dedicated) fun _ => do
      discard <| joinA pkg
      signal "fetch-returned"
      return Job.pure ()
  | "internalRunnerEndedJoin-sync" =>
    Job.async (prio := .dedicated) do
      discard <| Job.sync do
        discard <| joinA pkg
        signal "fetch-returned"
  | "internalRunnerEndedJoin-ensureJob" =>
    Job.async (prio := .dedicated) do
      discard <| ensureJob do
        discard <| joinA pkg
        signal "fetch-returned"
        return Job.pure ()
  | "internalRunnerEndedJoin-runFetchM" =>
    Job.async (prio := .dedicated) do
      JobM.runFetchM do
        discard <| joinA pkg
        signal "fetch-returned"
  | "internalRunnerEndedJoin-runJobM" =>
    Job.async (prio := .dedicated) do
      let body : JobM Unit := do
        discard <| joinA pkg
        signal "fetch-returned"
      JobM.runFetchM (FetchM.runJobM body)
  | "internalRunnerEndedJoin-runSpawnM" =>
    Job.async (prio := .dedicated) do
      let sp : SpawnM (Job Unit) := Job.sync do
        discard <| joinA pkg
        signal "fetch-returned"
      discard <| JobM.runSpawnM sp
  | _ => error s!"unknown internalRunnerEndedJoin selector: {v}"

@[«package_facet»] def kFacet : PackageFacetDecl :=
  ⟨`package.k, mkFacetJobConfig fun pkg => do
    event "creation k"
    let state ← sharedState pkg
    match ← variant with
    | "rejectedInnerRollback" =>
      let c : Job Unit ← Job.async (prio := .dedicated) do
        discard <| joinA pkg
      state.second.set (some c)
      let b ← (Job.pure ()).bindM (prio := .dedicated) fun _ => do
        waitFor "rollback-return-c"
        event "B callback returns ended C"
        return c
      state.first.set (some b)
      return b
    | "publicationCycle" =>
      let ja ← stored state.first
      signal "k-paused"
      waitFor "k-publish"
      event "K publishes JA intact"
      return ja
    | "sameRecordEdgeRevival" =>
      let _ : OptDataKind (Job Unit) := .anonymous
      let e : Job (Job Unit) ← Job.async (prio := .dedicated) do
        let xj : Job Unit ← (pkg.facet `x).fetch
        let (made, joined, _) ← reservationCounts (pkg.facet `x).key
        event s!"E hit X reservations={made} joins={joined}"
        return xj
      state.handedOn.set (some e)
      waitFinished "E" e
      let u ← Job.async (prio := .dedicated) do
        waitFor "u-go"
        event "U revives E through mapM"
        let h ← e.mapM fun xj => xj.await
        discard h.await
      state.first.set (some u)
      return u
    | "concurrentPublicRevival" =>
      let r1Ready ← IO.Promise.new
      let startR1 ← IO.Promise.new
      let r1Unblocked ← IO.mkRef false
      let r2Ready ← IO.Promise.new
      let startR2 ← IO.Promise.new
      let r2Unblocked ← IO.mkRef false
      let r2Entered ← IO.mkRef false
      let revivalBlocked ← IO.mkRef false
      let r2BeforeRevival ← IO.mkRef false
      let r1 ← startRawPromised r1Ready startR1 r1Unblocked do
        let (_, _, live) ← reservationCounts (pkg.facet `k).key
        if live == 0 then error "R1 saw unrevived K"
        event "R1 saw live K"
      let r2 ← startRawPromised r2Ready startR2 r2Unblocked do
        if ← revivalBlocked.get then
          r2BeforeRevival.set true
          event "R2 entered action before K revival"
        r2Entered.set true
        let (_, _, live) ← reservationCounts (pkg.facet `k).key
        if live == 0 then error "R2 saw unrevived K"
        event "R2 saw live K"
      state.revival.set (some {
        r1Ready, startR1, r1Unblocked, r2Ready, startR2, r2Unblocked,
        r2Entered, revivalBlocked, r2BeforeRevival, r1, r2})
      return .pure ()
    | "holderFailurePrecedence" =>
      let e ← Job.async (prio := .dedicated) do
        discard <| (pkg.facet `b).fetch
        event "E hit B"
        signal "e-hit-b"
        waitFor "e-fail-go"
        error "E distinct later failure"
      state.first.set (some e)
      waitFor "e-hit-b"
      return .pure ()
    | "noJoinWaitCycle" =>
      return ← Job.async (prio := .dedicated) do
        waitFor "go-mutual"
        let aj ← (pkg.facet `a).fetch
        let (made, joined, _) ← reservationCounts (pkg.facet `a).key
        event s!"K hit stored A reservations={made} joins={joined}"
        signal "k-hit-a"
        discard aj.await
    | "snapshotThroughBind" =>
      let xj : Job Unit ← (pkg.facet `x).fetch
      xj.bindM fun _ => do
        let ij ← Job.async (prio := .dedicated) do
          discard <| waitCounts pkg `y 1 0
          discard <| (← recordingRaise "y" (pkg.facet `y).fetch).await
        waitFor "p"
        return ij
    | "handedOnByBind" =>
      let c ← startC pkg
      c.bindM pure
    | "handedOnByZip" =>
      let _ : OptDataKind (Job Unit) := .anonymous
      let c ← startC pkg
      (c.zipWith (fun aj _ => aj) (Job.pure ())).bindM pure
    | "handedOnByCollection" =>
      let c ← startC pkg
      let z := Job.collectArray #[c]
      z.bindM fun a => pure a[0]!
    | "handedOnTwice" =>
      let _ : OptDataKind (Job Unit) := .anonymous
      let c ← startC pkg
      let m ← c.mapM pure
      state.watched.set (some m.toOpaque)
      m.bindM pure
    | "laterHold" =>
      let c ← startC pkg
      let x ← Job.async (prio := .dedicated) do waitFor "px"
      x.bindM fun _ => do
        let b' ← c.bindM fun aj => pure (Job.ofTask aj.task)
        pure (Job.ofTask b'.task)
    | "laterHoldChain" =>
      let _ : OptDataKind (Job Unit) := .anonymous
      let c ← startC pkg
      let m ← c.mapM pure
      state.watched.set (some m.toOpaque)
      let x ← Job.async (prio := .dedicated) do waitFor "px"
      x.bindM fun _ => m.bindM pure
    | "laterHoldChain-three" =>
      let _ : OptDataKind (Job Unit) := .anonymous
      let c ← startC pkg
      let n ← c.mapM pure
      state.watchedNext.set (some n.toOpaque)
      let m ← n.mapM pure
      state.watched.set (some m.toOpaque)
      let x ← Job.async (prio := .dedicated) do waitFor "px"
      x.bindM fun _ => m.bindM pure
    | "innerCombineHold" =>
      let _ : OptDataKind (Job Unit) := .anonymous
      let c ← startC pkg
      let x ← Job.async (prio := .dedicated) do waitFor "px"
      let inner ← x.bindM fun _ => pure (c.zipWith (fun aj _ => aj) (Job.pure ()))
      inner.bindM pure
    | "awaitedInBody" =>
      let c ← startC pkg
      Job.async (prio := .dedicated) do
        let aj ← c.await
        aj.await
    | "tokenlessJob" =>
      let _ : OptDataKind (Job Unit) := .anonymous
      let c : Job (Job Unit) ← Job.async (prio := .dedicated) do return ← (pkg.facet `z).fetch
      state.handedOn.set (some c)
      let b ← c.bindM pure
      return Job.ofTask (b.task.map id)
    | "detachedEdgeEnds" =>
      let e ← Job.async (prio := .dedicated) do discard <| (pkg.facet `x).fetch
      state.watched.set (some e.toOpaque)
      let u ← Job.async (prio := .dedicated) do waitFor "finish-u"
      state.first.set (some u)
      return .pure ()
    | "rawWorkEdge" =>
      let raw ← startRaw do
        let zj ← (pkg.facet `z).fetch
        let (made, joined, _) ← reservationCounts (pkg.facet `z).key
        event s!"J hit Z reservations={made} joins={joined}"
        signal "j-hit-z"
        discard zj.await
      state.first.set (some raw)
      waitFor "j-hit-z"
      return .pure ()
    | "fallbackSnapshot" =>
      let raw ← startRaw do discard <| joinA pkg
      state.watched.set (some raw.toOpaque)
      return ← Job.async (prio := .dedicated) do
        waitFor "j-go"
        discard <| (pkg.facet `a).fetch
    | "leaseOwnerCreationEdge" =>
      -- A returns `j`, so A waits on K's work; once T ends, d-raw's fallback keeps T's join edge from K
      -- to A, so this hit of A closes `[a, k, a]`.
      let raw ← startRaw do discard <| joinA pkg
      let j ← Job.async (prio := .dedicated) do waitFor "k-hit-a"
      state.first.set (some j)
      waitFinished "T" raw
      try
        discard <| (pkg.facet `a).fetch
        let (made, joined, _) ← reservationCounts (pkg.facet `a).key
        event s!"K hit A reservations={made} joins={joined}"
      finally
        signal "k-hit-a"
      return j
    | "handedOffJoin" =>
      let u ← Job.async (prio := .dedicated) do
        discard (← waitStored state.handed).await
      let j ← Job.async (prio := .dedicated) do
        let aj ← try joinA pkg catch pos =>
          signal "fetch-returned"
          throw pos
        signal "fetch-returned"
        state.handed.set (some aj)
      state.watched.set (some j.toOpaque)
      return u
    | "rawEscapedWait" =>
      let aj ← joinA pkg
      let task ← IO.asTask (prio := .dedicated) do aj.wait
      let task := task.map (sync := true) fun
        | .ok result => result
        | .error e => .error 0 {log := ⟨#[.error e.toString]⟩}
      state.first.set (some (Job.ofTask task))
      return .pure ()
    | v =>
      if finishedSnapshot v then return ← waitStored state.first
      if isInternalRunner v then
        let u ← Job.async (prio := .dedicated) do waitFor "finish-u"
        state.first.set (some u)
        let j ← startInternalJoin pkg v
        state.watched.set (some j.toOpaque)
        return .pure ()
      if v == "handedOnAcrossKeys-storeHitHolder" then
        let _ : OptDataKind (Job Unit) := .anonymous
        let e : Job (Job Unit) ← Job.async (prio := .dedicated) do return ← (pkg.facet `b).fetch
        state.handedOn.set (some e)
        return e.map fun _ => ()
      if endedChain v then
        let _ : OptDataKind (Job Unit) := .anonymous
        let c ← startC pkg
        let m ← c.mapM pure
        state.chained.set (some m)
        state.watched.set (some m.toOpaque)
        return m.map fun _ => ()
      if holdsWhileRunning v then
        let _ : OptDataKind (Job Unit) := .anonymous
        let c ← Job.async (prio := .dedicated) do
          waitFor "pc"
          return ← joinA pkg
        state.handedOn.set (some c)
        return c.map fun _ => ()
      if chainedJoin v then
        let _ : OptDataKind (Job Unit) := .anonymous
        let c ← startC pkg
        let m ← c.mapM pure
        let d ← m.mapM fun aj => do
          if v == "handedOnAcrossKeys-joinDuringCreation-chain" then waitFor "pd"
          pure aj
        state.chained.set (some d)
        state.watched.set (some d.toOpaque)
        if v == "handedOnAcrossKeys-joinDuringCreation-chainRevived" then
          state.handed.set (some (← startRaw (pure ()) (some "run-r")))
        return d.map fun _ => ()
      if isAcross v then
        let c ← startC pkg
        return c.map fun _ => ()
      error s!"K has no creation for {v}"⟩

def startD (pkg : Package) (v : String) : FetchM (Job Unit) := do
  if v == "snapshotHeldDetached" then
    let e ← Job.async (prio := .dedicated) do
      discard <| (pkg.facet `m).fetch
      signal "d-fetched-m"
      waitFor "finish-d"
    return ← e.mapM pure
  Job.async (prio := .dedicated) do
    if v == "snapshotUnfinishedReordered" then
      -- W's creation waits for this fetch, so M's join of W and W's snapshot edge to J are live when the
      -- hit adds `L → M`, and the later-fetch check walks from W through J's token to L's record.
      discard <| waitCounts pkg `w 1 1
      try
        discard <| (pkg.facet `m).fetch
      catch pos =>
        signal "d-fetched-m"
        throw pos
      event "D hit M during W's join"
    else
      discard <| (pkg.facet `m).fetch
    signal "d-fetched-m"
    waitFor "finish-d"

@[«package_facet»] def lFacet : PackageFacetDecl :=
  ⟨`package.l, mkFacetJobConfig fun pkg => do
    event "creation l"
    let state ← sharedState pkg
    let v ← variant
    if v == "holderFailurePrecedence" then
      discard <| waitCounts pkg `l 1 1
      let e ← stored state.first
      return ← e.mapM fun _ => pure ()
    if isAcross v then
      if v == "handedOnAcrossKeys-joinFirst" then
        waitC pkg
        waitNoLive (pkg.facet `k).key
        discard <| waitCounts pkg `l 1 1
      if v == "handedOnAcrossKeys-storeHitHolder" then
        discard <| waitCounts pkg `l 1 1
      if !holdsWhileRunning v then discard <| (pkg.facet `k).fetch
      if endedChain v || v == "handedOnAcrossKeys-holderChain" then
        let some m ← state.chained.get | error "missing M"
        return ← m.bindM pure
      let c ← if chainedJoin v then storedD pkg
        else storedC pkg
      if v == "handedOnAcrossKeys-storeHitHolder" then
        return ← c.bindM fun bj => pure (Job.ofTask bj.task)
      if joinDuring v then
        let b ← c.bindM fun aj => pure (Job.ofTask aj.task)
        if v == "handedOnAcrossKeys-joinDuringCreation-chain" then
          signal "pd"
          waitFinished "D" (← storedD pkg)
          waitNoLive (pkg.facet `k).key
        if v == "handedOnAcrossKeys-joinDuringCreation-chainRevived" then
          signal "run-r"
          waitFinished "R" (← stored state.handed)
          waitNoLive (pkg.facet `k).key
        signal "l-held"
        discard <| waitCounts pkg `l 1 1
        return b
      if v == "handedOnAcrossKeys-zipHolder" then
        let _ : OptDataKind (Job Unit) := .anonymous
        return ← (c.zipWith (fun aj _ => aj) (Job.pure ())).bindM pure
      if v == "handedOnAcrossKeys-joinFirst" then
        return ← c.bindM fun aj => pure (Job.ofTask aj.task)
      if holdsWhileRunning v then
        let b ← c.bindM pure
        state.first.set (some b)
        return Job.ofTask (b.task.map id)
      return ← c.bindM pure
    unless isSnapshot v do return ← stored state.first
    if finishedSnapshot v then
      let j ← Job.async (prio := .dedicated) do
        discard <| (pkg.facet `m).fetch
        signal "j-fetched-m"
        waitFor "finish-j"
      state.first.set (some j)
      -- A live holder keeps J's token counting after J ends, so only the snapshot's own end
      -- check stops W's snapshot edge.
      if v == "snapshotFinishedHeld" then
        state.second.set (some (← j.mapM fun _ => waitFor "finish-l"))
      signal "j-published"
      waitFor "finish-l"
      return .pure ()
    state.second.set (some (← startD pkg v))
    let j ← Job.async (prio := .dedicated) do waitFor "finish-j"
    state.first.set (some j)
    return j⟩

@[«package_facet»] def l2Facet : PackageFacetDecl :=
  ⟨`package.l2, mkFacetJobConfig fun pkg => do
    event "creation l2"
    discard <| waitCounts pkg `l2 1 1
    discard <| (pkg.facet `k).fetch
    let c ← storedC pkg
    Job.async (prio := .dedicated) do
      waitFor "l2-hold-go"
      let b2 ← c.bindM fun aj => pure (Job.ofTask aj.task)
      unless ← IO.hasFinished b2.task do
        error "L2 delayed hold was not rejected at once"
      match ← b2.wait with
      | .ok _ _ => error "L2 delayed hold unexpectedly succeeded"
      | .error _ s =>
        unless (s.log.toString.splitOn "build cycle detected:").length > 1 do
          error s!"L2 delayed hold failed without cycle: {s.log.toString}"
      event "L2 delayed hold rejected at once"
      discard b2.await⟩

-- `K` is made in `O`'s creation, so `c`'s join has `O` on its stack while `O`'s job waits.
@[«package_facet»] def oFacet : PackageFacetDecl :=
  ⟨`package.o, mkFacetJobConfig fun pkg => do
    event "creation o"
    discard <| (pkg.facet `k).fetch
    return ← Job.async (prio := .dedicated) do waitFor "o-release"⟩

-- `P`'s task `m` holds `c`, and `L`'s task later holds `m`: `L` holds `c` two holds up.
@[«package_facet»] def pFacet : PackageFacetDecl :=
  ⟨`package.p, mkFacetJobConfig fun pkg => do
    event "creation p"
    let _ : OptDataKind (Job Unit) := .anonymous
    let m ← (← storedC pkg).mapM pure
    (← sharedState pkg).chained.set (some m)
    return ← Job.async (prio := .dedicated) do waitFor "p-release"⟩

-- `Q`'s task holds `c` while it waits: a live holder of `c` that is off the cycle through `L`.
@[«package_facet»] def qFacet : PackageFacetDecl :=
  ⟨`package.q, mkFacetJobConfig fun pkg => do
    event "creation q"
    let _ : OptDataKind (Job Unit) := .anonymous
    let x ← (← storedC pkg).mapM fun aj => do
      waitFor "q-release"
      pure aj
    return x.map fun _ => ()⟩

@[«package_facet»] def aFacet : PackageFacetDecl :=
  ⟨`package.a, mkFacetJobConfig fun pkg => do
    event "creation a"
    signal "created-a"
    match ← variant with
    | "rejectedInnerRollback" =>
      discard <| waitCounts pkg `a 1 1
      return ← Job.async (prio := .dedicated) do
        waitFor "rollback-a-hit-k"
        discard <| (pkg.facet `k).fetch
        event "A hit K before inner publication"
        signal "rollback-a-edge-ready"
        waitFor "rollback-a-fetch-m"
        discard <| (pkg.facet `m).fetch
        event "A fetched M after rejected inner"
    | "publicationCycle" =>
      let ja ← Job.async (prio := .dedicated) do
        waitFor "ja-go"
        discard <| waitCounts pkg `k 1 0
        discard <| (← recordingRaise "k" (pkg.facet `k).fetch).await
      (← sharedState pkg).first.set (some ja)
      return ja
    | "noJoinWaitCycle" =>
      return ← Job.async (prio := .dedicated) do
        waitFor "go-mutual"
        let kj ← (pkg.facet `k).fetch
        let (made, joined, _) ← reservationCounts (pkg.facet `k).key
        event s!"A hit stored K reservations={made} joins={joined}"
        signal "a-hit-k"
        discard kj.await
    | "sameRecordEdgeRevival" =>
      let u : Job Unit ← (pkg.facet `k).fetch
      event "A awaits U"
      signal "xj-go"
      discard <| waitCounts pkg `a 1 1
      signal "u-go"
      discard u.await
      return .pure ()
    | "detachedEdgeEnds" =>
      discard <| (pkg.facet `k).fetch
      waitWatched pkg "E"
      signal "x-go"
      discard <| waitCounts pkg `a 1 1
      return .pure ()
    | "outerEndedKey" =>
      discard <| (pkg.facet `b).fetch
      return .pure ()
    | "handedOnAcrossKeys-joinDuringCreation" | "handedOnAcrossKeys-joinDuringCreation-chain" | "handedOnAcrossKeys-joinDuringCreation-chainRevived" =>
      return ← Job.async (prio := .dedicated) do
        waitFor "l-held"
        discard <| waitCounts pkg `l 1 0
        discard <| (← recordingRaise "l" (pkg.facet `l).fetch).await
    | "handedOnAcrossKeys-holdWhileRunning-joiningKey" =>
      let kj : Job Unit ← (pkg.facet `k).fetch
      signal "pc"
      discard <| waitCounts pkg `a 1 1
      return ← Job.async (prio := .dedicated) do discard kj.await
    | "handedOnAcrossKeys-holdWhileRunning" =>
      let lj : Job Unit ← (pkg.facet `l).fetch
      signal "pc"
      discard <| waitCounts pkg `a 1 1
      return ← Job.async (prio := .dedicated) do discard lj.await
    | "forwardedJoinedJob" =>
      discard <| waitCounts pkg `a 1 1
      return ← Job.async (prio := .dedicated) do
        waitFor "x-returned"
        discard <| (← (pkg.facet `x).fetch).await
    | "fallbackSnapshot" =>
      discard <| waitCounts pkg `a 1 1
      return ← Job.async (prio := .dedicated) do
        waitWatched pkg "T"
        waitFor "k-returned"
        let snapshot ← getBuildStoreSnapshot
        let job ← snapshotFetchK snapshot pkg
        let xj ← snapshotFetchX snapshot pkg
        signal "j-go"
        discard job.await
        discard xj.await
    | "leaseOwnerCreationEdge" =>
      discard <| waitCounts pkg `a 1 1
      let j ← waitStored (← sharedState pkg).first
      event "A returns K's job"
      return j
    | v =>
      discard <| waitCounts pkg `a 1 1
      return ← Job.async (prio := .dedicated) do
        if v == "handedOnAcrossKeys-joinFirst" then
          discard <| waitCounts pkg `l 1 0
          discard <| (← recordingRaise "l" (pkg.facet `l).fetch).await
          return
        if polledByA v then
          waitC pkg
        else if isInternalRunner v then
          waitFor "fetch-returned"
          waitWatched pkg "J"
        else if v == "handedOffJoin" then
          waitFor "fetch-returned"
          waitWatched pkg "J"
        waitFor "k-returned"
        if v == "handedOnAcrossKeys-storedFirst" || v == "handedOnAcrossKeys-zipHolder" ||
            v == "handedOnAcrossKeys-chainCycle" || v == "handedOnAcrossKeys-holderChain" then
          discard <| (← (pkg.facet `l).fetch).await
          return
        if v == "handedOnAcrossKeys-outerKey" then
          discard <| (← (pkg.facet `o).fetch).await
          return
        if v == "handedOnAcrossKeys-secondHolder" then
          discard <| waitCounts pkg `l2 1 0
          discard <| (← recordingRaise "l2" (pkg.facet `l2).fetch).await
          return
        let kj : Job Unit ← (pkg.facet `k).fetch
        if heldLater v then signal "px"
        if v == "rawEscapedWait" then
          discard <| (← (pkg.facet `l).fetch).await
        else if v != "handedOffJoin" && v != "handedOnAcrossKeys-fetchesEndedKey" &&
            v != "handedOnAcrossKeys-fetchesEndedChain" then
          discard kj.await⟩

@[«package_facet»] def bFacet : PackageFacetDecl :=
  ⟨`package.b, mkFacetJobConfig fun pkg => do
    event "creation b"
    let v ← variant
    return ← Job.async (prio := .dedicated) do
      if v == "handedOnAcrossKeys-storeHitHolder" || v == "holderFailurePrecedence" then
        waitFor "bj-go"
        discard <| waitCounts pkg `l 1 0
        discard <| (← recordingRaise "l" (pkg.facet `l).fetch).await
      else
        waitFor "a-ended"
        waitFor "c-fetched-a"
        discard <| waitCounts pkg `c 1 0
        discard <| (← recordingRaise "c" (pkg.facet `c).fetch).await⟩

@[«package_facet»] def cFacet : PackageFacetDecl :=
  ⟨`package.c, mkFacetJobConfig fun pkg => do
    event "creation c"
    signal "created-c"
    discard <| (pkg.facet `a).fetch
    signal "c-fetched-a"
    discard <| waitCounts pkg `c 1 1
    return .pure ()⟩

@[«package_facet»] def mFacet : PackageFacetDecl :=
  ⟨`package.m, mkFacetJobConfig fun pkg => do
    event "creation m"
    let v ← variant
    if v == "rejectedInnerRollback" then
      let state ← sharedState pkg
      let b ← stored state.first
      let x ← Job.async (prio := .dedicated) do waitFor "rollback-release-x"
      state.watchedNext.set (some x.toOpaque)
      let b3 ← (b.zipWith (fun _ x => x) x).mapM pure
      state.handed.set (some b3)
      return b3
    return ← Job.async (prio := .dedicated) do
      waitFor "w-hit-snapshot"
      discard <| waitCounts pkg `w 1 0
      let job ← try
        let job ← recordingRaise "w" (pkg.facet `w).fetch
        signal "m-join-returned"
        pure job
      catch pos =>
        signal "m-join-returned"
        throw pos
      if v == "snapshotUnfinishedReordered" then waitFor "d-fetched-m"
      discard job.await⟩

@[«package_facet»] def wFacet : PackageFacetDecl :=
  ⟨`package.w, mkFacetJobConfig fun pkg => do
    event "creation w"
    let state ← sharedState pkg
    let v ← variant
    if isSnapshot v then
      let some snapshot ← state.snapshot.get | error "missing snapshot"
      let job ← if finishedSnapshot v then snapshotFetchK snapshot pkg
        else snapshotFetchL snapshot pkg
      let finished ← IO.hasFinished job.task
      unless finished == finishedSnapshot v do error "wrong snapshot job completion state"
      event s!"snapshot hit {if finished then "finished" else "unfinished"} J"
      signal "w-hit-snapshot"
      discard <| waitCounts pkg `w 1 1
      if v == "snapshotUnfinishedReordered" then waitFor "d-fetched-m"
      return .pure ()
    discard <| (pkg.facet `k).fetch
    let job ← (pkg.facet `l).fetch
    waitFor "j-hit-z"
    signal "z-fetch-w"
    discard <| waitCounts pkg `w 1 1
    discard job.await
    return .pure ()⟩

@[«package_facet»] def xFacet : PackageFacetDecl :=
  ⟨`package.x, mkFacetJobConfig fun pkg => do
    event "creation x"
    signal "created-x"
    match ← variant with
    | "sameRecordEdgeRevival" =>
      return ← Job.async (prio := .dedicated) do
        waitFor "xj-go"
        discard <| (← joinA pkg).await
    | "tokenlessJob" =>
      discard <| waitCounts pkg `x 1 1
      return ← Job.async (prio := .dedicated) do
        discard <| (← (pkg.facet `k).fetch).await
    | "forwardedJoinedJob" => joinA pkg
    | "detachedEdgeEnds" =>
      return ← Job.async (prio := .dedicated) do
        waitFor "x-go"
        discard <| (← joinA pkg).await
    | "fallbackSnapshot" =>
      return ← Job.async (prio := .dedicated) do
        waitFor "j-go"
        discard <| (pkg.facet `k).fetch
    | _ => return .pure ()⟩

@[«package_facet»] def yFacet : PackageFacetDecl :=
  ⟨`package.y, mkFacetJobConfig fun pkg => do
    event "creation y"
    signal "created-y"
    discard <| waitCounts pkg `y 1 1
    waitFor "k-returned"
    let job ← snapshotFetchK (← getBuildStoreSnapshot) pkg
    signal "p"
    discard job.await
    return .pure ()⟩

@[«package_facet»] def zFacet : PackageFacetDecl :=
  ⟨`package.z, mkFacetJobConfig fun pkg => do
    event "creation z"
    let v ← variant
    return ← Job.async (prio := .dedicated) do
      if v == "tokenlessJob" then
        waitFor "zj-go"
        discard <| waitCounts pkg `x 1 0
        discard <| (← recordingRaise "x" (pkg.facet `x).fetch).await
      else
        waitFor "z-fetch-w"
        discard <| waitCounts pkg `w 1 0
        discard <| (← recordingRaise "w" (pkg.facet `w).fetch).await⟩

def rootRequest (act : FetchM Unit) : FetchM (Job Unit) :=
  Job.async (prio := .dedicated) do act

def requestA (pkg : Package) : FetchM (Job Unit) := do
  let request ← rootRequest do discard <| (← (pkg.facet `a).fetch).await
  waitFor "created-a"
  return request

def known (v : String) : Bool :=
  isSnapshot v || isAcross v || polledByA v || v == "snapshotThroughBind" ||
  v == "handedOnByZip" || v == "handedOnByCollection" || v == "handedOnTwice" ||
  heldLater v || v == "tokenlessJob" ||
  v == "forwardedJoinedJob" || v == "detachedEdgeEnds" || v == "rawWorkEdge" ||
  v == "fallbackSnapshot" || isInternalRunner v || v == "outerEndedKey" ||
  v == "handedOffJoin" || v == "rawEscapedWait" || v == "leaseOwnerCreationEdge" ||
  v == "publicationCycle" || v == "sameRecordEdgeRevival" || v == "concurrentPublicRevival" ||
  v == "holderFailurePrecedence" || v == "noJoinWaitCycle" || v == "rejectedInnerRollback"

target run pkg : Unit := do
  let v ← variant
  unless known v do error s!"unknown edge case: {v}"
  let state ← sharedState pkg
  if v == "rejectedInnerRollback" then
    let a ← requestA pkg
    let k ← (pkg.facet `k).fetch
    let b ← stored state.first
    let c ← stored state.second
    try
      waitFinished "C" c
      signal "rollback-a-hit-k"
      waitFor "rollback-a-edge-ready"
      let b3 ← (pkg.facet `m).fetch
      let some x ← state.watchedNext.get | error "missing rollback X"
      signal "rollback-return-c"
      waitFinished "B" b
      match ← k.wait with
      | .ok _ _ => error "rejectedInnerRollback: B/K unexpectedly succeeded"
      | .error _ s =>
        let logText := s.log.toString
        unless (logText.splitOn "build cycle detected:").length > 1 do
          error s!"rejectedInnerRollback: missing intended B cycle: {logText}"
        event "intended inner rejection observed"
        for entry in s.log.entries do event entry.message
      waitNoLive (pkg.facet `k).key
      if (← IO.hasFinished b3.task) || (← IO.hasFinished x.task) then
        error "rejectedInnerRollback: M's B3 or X ended before A's fetch"
      signal "rollback-a-fetch-m"
      discard a.await
      if (← IO.hasFinished b3.task) || (← IO.hasFinished x.task) then
        error "rejectedInnerRollback: M's B3 or X ended before rollback check"
      let (_, _, liveA) ← reservationCounts (pkg.facet `a).key
      event s!"rejected inner rollback clean while X gated; A-live={liveA}"
    finally
      signal "rollback-a-hit-k"
      signal "rollback-a-fetch-m"
      signal "rollback-return-c"
      signal "rollback-release-x"
    discard (← stored state.handed).wait
    event s!"{v}: success"
    return .nil
  if v == "publicationCycle" then
    let a ← (pkg.facet `a).fetch
    let k ← rootRequest do discard <| (← (pkg.facet `k).fetch).await
    waitFor "k-paused"
    signal "ja-go"
    discard <| waitCounts pkg `k 1 1
    signal "k-publish"
    discard k.await
    discard a.await
  else if v == "holderFailurePrecedence" then
    let bj ← (pkg.facet `b).fetch
    discard <| (pkg.facet `k).fetch
    let e ← stored state.first
    signal "bj-go"
    let l ← rootRequest do discard <| (← (pkg.facet `l).fetch).await
    let lRes ← try
      let lRes ← l.wait
      discard bj.wait
      if ← IO.hasFinished e.task then
        error "holderFailurePrecedence: E finished before holder cycle was observed"
      match lRes with
      | .ok _ _ => error "holderFailurePrecedence: L unexpectedly succeeded"
      | .error _ s =>
        let logText := s.log.toString
        unless (logText.splitOn "build cycle detected").length > 1 do
          error s!"holderFailurePrecedence: L failed without cycle error: {logText}"
        if (logText.splitOn "E distinct later failure").length > 1 then
          error "holderFailurePrecedence: L reported E's later failure instead of holder cycle"
        event "holder cycle observed while E gated"
      pure lRes
    finally
      signal "e-fail-go"
    match ← e.wait with
    | .ok _ _ => error "holderFailurePrecedence: E unexpectedly succeeded after release"
    | .error _ s =>
      let logText := s.log.toString
      unless (logText.splitOn "E distinct later failure").length > 1 do
        error s!"holderFailurePrecedence: E missing its own later failure: {logText}"
      if (logText.splitOn "build cycle detected").length > 1 then
        error "holderFailurePrecedence: E unexpectedly logged a cycle error"
      event "E later failure observed separately"
    match lRes with
    | .error _ _ => discard l.await
    | .ok _ _ => pure ()
  else if v == "noJoinWaitCycle" then
    let ja ← (pkg.facet `a).fetch
    let jk ← (pkg.facet `k).fetch
    let w ← Job.async (prio := .dedicated) do
      event "W awaits A"
      signal "w-awaits-a"
      discard ja.await
    let ok ← Job.async (prio := .dedicated) do
      event "OK finished"
    discard ok.await
    signal "go-mutual"
    waitFor "a-hit-k"
    waitFor "k-hit-a"
    waitFor "w-awaits-a"
    IO.sleep 50
    let (am, aj, _) ← reservationCounts (pkg.facet `a).key
    let (km, kj, _) ← reservationCounts (pkg.facet `k).key
    if aj != 0 || kj != 0 then
      error s!"noJoinWaitCycle: unexpected reservation joins A={aj} K={kj}"
    if (← IO.hasFinished ja.task) || (← IO.hasFinished jk.task) || (← IO.hasFinished w.task) then
      error "noJoinWaitCycle: cycle job or transitive waiter finished unexpectedly"
    event s!"forced no-join wait cycle established: A=({am},{aj}) K=({km},{kj}) OK=finished"
    signal "wait-cycle-ready"
    discard w.await
  else if v == "sameRecordEdgeRevival" then
    let x ← (pkg.facet `x).fetch
    let k ← (pkg.facet `k).fetch
    let a ← rootRequest do discard <| (← (pkg.facet `a).fetch).await
    discard a.await
    discard k.await
    discard x.await
  else if v == "concurrentPublicRevival" then
    discard <| (pkg.facet `k).fetch
    waitNoLive (pkg.facet `k).key
    let some rv ← state.revival.get | error "missing revival state"
    discard <| IO.wait rv.r1Ready.result!
    discard <| IO.wait rv.r2Ready.result!
    let res := (← getBuildContext).storeReservations
    let hold : IO Unit := res.state.atomically do
      rv.revivalBlocked.set true
      rv.startR1.resolve ()
      onDedicated do
        let start ← IO.monoMsNow
        while !(← rv.r1Unblocked.get) && (← IO.monoMsNow) - start < 5000 do
          IO.sleep 1
      -- Give awake R1 time to reach the table mutex before starting R2.
      IO.sleep 50
      rv.startR2.resolve ()
      onDedicated do
        let start ← IO.monoMsNow
        while !(← rv.r2Unblocked.get) && (← IO.monoMsNow) - start < 5000 do
          IO.sleep 1
      onDedicated do
        let start ← IO.monoMsNow
        while !(← rv.r2Entered.get) && (← IO.monoMsNow) - start < 200 do
          IO.sleep 1
      rv.revivalBlocked.set false
    hold
    discard rv.r1.await
    discard rv.r2.await
    waitNoLive (pkg.facet `k).key
    if ← rv.r2BeforeRevival.get then
      error "concurrentPublicRevival: R2 entered action before R1 published K's revival"
  else if isSnapshot v then
    let finished := finishedSnapshot v
    let mut l? : Option (Job Unit) := none
    if finished then
      l? := some (← rootRequest do discard <| (← (pkg.facet `l).fetch).await)
      waitFor "j-published"
      waitFor "j-fetched-m"
    if v == "snapshotUnfinishedReordered" then discard <| (pkg.facet `m).fetch
    let held ← if finished then (pkg.facet `k).fetch else (pkg.facet `l).fetch
    if v == "snapshotUnfinished" || v == "snapshotHeldDetached" then waitFor "d-fetched-m"
    state.snapshot.set (some (← getBuildStoreSnapshot))
    if finished then
      signal "finish-j"
      waitFinished "J" held
    let w ← rootRequest do discard <| (← (pkg.facet `w).fetch).await
    try
      waitFor "m-join-returned"
      if v == "snapshotUnfinishedReordered" then waitFor "d-fetched-m"
      signal "finish-j"
      discard w.await
      discard <| (← (pkg.facet `m).fetch).await
      discard held.await
    finally
      signal "finish-j"
      signal "finish-d"
      signal "finish-l"
    if let some l := l? then discard l.await
    if let some d ← state.second.get then discard d.await
  else if v == "snapshotThroughBind" then
    discard <| (pkg.facet `x).fetch
    let y ← rootRequest do discard <| (← (pkg.facet `y).fetch).await
    waitFor "created-y"
    let k ← (pkg.facet `k).fetch
    signal "k-returned"
    discard y.await
    discard k.await
  else if v == "tokenlessJob" then
    discard <| (pkg.facet `z).fetch
    let x ← rootRequest do discard <| (← (pkg.facet `x).fetch).await
    waitFor "created-x"
    let k ← (pkg.facet `k).fetch
    waitC pkg
    signal "zj-go"
    discard x.await
    discard k.await
  else if v == "forwardedJoinedJob" then
    let a ← requestA pkg
    let x ← (pkg.facet `x).fetch
    signal "x-returned"
    discard a.await
    discard x.await
  else if v == "detachedEdgeEnds" then
    let x ← (pkg.facet `x).fetch
    discard <| (pkg.facet `k).fetch
    let a ← rootRequest do discard <| (← (pkg.facet `a).fetch).await
    try
      discard a.await
      discard x.await
    finally
      signal "finish-u"
    discard (← stored state.first).await
  else if v == "rawWorkEdge" then
    let z ← (pkg.facet `z).fetch
    let w ← rootRequest do discard <| (← (pkg.facet `w).fetch).await
    discard w.await
    discard z.await
  else if v == "outerEndedKey" then
    discard <| (pkg.facet `a).fetch
    waitNoLive (pkg.facet `a).key
    signal "a-ended"
    let c ← rootRequest do discard <| (← (pkg.facet `c).fetch).await
    discard c.await
    discard <| (← (pkg.facet `b).fetch).await
  else if v == "handedOnAcrossKeys-storeHitHolder" then
    let bj ← (pkg.facet `b).fetch
    discard <| (pkg.facet `k).fetch
    waitFinished "E" (← storedC pkg)
    waitNoLive (pkg.facet `k).key
    signal "bj-go"
    let l ← rootRequest do discard <| (← (pkg.facet `l).fetch).await
    discard bj.await
    discard l.await
  else if joinDuring v then
    let a ← (pkg.facet `a).fetch
    discard <| (pkg.facet `k).fetch
    if v == "handedOnAcrossKeys-joinDuringCreation" then
      waitC pkg
      waitNoLive (pkg.facet `k).key
    if v == "handedOnAcrossKeys-joinDuringCreation-chainRevived" then
      waitWatched pkg "D"
      waitNoLive (pkg.facet `k).key
    let l ← rootRequest do discard <| (← (pkg.facet `l).fetch).await
    discard a.await
    discard l.await
  else if v == "handedOnAcrossKeys-outerKey" then
    let a ← requestA pkg
    discard <| (pkg.facet `o).fetch
    try
      waitC pkg
      waitNoLive (pkg.facet `k).key
      let l ← (pkg.facet `l).fetch
      signal "k-returned"
      discard a.await
      discard l.await
    finally
      signal "o-release"
  else if v == "handedOnAcrossKeys-holderChain" then
    let a ← requestA pkg
    discard <| (pkg.facet `k).fetch
    waitC pkg
    waitNoLive (pkg.facet `k).key
    try
      discard <| (pkg.facet `q).fetch
      discard <| (pkg.facet `p).fetch
      let l ← (pkg.facet `l).fetch
      signal "k-returned"
      discard a.await
      discard l.await
    finally
      signal "q-release"
      signal "p-release"
  else if holdsWhileRunning v then
    discard <| (pkg.facet `k).fetch
    let l ← (pkg.facet `l).fetch
    let a ← rootRequest do discard <| (← (pkg.facet `a).fetch).await
    discard a.await
    discard l.await
  else if isAcross v then
    let a ← requestA pkg
    discard <| (pkg.facet `k).fetch
    if v == "handedOnAcrossKeys-joinFirst" then
      let l ← rootRequest do discard <| (← (pkg.facet `l).fetch).await
      discard a.await
      discard l.await
    else
      if endedChain v then waitWatched pkg "M" else waitC pkg
      waitNoLive (pkg.facet `k).key
      let l ← (pkg.facet `l).fetch
      let mut l2? : Option (Job Unit) := none
      if v == "handedOnAcrossKeys-secondHolder" then
        l2? := some (← rootRequest do discard <| (← (pkg.facet `l2).fetch).await)
      signal "k-returned"
      try
        if v == "handedOnAcrossKeys-secondHolder" then
          waitL2Published pkg
          event "L2 published gated job before second hold"
          signal "l2-hold-go"
        discard a.await
        discard l.await
        if let some l2 := l2? then discard l2.await
      finally
        signal "l2-hold-go"
  else
    let a ← requestA pkg
    let k ← (pkg.facet `k).fetch
    if v == "handedOnByZip" || v == "handedOnByCollection" || v == "laterHold" ||
        v == "innerCombineHold" then
      waitC pkg
    if v == "handedOnTwice" || v == "laterHoldChain" || v == "laterHoldChain-three" then
      waitC pkg
      if v == "laterHoldChain-three" then
        let some n ← state.watchedNext.get | error "missing N"
        waitFinished "N" n
      waitWatched pkg "M"
    if v == "fallbackSnapshot" then discard <| (pkg.facet `x).fetch
    signal "k-returned"
    try
      discard a.await
      discard k.await
    finally
      if isInternalRunner v then signal "finish-u"
    if isInternalRunner v then discard (← stored state.first).await
  event s!"{v}: success"
  return .nil
