import Lake
import Lake.CLI.Resident.Keep

/-!
LINUX-3839: two resident builds in one process reuse a kept job from Build 1 in
Build 2 across `mapM`, `bindM`, `zipWith`+`mapM` (`.combine`), and `fetchFrom`
snapshot hits without retaining or activating Build 1's reservation token, while
an all-current-build cycle in Build 2 still fails with `build cycle detected`.
-/

open System Lean Lake DSL

package storeOnceHookCross

lean_lib CrossMod

package_data seedInput : Unit
package_data useKept : Unit
package_data liveJoin : Unit
package_data cycK : Unit
package_data cycM : Unit
package_data cycX : Unit

namespace HookCross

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
      throw <| IO.userError s!"residentCrossBuildRetainedJob: gate timed out: {name}"
    IO.sleep 10

def waitPromise (label : String) (ready : IO.Promise Unit) : IO Unit := onDedicated do
  let start ← IO.monoMsNow
  while !(← IO.hasFinished ready.result!) do
    if (← IO.monoMsNow) - start ≥ 60000 then
      throw <| IO.userError s!"residentCrossBuildRetainedJob: promise timed out: {label}"
    IO.sleep 10
  discard <| IO.wait ready.result!

def waitJoined (key : BuildKey) : FetchM Unit := onDedicatedFetch do
  let start ← IO.monoMsNow
  while true do
    let (made, joined, live) ← reservationCounts key
    if joined ≥ 1 then return
    if (← IO.monoMsNow) - start ≥ 60000 then
      error s!"residentCrossBuildRetainedJob: join latch timed out: {key}, reservations={made}, joins={joined}, live={live}"
    IO.sleep 10

def waitRecordRetired (res : StoreReservations) (key : BuildKey) : IO Unit := onDedicated do
  let start ← IO.monoMsNow
  while true do
    let live ← res.state.atomically do
      return ((← (← get).table.toTable).live.getD key []).length
    if live == 0 then return
    if (← IO.monoMsNow) - start ≥ 60000 then
      throw <| IO.userError s!"residentCrossBuildRetainedJob: Build 1 record stayed live: {key}, live={live}"
    IO.sleep 10

def getStoreReservations : FetchM StoreReservations :=
  .ofFn fun _ _ _ _ ctx log => return .ok ctx.storeReservations log

-- `eraseStartJobs` checks `Lake.Resident.sameTask` directly without duplicating its `unsafe` pointer check.
def sameTaskViaErase {key : BuildKey} (a b : Job (BuildData key)) : Bool :=
  let (_, erased) := Resident.eraseStartJobs
    (BuildStore.empty.insert key a) (BuildStore.empty.insert key b) #[key]
  erased == #[key]

def sameFetchedTask (info : BuildInfo) [h : FamilyOut BuildData info.key α]
    (original : Job (BuildData info.key)) (returned : Job α) : Bool :=
  sameTaskViaErase original (cast (congrArg Job h.fam_eq.symm) returned)

def checkNoOldActivation (label : String) (res1 : StoreReservations) (res2? : Option StoreReservations)
    (id1 : Nat) (key1 : BuildKey) : IO Unit := do
  let some view ← res1.token id1
    | throw <| IO.userError s!"residentCrossBuildRetainedJob ({label}): Build 1 token {id1} missing"
  if view.live then
    throw <| IO.userError s!"residentCrossBuildRetainedJob ({label}): Build 1 token {id1} became live"
  let (holders, live) ← res1.state.atomically do
    let t ← (← get).table.toTable
    return ((t.holders[id1]?.map (·.links)).getD [], (t.live.getD key1 []).length)
  unless holders.isEmpty do
    throw <| IO.userError s!"residentCrossBuildRetainedJob ({label}): Build 1 token {id1} gained holders {holders}"
  unless live == 0 do
    throw <| IO.userError s!"residentCrossBuildRetainedJob ({label}): Build 1 key {key1} revived (live={live})"
  if let some res2 := res2? then
    if (← res2.token id1).isSome then
      throw <| IO.userError s!"residentCrossBuildRetainedJob ({label}): Build 2 registry holds Build 1 token {id1}"

end HookCross
open HookCross

@[«package_facet»] def cycMFacet : PackageFacetDecl :=
  ⟨`package.cycM, mkFacetJobConfig fun pkg => do
    Job.async (prio := .dedicated) do
      waitGate "cyc-m-returned"
      let job : Job Unit ← (pkg.facet `cycX).fetch
      signal "cyc-x-fetched"
      discard job.await⟩

@[«package_facet»] def cycKFacet : PackageFacetDecl :=
  ⟨`package.cycK, mkFacetJobConfig fun pkg => do
    let job : Job Unit ← (pkg.facet `cycM).fetch
    signal "cyc-m-returned"
    discard job.await
    return .nil⟩

@[«package_facet»] def cycXFacet : PackageFacetDecl :=
  ⟨`package.cycX, mkFacetJobConfig fun pkg => do
    Job.async (prio := .dedicated) do
      waitGate "cyc-x-fetched"
      let job : Job Unit ← (pkg.facet `cycK).fetch
      discard job.await⟩

script crossBuild do
  let ws ← getWorkspace
  let pkg := ws.root
  let some mod := pkg.findTargetModule? `CrossMod
    | throw <| IO.userError "residentCrossBuildRetainedJob: missing module CrossMod"
  let key1 := mod.input.key
  let r ← Resident.Reuse.new {(← Resident.Settings.read) with watch := true}
  let some w := r.watch?
    | throw <| IO.userError "residentCrossBuildRetainedJob: resident watch is unavailable"
  r.onLoad ws

  let gen1 ← r.requestStop
  r.stopBackground
  r.handling gen1
  let (rawOrig, origInp, res1) ← ws.runFetchM (cfg := {verbosity := .quiet}) do
    -- `fetchOrCreate` establishes a Build 1 record even before the hook change, so `CrossMod:input`
    -- always carries a Build 1 token before `Build.keep` runs.
    let seed : Job Unit ← fetchOrCreate (pkg.facet `seedInput).key do
      let j1 : Job ModuleInput ← mod.input.fetch
      discard j1.await
      return .nil
    discard seed.await
    let snap ← getBuildStoreSnapshot
    let some raw := snap.get? key1
      | error "residentCrossBuildRetainedJob: Build 1 did not store CrossMod:input"
    let some j1 := snap.getInfo? mod.input
      | error "residentCrossBuildRetainedJob: Build 1 lacked CrossMod:input"
    let inp ← j1.await
    return (raw, inp, ← getStoreReservations)

  let id1 ← match WorkToken.taskIds rawOrig.token? with
    | [id] => pure id
    | ids => throw <| IO.userError s!"residentCrossBuildRetainedJob: expected one Build 1 token, got {ids}"
  waitRecordRetired res1 key1
  checkNoOldActivation "after-build1" res1 none id1 key1

  let some _ ← r.endBuild
    | throw <| IO.userError "residentCrossBuildRetainedJob: Build 1 kept nothing"
  r.startBackground (pure ()) (pure ()) (pure ())
  if let some (bg, _) ← r.background.get then
    IO.wait bg
  r.background.set none
  let phase ← w.phase.get
  unless phase == "on" do
    throw <| IO.userError s!"residentCrossBuildRetainedJob: watch phase is '{phase}', expected 'on'"

  let some kept1 ← r.kept.get
    | throw <| IO.userError "residentCrossBuildRetainedJob: kept state missing after Build 1"
  let some rawKept1 := kept1.store.get? key1
    | throw <| IO.userError "residentCrossBuildRetainedJob: CrossMod:input missing from kept store"
  let sameTask1 := sameTaskViaErase rawOrig rawKept1
  IO.println s!"kept token isNone={rawKept1.token?.isNone}"
  IO.println s!"kept token isSome={rawKept1.token?.isSome}"
  IO.println s!"kept sameTask={sameTask1}"
  unless rawKept1.token?.isNone do
    IO.println s!"FAIL: kept job still holds token after Build 1: {WorkToken.taskIds rawKept1.token?}"
    return 1
  unless sameTask1 do
    IO.println "FAIL: kept job changed task pointer after Build 1"
    return 1

  let gen2 ← r.requestStop
  r.stopBackground
  r.handling gen2
  ws.runFetchM (cfg := {verbosity := .quiet}) do
    let useJob : Job Unit ← fetchOrCreate (pkg.facet `useKept).key do
      let res2 ← getStoreReservations
      let j1 : Job ModuleInput ← mod.input.fetch
      let snap2 ← getBuildStoreSnapshot
      unless sameFetchedTask mod.input rawOrig j1 do
        error "residentCrossBuildRetainedJob: Build 2 hit did not preserve task identity"
      unless j1.token?.isNone do
        error s!"residentCrossBuildRetainedJob: Build 2 hit carried token {WorkToken.taskIds j1.token?}"
      let (made2, joined2, live2) ← reservationCounts key1
      unless (made2, joined2, live2) == (0, 0, 0) do
        error s!"residentCrossBuildRetainedJob: Build 2 created CrossMod:input: {(made2, joined2, live2)}"
      let inp2 ← j1.await
      unless inp2.path == origInp.path && inp2.trace.hash == origInp.trace.hash do
        error "residentCrossBuildRetainedJob: Build 2 reused job changed result"
      checkNoOldActivation "build2-hit" res1 (some res2) id1 key1

      let mapStarted ← IO.Promise.new
      let mapGate ← IO.Promise.new
      let jMap : Job (FilePath × Lake.Hash) ← j1.mapM (prio := .dedicated) fun inp => do
        mapStarted.resolve ()
        waitPromise "mapM" mapGate
        return (inp.path, inp.trace.hash)
      try
        waitPromise "mapM-started" mapStarted
        let [mapId] := WorkToken.taskIds jMap.token?
          | error s!"residentCrossBuildRetainedJob: mapM token mismatch: {WorkToken.taskIds jMap.token?}"
        let some mapView ← res2.token mapId
          | error "residentCrossBuildRetainedJob: mapM token missing from Build 2 registry"
        unless mapView.live && mapView.inputs.isEmpty do
          error s!"residentCrossBuildRetainedJob: unexpected mapM view: {repr mapView}"
        checkNoOldActivation "mapM-live" res1 (some res2) id1 key1
      finally
        mapGate.resolve ()
      let (mapPath, mapHash) ← jMap.await
      unless mapPath == origInp.path && mapHash == origInp.trace.hash do
        error "residentCrossBuildRetainedJob: mapM changed result"
      IO.println "form mapM: ok"

      let bindStarted ← IO.Promise.new
      let bindGate ← IO.Promise.new
      let jBind : Job ModuleInput ← (Job.pure ()).bindM (prio := .dedicated) fun _ => do
        bindStarted.resolve ()
        waitPromise "bindM" bindGate
        return j1
      let [bindId] := WorkToken.taskIds jBind.token?
        | error s!"residentCrossBuildRetainedJob: bindM token mismatch: {WorkToken.taskIds jBind.token?}"
      try
        waitPromise "bindM-started" bindStarted
        checkNoOldActivation "bindM-live" res1 (some res2) id1 key1
      finally
        bindGate.resolve ()
      let bindInp ← jBind.await
      unless bindInp.path == origInp.path && bindInp.trace.hash == origInp.trace.hash do
        error "residentCrossBuildRetainedJob: bindM changed result"
      let some bindView ← res2.token bindId
        | error "residentCrossBuildRetainedJob: bindM token missing from Build 2 registry"
      unless bindView.inputs.isEmpty && bindView.inner.isEmpty do
        error s!"residentCrossBuildRetainedJob: bindM held unexpected tokens: {repr bindView}"
      checkNoOldActivation "bindM-after" res1 (some res2) id1 key1
      IO.println "form bindM: ok"

      let freshGate ← IO.Promise.new
      let jFresh : Job String ← Job.async (prio := .dedicated) do
        waitPromise "fresh" freshGate
        return "build2-fresh"
      let freshIds := WorkToken.taskIds jFresh.token?
      unless freshIds.length == 1 do
        freshGate.resolve ()
        error s!"residentCrossBuildRetainedJob: fresh job token mismatch: {freshIds}"
      let jCombined : Job (FilePath × Lake.Hash × String) :=
        j1.zipWith (fun inp tag => (inp.path, inp.trace.hash, tag)) jFresh
      match jCombined.token? with
      | some (.combine inputs) =>
        unless WorkToken.tasksIds inputs == freshIds do
          freshGate.resolve ()
          error s!"residentCrossBuildRetainedJob: combine token held {WorkToken.tasksIds inputs}, expected {freshIds}"
      | _ =>
        freshGate.resolve ()
        error "residentCrossBuildRetainedJob: zipWith did not produce a .combine token"
      let combStarted ← IO.Promise.new
      let combGate ← IO.Promise.new
      let jCombMap : Job (FilePath × Lake.Hash × String) ← jCombined.mapM (prio := .dedicated) fun v => do
        combStarted.resolve ()
        waitPromise "combMap" combGate
        return v
      try
        freshGate.resolve ()
        waitPromise "combMap-started" combStarted
        let [combId] := WorkToken.taskIds jCombMap.token?
          | error s!"residentCrossBuildRetainedJob: combMap token mismatch: {WorkToken.taskIds jCombMap.token?}"
        let some combView ← res2.token combId
          | error "residentCrossBuildRetainedJob: combMap token missing from Build 2 registry"
        unless combView.live && combView.inputs == freshIds do
          error s!"residentCrossBuildRetainedJob: combMap held {repr combView}, expected inputs {freshIds}"
        checkNoOldActivation "combine-live" res1 (some res2) id1 key1
      finally
        freshGate.resolve ()
        combGate.resolve ()
      let (cPath, cHash, cTag) ← jCombMap.await
      unless cPath == origInp.path && cHash == origInp.trace.hash && cTag == "build2-fresh" do
        error "residentCrossBuildRetainedJob: combine mapM changed result"
      IO.println "form combine: ok"

      -- Keep one Build 2 join live so `fetchFrom` runs `ReservationTable.checkFetch` on the snapshot hit.
      let ljKey := (pkg.facet `liveJoin).key
      let ljReserved ← IO.Promise.new
      let ljRelease ← IO.Promise.new
      let createLiveJoin : FetchM (Job Unit) := fetchOrCreate ljKey do
        ljReserved.resolve ()
        waitPromise "liveJoin" ljRelease
        return .nil
      let ljCreator : Job Unit ← Job.async (prio := .dedicated) do
        let job ← createLiveJoin
        discard job.await
      let ljJoiner : Job Unit ← Job.async (prio := .dedicated) do
        waitPromise "liveJoin-reserved" ljReserved
        let job ← createLiveJoin
        discard job.await
      try
        waitJoined ljKey
        unless (← res2.liveJoins.get) > 0 do
          error "residentCrossBuildRetainedJob: expected a live Build 2 join during snapshot check"
        let jSnap : Job ModuleInput ← fetchFrom snap2 mod.input
        unless jSnap.token?.isNone do
          error s!"residentCrossBuildRetainedJob: snapshot hit carried token {WorkToken.taskIds jSnap.token?}"
        unless sameFetchedTask mod.input rawOrig jSnap do
          error "residentCrossBuildRetainedJob: snapshot hit did not preserve task identity"
        let snapInp ← jSnap.await
        unless snapInp.path == origInp.path && snapInp.trace.hash == origInp.trace.hash do
          error "residentCrossBuildRetainedJob: snapshot hit changed result"
        checkNoOldActivation "snapshot-hit" res1 (some res2) id1 key1
        IO.println "form snapshot: ok"
      finally
        ljRelease.resolve ()
      discard ljCreator.await
      discard ljJoiner.await
      return .nil
    discard useJob.await

    -- An unregistered task keeps the expected cycle error out of Build 2's own monitor log.
    let cycJob : Job Unit ← Job.async (prio := .dedicated) do
      let _x : Job Unit ← (pkg.facet `cycX).fetch
      let k : Job Unit ← (pkg.facet `cycK).fetch
      discard k.await
    match ← IO.wait cycJob.task with
    | .ok .. => error "residentCrossBuildRetainedJob: current-build cycle control unexpectedly succeeded"
    | .error _ s =>
      unless s.log.entries.any (·.message.startsWith "build cycle detected") do
        let msgs := "\n".intercalate (s.log.entries.map (·.message) |>.toList)
        error s!"residentCrossBuildRetainedJob: cycle control failed without cycle error:\n{msgs}"
      for entry in s.log.entries do
        IO.println entry.message

  let some _ ← r.endBuild
    | throw <| IO.userError "residentCrossBuildRetainedJob: Build 2 kept nothing"
  let some kept2 ← r.kept.get
    | throw <| IO.userError "residentCrossBuildRetainedJob: kept state missing after Build 2"
  let some rawKept2 := kept2.store.get? key1
    | throw <| IO.userError "residentCrossBuildRetainedJob: CrossMod:input missing after Build 2"
  let sameTask2 := sameTaskViaErase rawOrig rawKept2
  IO.println s!"kept2 token isNone={rawKept2.token?.isNone}"
  IO.println s!"kept2 sameTask={sameTask2}"
  unless rawKept2.token?.isNone && sameTask2 do
    return 1
  checkNoOldActivation "after-build2" res1 none id1 key1
  discard r.requestStop
  r.stopBackground
  IO.println "residentCrossBuildRetainedJob: success"
  return 0
