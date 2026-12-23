import Lake

/-!
LINUX-3839: resident-hook hits record fetch edges for cycle checks, and eviction
does not let overlapping requests create a memoized facet twice. Snapshot hits
reach the returned job's body and inputs; live-store hits reach the fetched key.
-/

open System Lean Lake DSL

package storeOnceHook

def caseName : IO String := return (← IO.getEnv "HOOK_CASE").getD ""

def gatePath (name : String) : IO FilePath := do
  let some dir ← IO.getEnv "STORE_ONCE_GATE_DIR"
    | throw <| IO.userError "STORE_ONCE_GATE_DIR is not set"
  return FilePath.mk dir / name

def signal (name : String) : IO Unit := do
  IO.FS.writeFile (← gatePath name) ""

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

def waitGate (name : String) : IO Unit := onDedicated do
  let path ← gatePath name
  let start ← IO.monoMsNow
  while !(← path.pathExists) do
    if (← IO.monoMsNow) - start ≥ 60000 then
      throw <| IO.userError s!"{← caseName}: gate timed out: {name}"
    IO.sleep 10

-- Failed jobs discard buffered stdout, so cycle checks keep their event counts in files.
def nextEvent (event : String) : IO Nat := do
  let mut n := 1
  while true do
    try
      discard <| IO.FS.Handle.mk (← gatePath s!"event-{event}-{n}") .writeNew
      return n
    catch e =>
      match e with
      | .alreadyExists .. => n := n + 1
      | _ => throw e
  return n

def recordEvent (event : String) : IO Unit := do discard <| nextEvent event

def waitCounts (key : BuildKey) (joins : Nat) (ended := "") : FetchM Unit := onDedicatedFetch do
  let start ← IO.monoMsNow
  while true do
    let (made, joined, live) ← reservationCounts key
    if joined ≥ joins then return
    if ended != "" then
      if ← (← gatePath ended).pathExists then return
    if (← IO.monoMsNow) - start ≥ 60000 then
      error s!"{← caseName}: join latch timed out: {key}, reservations={made}, joins={joined}, live={live}"
    IO.sleep 10

def checkCounts (key : BuildKey) (made joined : Nat) : FetchM Unit := do
  let (gotMade, gotJoined, live) ← reservationCounts key
  IO.println s!"counts {key} reservations={gotMade} joins={gotJoined} live={live}"
  unless (gotMade, gotJoined) == (made, joined) do
    error s!"{← caseName}: {key}: expected counts {(made, joined)}, got {(gotMade, gotJoined)}"

def storeRef : FetchM (IO.Ref BuildStore) :=
  .ofFn fun _ _ _ store _ log => return .ok store log

def hookLine (line : String) : BaseIO Unit := do
  match ← (IO.println line).toBaseIO with
  | .ok _ => pure ()
  | .error e => return panic! s!"hook output failed: {e}"

def hookEvent (event : String) (key : BuildKey) : BaseIO Unit := do
  match ← (recordEvent s!"hook-{event}").toBaseIO with
  | .ok _ => hookLine s!"hook {event} {key}"
  | .error e => return panic! s!"hook event failed: {e}"

def installHook (key : BuildKey) (evict := false)
    (drained? : Option (IO.Promise Unit) := none) : FetchM Unit := do
  let name ← caseName
  FetchM.ofFn fun fetch pkg? stack store ctx log => do
    let fired ← IO.mkRef false
    let readCounts : BaseIO (Nat × Nat × Nat) := do
      match ← (reservationCounts key).toFn fetch pkg? stack store ctx {} with
      | .ok counts _ => return counts
      | .error .. => return panic! "reservationCounts failed"
    storeHook.set <| some {
      hit := fun hitKey _ => do
        if hitKey == key then
          hookEvent "hit" key
          let first ← fired.modifyGet fun old => (!old, true)
          if evict && first then
            store.modify (·.erase key)
            hookEvent "evicted" key
            if let some drained := drained? then drained.resolve ()
      miss := fun missKey => do
        if missKey == key then
          hookEvent "miss" key
          if drained?.isSome then
            let joined ← EIO.toBaseIO <| onDedicated do
              let start ← IO.monoMsNow
              while (← readCounts).2.1 < 2 do
                if (← IO.monoMsNow) - start ≥ 60000 then return false
                IO.sleep 10
              return true
            unless joined matches .ok true do
              hookLine s!"{name}: hook join latch timed out: {key} counts={← readCounts}"
    }
    return .ok () log

-- Release the other creation on rejection so the cycle error does not become a latch timeout.
def fetchOrSignal (info : BuildInfo) [FamilyOut BuildData info.key α] (failed : String) :
    FetchM (Job α) := do
  try
    info.fetch
  catch e =>
    signal failed
    throw e

def createHeld (key : BuildKey) : FetchM (Job String) := do
  let n ← nextEvent "creation-held"
  let token := s!"creator-{n}"
  IO.println s!"creation held token={token}"
  signal "held-started"
  match ← caseName with
  | "oneCreation" | "targetMiss" =>
    waitCounts key 2
    return .pure token
  | "evictBeforeReturn" =>
    waitCounts key 1
    let store ← storeRef
    Job.async (prio := .dedicated) do
      let start ← IO.monoMsNow
      while ((← store.get).get? key).isNone do
        if (← IO.monoMsNow) - start ≥ 60000 then
          error s!"evictBeforeReturn: publication timed out: {key}"
        IO.sleep 10
      store.modify (·.erase key)
      IO.println s!"job evicted {key}"
      return token
  | _ => return .pure token

package_data held : String

@[«package_facet»] def heldFacet : PackageFacetDecl :=
  ⟨`package.held, mkFacetJobConfig fun pkg => createHeld (pkg.facet `held).key⟩

family_def heldTarget : CustomOut (__name__, `heldTarget) := String

abbrev heldTarget : TargetDecl :=
  let cfg : TargetConfig __name__ `heldTarget := mkTargetJobConfig fun pkg =>
    createHeld (pkg.target `heldTarget).key
  .mk (.mk __name__ `heldTarget .anonymous (.mk cfg)
    (by simp [Name.isAnonymous_iff_eq_anonymous])) rfl

@[«target»] def heldTargetDecl : ConfigDecl := heldTarget.toConfigDecl

def fetchHeld (pkg : Package) : FetchM (Job String) := do
  if (← caseName) == "targetMiss" then heldTarget.fetch else (pkg.facet `held).fetch

def request (pkg : Package) (i : Nat)
    (ready? : Option (IO.Promise Unit) := none) : FetchM (Job Unit) := do
  Job.async (prio := .dedicated) do
    if let some ready := ready? then discard <| IO.wait ready.result!
    let token ← (← fetchHeld pkg).await
    IO.println s!"request {i} token={token}"

def runHeld (pkg : Package) : FetchM (Job Unit) := do
  let name ← caseName
  let key := if name == "targetMiss" then (pkg.target `heldTarget).key
    else (pkg.facet `held).key
  if name == "hitDrains" then
    let seed ← (← fetchHeld pkg).await
    unless seed == "creator-1" do error s!"wrong seed token: {seed}"
    let drained ← IO.Promise.new
    installHook key (evict := true) (drained? := some drained)
    let b ← request pkg 1 (some drained)
    let c ← request pkg 2 (some drained)
    let a ← request pkg 0
    discard <| (Job.collectArray #[a, b, c]).await
    checkCounts key 2 2
  else
    if name != "oneCreation" then installHook key
    let a ← request pkg 0
    waitGate "held-started"
    let b ← request pkg 1
    let jobs ← if name == "evictBeforeReturn" then pure #[a, b] else do
      let c ← request pkg 2
      pure #[a, b, c]
    discard <| (Job.collectArray jobs).await
    checkCounts key 1 (if name == "evictBeforeReturn" then 1 else 2)
  return .nil

package_data k : Unit
package_data l : Unit
package_data m : Unit
package_data w : Unit
package_data x : Unit
package_data releaseK1 : IO.Promise Unit

@[«package_facet»] def releaseK1Facet : PackageFacetDecl :=
  ⟨`package.releaseK1, mkFacetJobConfig (buildable := false) fun _ => do
    return .pure (← IO.Promise.new)⟩

def k1Promise (pkg : Package) : FetchM (IO.Promise Unit) := do
  let job : Job (IO.Promise Unit) ← (pkg.facet `releaseK1).fetch
  job.await

def waitPromise (ready : IO.Promise Unit) : IO Unit := onDedicated do
  let start ← IO.monoMsNow
  while !(← IO.hasFinished ready.result!) do
    if (← IO.monoMsNow) - start ≥ 60000 then
      throw <| IO.userError s!"{← caseName}: promise timed out: release-k1"
    IO.sleep 10

def fetchK (pkg : Package) : FetchM (Job Unit) := (pkg.facet `k).fetch

def isAlias : IO Bool := do
  let name ← caseName
  return name == "aliasedEvictedHit" || name == "sameTaskNewer"

@[«package_facet»] def lFacet : PackageFacetDecl :=
  ⟨`package.l, mkFacetJobConfig fun _ => do
    recordEvent "creation-l"
    IO.println "creation l"
    Job.async (prio := .dedicated) do waitGate "release-l"⟩

@[«package_facet»] def mFacet : PackageFacetDecl :=
  ⟨`package.m, mkFacetJobConfig fun pkg => do
    recordEvent "creation-m"
    IO.println "creation m"
    Job.async (prio := .dedicated) do
      if ← isAlias then
        waitGate "w-fetched-k"
        let job : Job Unit ← fetchOrSignal (pkg.facet `w) "m-fetch-failed"
        discard job.await
      else
        waitGate "m-returned"
        let job : Job Unit ← (pkg.facet `x).fetch
        signal "x-fetched"
        discard job.await⟩

@[«package_facet»] def kFacet : PackageFacetDecl :=
  ⟨`package.k, mkFacetJobConfig fun pkg => do
    let n ← nextEvent "creation-k"
    IO.println s!"creation k attempt={n}"
    if ← isAlias then
      if n == 2 then
        let _m : Job Unit ← (pkg.facet `m).fetch
        pure ()
      let job : Job Unit ← (pkg.facet `l).fetch
      IO.println s!"K returns L unchanged attempt={n}"
      recordEvent "k-returns-l"
      return job
    else if (← caseName) == "evictedHit" then
      if n == 1 then
        Job.async (prio := .dedicated) do waitGate "release-k0"
      else
        signal "k1-started"
        waitPromise (← k1Promise pkg)
        fetchOrSignal (pkg.facet `x) "k1-fetch-failed"
    else
      let job : Job Unit ← (pkg.facet `m).fetch
      signal "m-returned"
      discard job.await
      return .nil⟩

@[«package_facet»] def xFacet : PackageFacetDecl :=
  ⟨`package.x, mkFacetJobConfig fun pkg => do
    recordEvent "creation-x"
    IO.println "creation x"
    if (← caseName) == "evictedHit" then
      let snapshot ← getBuildStoreSnapshot
      signal "snapshot-ready"
      waitGate "k1-started"
      let _old : Job Unit ← fetchFrom snapshot (pkg.facet `k)
      IO.println "X fetched K source=snapshot"
      (← k1Promise pkg).resolve ()
      waitCounts (pkg.facet `x).key 1 "k1-fetch-failed"
      return .nil
    else
      Job.async (prio := .dedicated) do
        waitGate "x-fetched"
        let job ← fetchK pkg
        discard job.await⟩

@[«package_facet»] def wFacet : PackageFacetDecl :=
  ⟨`package.w, mkFacetJobConfig fun pkg => do
    recordEvent "creation-w"
    IO.println "creation w"
    let snapshot ← getBuildStoreSnapshot
    signal "snapshot-ready"
    waitGate "k1-published"
    let live := (← caseName) == "sameTaskNewer"
    let _k : Job Unit ← if live then (pkg.facet `k).fetch else fetchFrom snapshot (pkg.facet `k)
    recordEvent (if live then "w-source-store" else "w-source-snapshot")
    IO.println s!"W fetched K source={if live then "store" else "snapshot"}"
    signal "w-fetched-k"
    waitCounts (pkg.facet `w).key 1 "m-fetch-failed"
    return .nil⟩

def runEvicted (pkg : Package) : FetchM (Job Unit) := do
  if (← caseName) == "evictedHit" then discard <| k1Promise pkg
  installHook (pkg.facet `k).key (evict := true)
  let first ← fetchK pkg
  if ← isAlias then
    let w : Job Unit ← Job.async (prio := .dedicated) do
      let job : Job Unit ← (pkg.facet `w).fetch
      discard job.await
    waitGate "snapshot-ready"
    let second ← fetchK pkg
    signal "k1-published"
    let m : Job Unit ← (pkg.facet `m).fetch
    try
      discard <| (Job.collectArray #[m, w]).await
    finally
      signal "release-l"
    discard <| (Job.collectArray #[first, second]).await
    checkCounts (pkg.facet `l).key 1 0
    checkCounts (pkg.facet `m).key 1 0
    checkCounts (pkg.facet `w).key 1 1
  else
    let x : Job Unit ← Job.async (prio := .dedicated) do
      let job : Job Unit ← (pkg.facet `x).fetch
      discard job.await
    waitGate "snapshot-ready"
    let second : Job Unit ← Job.async (prio := .dedicated) do
      discard (← fetchK pkg).await
    try
      discard <| (Job.collectArray #[second, x]).await
    finally
      signal "release-k0"
    discard first.await
    checkCounts (pkg.facet `x).key 1 1
  checkCounts (pkg.facet `k).key 2 0
  IO.println s!"{← caseName}: success"
  return .nil

def runCycle (pkg : Package) : FetchM (Job Unit) := do
  if (← caseName) == "hookHitCycle-set" then installHook (pkg.facet `x).key
  let _x : Job Unit ← (pkg.facet `x).fetch
  fetchK pkg

package_data dropped : String
package_data publishing : String

@[«package_facet»] def droppedFacet : PackageFacetDecl :=
  ⟨`package.dropped, mkFacetJobConfig fun _ => do
    recordEvent "creation-dropped"
    return .pure "dropped"⟩

@[«package_facet»] def publishingFacet : PackageFacetDecl :=
  ⟨`package.publishing, mkFacetJobConfig fun _ => do
    recordEvent "creation-publishing"
    signal "publishing-started"
    waitGate "publish-go"
    return .pure "published"⟩

/--
A store write made while a publication waits in its section of the table's lock survives it. `publishJob`
reads the live-join counter in that section before it writes the store, so a task T that holds the
counter's slot (`IO.Ref.modify` with `dbgSleep`) stops the publication of `publishing` there. Meanwhile
W takes `dropped` out of the store with one update, as `Build.dropKeys` does and as `evictBeforeReturn`
evicts. A publication that writes the store with one update after T applies it to W's store; one that
read the store before T and writes that read after T puts `dropped` back.
-/
def runDropDuringPublish (pkg : Package) : FetchM (Job Unit) := do
  let res := (← getBuildContext).storeReservations
  let store ← storeRef
  let dropped := (pkg.facet `dropped).key
  discard <| (← (pkg.facet `dropped).fetch).await
  unless ((← store.get).get? dropped).isSome do error "dropDuringPublish: dropped was not stored"
  let creator ← Job.async (prio := .dedicated) do
    discard <| (← (pkg.facet `publishing).fetch).await
  waitGate "publishing-started"
  let hold ← Job.async (prio := .dedicated) do
    signal "joins-held"
    res.liveJoins.modify fun n => dbgSleep 600 fun _ => n
  waitGate "joins-held"
  IO.sleep 20
  signal "publish-go"
  -- The creation sees `publish-go` within 10 ms and returns; its publication then waits for T in the lock.
  IO.sleep 200
  store.modify (·.erase dropped)
  recordEvent "w-erased"
  hold.await
  creator.await
  IO.println s!"dropDuringPublish: dropped present={((← store.get).get? dropped).isSome}"
  return .nil

target run pkg : Unit := do
  match ← caseName with
  | "hitDrains" | "evictBeforeReturn" | "oneCreation" | "targetMiss" => runHeld pkg
  | "hookHitCycle-unset" | "hookHitCycle-set" => runCycle pkg
  | "evictedHit" | "aliasedEvictedHit" | "sameTaskNewer" => runEvicted pkg
  | "dropDuringPublish" => runDropDuringPublish pkg
  | name => error s!"unknown hook case: {name}"
