import Lake

/-!
LINUX-3839: started jobs, public raw-task leases, bound jobs, snapshot constructor
paths and sibling joins retain exactly their own work and joins.
-/

open System Lean Lake DSL

package storeOnceStarted

structure HeldState where
  saved : IO.Ref (Option (Job Unit))
  attempts : IO.Ref Nat
  other : IO.Ref (Option (Job Unit))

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
package_data w : Unit
package_data z : Unit
package_data y : Unit

-- A completed memoized job shares local refs without a lakefile initializer or a live work edge.
@[«package_facet»] def stateFacet : PackageFacetDecl :=
  ⟨`package.state, mkFacetJobConfig fun _ => do
    let saved ← IO.mkRef (none : Option (Job Unit))
    let attempts ← IO.mkRef 0
    let other ← IO.mkRef (none : Option (Job Unit))
    return .pure {saved, attempts, other}⟩

def sharedState (pkg : Package) : FetchM HeldState := do
  (← (pkg.facet `state).fetch).await

def savedJob (pkg : Package) : FetchM (Job Unit) := do
  let some job ← (← sharedState pkg).saved.get | error "missing saved job"
  return job

def otherJob (pkg : Package) : FetchM (Job Unit) := do
  let some job ← (← sharedState pkg).other.get | error "missing sibling job"
  return job

def snapshotThrough (v : String) : Bool :=
  v == "snapshotThroughMap" || v == "snapshotThroughPureMap" || v == "snapshotThroughZip"

def snapshotCycle (v : String) : Bool :=
  snapshotThrough v || v == "snapshotForwarded" || v == "snapshotRegistered" ||
  v == "snapshotThroughCollection"

def isAfter (v : String) : Bool :=
  v == "rawTaskJoin-after" || v == "rawTaskJoin-afterJobM" || v == "fallbackEnds"

def snapshotFetch (info : BuildInfo) : FetchM OpaqueJob := do
  let snapshot ← getBuildStoreSnapshot
  unless (snapshot.getInfo? info (α := BuildData info.key)).isSome do
    error s!"expected a snapshot hit for {info.key}"
  event s!"snapshot lookup {info.key}"
  let job : Job (BuildData info.key) ← fetchFrom snapshot info
  return job.toOpaque

def waitBoundCallback (pkg : Package) : JobM Unit := do
  let job ← savedJob pkg
  let state? : Option IO.TaskState ← onDedicated do
    let start ← IO.monoMsNow
    while true do
      match ← IO.getTaskState job.task with
      | .running =>
        if (← IO.monoMsNow) - start ≥ 60000 then return none
        IO.sleep 10
      | state => return some state
    return none
  let some state := state? | error "boundWorkJoin: callback state latch timed out"
  event s!"bound state {state}"

def fetchK (pkg : Package) : FetchM Unit := do
  let start ← getLogPos
  try
    discard <| (pkg.facet `k).fetch
  catch pos =>
    let log ← getLog
    match log.entries[pos.val]? with
    | some entry =>
      if entry.message == "expected K creation failure" then dropLogFrom start else throw pos
    | none => throw pos

def firstFails (v : String) : Bool :=
  v == "forwardedStarted-failedJob" || v == "forwardedStarted-failedMap" ||
  v == "startedWorkEdge-failed"

def mapsJob (v : String) : Bool :=
  v == "forwardedStarted-failedMap" || v == "forwardedStarted-finishedMap"

def fetchSignalling (pkg : Package) : FetchM (Job Unit) := do
  try
    let job ← recordingRaise "a" (pkg.facet `a).fetch
    signal "fetch-returned"
    return job
  catch pos =>
    signal "fetch-returned"
    throw pos

def markPublicReturned : IO Unit := do
  event "public toFn returned"
  signal "public-returned"

def rawJob (pkg : Package) (v : String) : FetchM (Job Unit) :=
  .ofFn fun fetch pkg? stack store ctx log => do
    let inside : FetchM Unit := do
      discard <| waitCounts pkg `a 1 0
      discard (← fetchSignalling pkg).await
    let after : FetchM (Job Unit) := do
      discard <| waitCounts pkg `a 1 0
      fetchSignalling pkg
    let afterJobM : JobM (Job Unit) := do
      discard <| waitCounts pkg `a 1 0
      fetchSignalling pkg
    let finishAfter (job : Job Unit) (log : Log) : BaseIO (JobResult Unit) := do
      match ← EIO.toBaseIO markPublicReturned with
      | .ok _ => return (← job.wait).prependLog log
      | .error e =>
        let failed : JobResult Unit := .error 0 {log := ⟨#[.error e.toString]⟩}
        return failed.prependLog log
    let run : BaseIO (JobResult Unit) := do
      if v == "rawTaskJoin-afterJobM" then
        match ← afterJobM.toFn fetch pkg? stack store ctx {} with
        | .ok job s => finishAfter job s.log
        | .error pos s => return .error pos s
      else if isAfter v then
        match ← after.toFn fetch pkg? stack store ctx {} with
        | .ok job log => finishAfter job log
        | .error pos log => return .error pos {log}
      else
        let result ← if v == "rawTaskJoin-byHand" then
          ELogT.run (EquipT.run inside fetch pkg? stack store ctx) {}
        else
          inside.toFn fetch pkg? stack store ctx {}
        match result with
        | .ok _ log => return .ok () {log}
        | .error pos log => return .error pos {log}
    let task ← IO.asTask (prio := .dedicated) do run
    let task := task.map (sync := true) fun
      | .ok result => result
      | .error e => .error 0 {log := ⟨#[.error e.toString]⟩}
    return .ok (Job.ofTask task) log

def rawLater (act : FetchM Unit) : FetchM (Job Unit) :=
  .ofFn fun fetch pkg? stack store ctx log => do
    let run : BaseIO (JobResult Unit) := do
      match ← EIO.toBaseIO (waitFor "run-r") with
      | .error e => return .error 0 {log := ⟨#[.error e.toString]⟩}
      | .ok _ =>
        match ← act.toFn fetch pkg? stack store ctx {} with
        | .ok _ log => return .ok () {log}
        | .error pos log => return .error pos {log}
    let task ← IO.asTask (prio := .dedicated) do run
    let task := task.map (sync := true) fun
      | .ok result => result
      | .error e => .error 0 {log := ⟨#[.error e.toString]⟩}
    return .ok (Job.ofTask task) log

@[«package_facet»] def kFacet : PackageFacetDecl :=
  ⟨`package.k, mkFacetJobConfig fun pkg => do
    let state ← sharedState pkg
    let n ← state.attempts.modifyGet fun n => (n + 1, n + 1)
    event s!"creation k attempt={n}"
    if n > 1 then return .pure ()
    let v ← variant
    if v.startsWith "rawTaskJoin-" || v == "fallbackEnds" then
      let job ← rawJob pkg v
      state.saved.set (some job)
      if v == "fallbackEnds" then signal "t-saved"
      discard <| waitCounts pkg `a 1 1
      return .pure ()
    if v == "boundWorkJoin" then
      let job ← (Job.pure ()).bindM fun _ => do
        discard <| waitCounts pkg `a 1 0
        fetchSignalling pkg
      state.saved.set (some job)
      discard <| waitCounts pkg `a 1 1
      return .pure ()
    if v.startsWith "sibling" then
      let u ← Job.async (prio := .dedicated) do waitFor "finish-u"
      state.other.set (some u)
      let j ← Job.async (prio := .dedicated) do
        discard <| waitCounts pkg `a 1 0
        let job ← fetchSignalling pkg
        if v == "siblingAwaitingJoin" then discard job.await
      state.saved.set (some j)
      discard <| waitCounts pkg `a 1 1
      return .pure ()
    if v == "snapshotForwarded" then return ← (pkg.facet `l).fetch
    -- K's facet carries `Unit`; `Job.map` keeps the collection's `.combine` token and adds no holder.
    if v == "snapshotThroughCollection" then
      let c ← Job.async (prio := .dedicated) do
        discard <| waitCounts pkg `a 1 0
        discard <| (← recordingRaise "a" (pkg.facet `a).fetch).await
      return (Job.collectArray #[c]).map fun _ => ()
    if snapshotThrough v then
      let c ← Job.async (prio := .dedicated) do
        discard <| waitCounts pkg `y 1 0
        discard <| (← recordingRaise "y" (pkg.facet `y).fetch).await
      if v == "snapshotThroughMap" then
        return ← c.mapM fun _ => pure ()
      if v == "snapshotThroughZip" then
        return c.zipWith (fun c _ => c) (Job.pure ())
      return c.map id
    let j ← Job.async (prio := .dedicated) do
      if v.startsWith "forwardedStarted-" then
        waitFor "release-j"
        discard <| waitCounts pkg `a 1 0
        discard <| (← recordingRaise "a" (pkg.facet `a).fetch).await
      else
        let z ← (pkg.facet `z).fetch
        let (made, joined, _) ← reservationCounts (pkg.facet `z).key
        event s!"J hit Z reservations={made} joins={joined}"
        signal "j-hit-z"
        discard z.await
    state.saved.set (some j)
    if firstFails v then error "expected K creation failure"
    return .pure ()⟩

@[«package_facet»] def lFacet : PackageFacetDecl :=
  ⟨`package.l, mkFacetJobConfig fun pkg => do
    event "creation l"
    if (← variant) == "snapshotForwarded" then
      return ← Job.async (prio := .dedicated) do
        discard <| waitCounts pkg `a 1 0
        discard <| (← recordingRaise "a" (pkg.facet `a).fetch).await
    let job ← savedJob pkg
    return if mapsJob (← variant) then job.map id else job⟩

@[«package_facet»] def aFacet : PackageFacetDecl :=
  ⟨`package.a, mkFacetJobConfig fun pkg => do
    event "creation a"
    signal "created-a"
    let v ← variant
    if v == "snapshotForwarded" || v == "snapshotRegistered" || v == "snapshotThroughCollection" then
      discard <| waitCounts pkg `a 1 1
      waitFor "k-returned"
      let info := if v == "snapshotRegistered" then pkg.target `k else pkg.facet `k
      discard <| (← snapshotFetch info).await
      return .pure ()
    if v.startsWith "forwardedStarted-" then
      fetchK pkg
      let job ← (pkg.facet `l).fetch
      signal "release-j"
      discard <| waitCounts pkg `a 1 1
      discard job.await
      return .pure ()
    if v == "fallbackEnds" then
      let r ← rawLater do
        discard <| (pkg.facet `k).fetch
        event "R fetched K"
      (← sharedState pkg).other.set (some r)
      signal "r-saved"
    discard <| waitCounts pkg `a 1 1
    return ← Job.async (prio := .dedicated) do
      waitFor "fetch-returned"
      waitFor "pk"
      if isAfter v then waitFor "public-returned"
      if v == "fallbackEnds" then return
      if v == "rawTaskJoin-after" || v == "rawTaskJoin-afterJobM" then
        waitNoLive (pkg.facet `k).key
      if v == "boundWorkJoin" then waitBoundCallback pkg
      if v == "siblingEndedJoin" then
        waitFinished "J" (← savedJob pkg)
        event "J ended before closing fetch"
      discard <| (pkg.facet `k).fetch
      if v.startsWith "rawTaskJoin-" || v == "boundWorkJoin" then
        discard <| (← (pkg.facet `l).fetch).await⟩

@[«package_facet»] def yFacet : PackageFacetDecl :=
  ⟨`package.y, mkFacetJobConfig fun pkg => do
    event "creation y"
    signal "created-y"
    discard <| waitCounts pkg `y 1 1
    waitFor "k-returned"
    discard <| (← snapshotFetch (pkg.facet `k)).await
    return .pure ()⟩

@[«package_facet»] def zFacet : PackageFacetDecl :=
  ⟨`package.z, mkFacetJobConfig fun pkg => do
    event "creation z"
    return ← Job.async (prio := .dedicated) do
      waitFor "z-fetch-w"
      discard <| waitCounts pkg `w 1 0
      discard <| (← recordingRaise "w" (pkg.facet `w).fetch).await⟩


@[«package_facet»] def wFacet : PackageFacetDecl :=
  ⟨`package.w, mkFacetJobConfig fun pkg => do
    event "creation w"
    fetchK pkg
    let job ← (pkg.facet `l).fetch
    waitFor "j-hit-z"
    signal "z-fetch-w"
    discard <| waitCounts pkg `w 1 1
    discard job.await
    return .pure ()⟩

def rootRequest (act : FetchM Unit) : FetchM (Job Unit) :=
  Job.async (prio := .dedicated) do act

def known (v : String) : Bool :=
  v.startsWith "forwardedStarted-" || v.startsWith "startedWorkEdge-" ||
  v.startsWith "rawTaskJoin-" || v == "boundWorkJoin" || snapshotCycle v ||
  v.startsWith "sibling" || v == "fallbackEnds"

target k pkg : Unit := do
  event "creation k attempt=1"
  return ← Job.async (prio := .dedicated) do
    discard <| waitCounts pkg `a 1 0
    discard <| (← recordingRaise "a" (pkg.facet `a).fetch).await

target run pkg : Unit := do
  let v ← variant
  unless known v do error s!"unknown started case: {v}"
  discard <| sharedState pkg
  if v.startsWith "forwardedStarted-" then
    fetchK pkg
    discard <| (← (pkg.facet `a).fetch).await
  else if v.startsWith "startedWorkEdge-" then
    let z ← (pkg.facet `z).fetch
    let w ← rootRequest do discard <| (← (pkg.facet `w).fetch).await
    discard w.await
    discard z.await
  else if snapshotCycle v then
    let y := snapshotThrough v
    let request ← rootRequest do
      if y then discard <| (← (pkg.facet `y).fetch).await
      else discard <| (← (pkg.facet `a).fetch).await
    waitFor (if y then "created-y" else "created-a")
    let job ← if v == "snapshotRegistered" then k.fetch else (pkg.facet `k).fetch
    signal "k-returned"
    discard request.await
    discard job.await
  else if v == "fallbackEnds" then
    let a ← rootRequest do discard <| (← (pkg.facet `a).fetch).await
    waitFor "created-a"
    let k ← rootRequest do discard <| (← (pkg.facet `k).fetch).await
    waitFor "t-saved"
    waitFor "r-saved"
    -- Any later fetch searches the joins, and a search while A is finished ends T's fallback join on
    -- every version; so take both jobs now, so no search runs between A's finish and R's revival.
    let t ← savedJob pkg
    let r ← otherJob pkg
    signal "pk"
    discard a.await
    waitFinished "T" t
    waitNoLive (pkg.facet `a).key
    signal "run-r"
    discard r.await
    discard k.await
  else
    let a ← rootRequest do discard <| (← (pkg.facet `a).fetch).await
    waitFor "created-a"
    let k ← rootRequest do discard <| (← (pkg.facet `k).fetch).await
    discard k.await
    signal "pk"
    try
      discard a.await
    finally
      if v.startsWith "sibling" then signal "finish-u"
    if v.startsWith "sibling" then discard <| (← otherJob pkg).await
  event s!"{v}: success"
  return .nil
