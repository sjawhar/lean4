import Lake

/-!
LINUX-3839: cycle checks after a record's life ended and a public lease revived it. A stack key, an
owner's key and a holder's key each stand for the life in which that work ran, so a later life of the
same record must not bring them back: `reviveBeforeJoin` and `reviveAfterJoin` (the model's
`holdRelive`, with the revival before and after the join), `revivedOwnerName` (`holdMark`'s name) and
`holderAcrossLives` (a holder key whose record a lease revived).
-/

open System Lean Lake DSL

package storeOnceLives

structure LivesState where
  jobs : IO.Ref (List (String × Job Unit))
  t : IO.Ref (Option (Job (Job Unit)))
  h : IO.Ref (Option (Job (Job Unit)))

def caseName : IO String := return (← IO.getEnv "LIVES_CASE").getD ""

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
      throw <| IO.userError s!"{← caseName}: gate timed out: {name}"
    IO.sleep 10

def waitFinished (label : String) (job : Job α) : IO Unit := onDedicated do
  let start ← IO.monoMsNow
  while !(← IO.hasFinished job.task) do
    if (← IO.monoMsNow) - start ≥ 60000 then
      throw <| IO.userError s!"{← caseName}: task latch timed out: {label}"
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
      error s!"{← caseName}: counts latch timed out: {key}, reservations={gotMade}, joins={gotJoined}"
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
      error s!"{← caseName}: record latch timed out: {key}, live={live}"
    IO.sleep 10

/-- A raw task that, once `gate` exists, runs `act` through the public `toFn`: a lease on the record
of the context that started it, which revives that record if its life has ended. -/
def startLease (gate : String) (act : FetchM Unit) : FetchM (Job Unit) :=
  .ofFn fun fetch pkg? stack store ctx log => do
    let run : BaseIO (JobResult Unit) := do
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

package_data state : LivesState
package_data relA : Unit
package_data relB : Unit
package_data relC : Unit
package_data markA : Unit
package_data markB : Unit
package_data holdA : Unit
package_data holdK : Unit
package_data holdH : Unit
package_data holdG : Unit

-- A completed memoized job shares local refs without a lakefile initializer or a live work edge.
@[«package_facet»] def stateFacet : PackageFacetDecl :=
  ⟨`package.state, mkFacetJobConfig fun _ => do
    let jobs ← IO.mkRef ([] : List (String × Job Unit))
    let t ← IO.mkRef (none : Option (Job (Job Unit)))
    let h ← IO.mkRef (none : Option (Job (Job Unit)))
    return .pure {jobs, t, h}⟩

def sharedState (pkg : Package) : FetchM LivesState := do
  (← (pkg.facet `state).fetch).await

def stash (pkg : Package) (name : String) (job : Job Unit) : FetchM Unit := do
  (← sharedState pkg).jobs.modify ((name, job) :: ·)

def stashed (pkg : Package) (name : String) : FetchM (Job Unit) := do
  let some job := List.lookup name (← (← sharedState pkg).jobs.get) | error s!"missing job {name}"
  return job

def rootRequest (act : FetchM Unit) : FetchM (Job Unit) :=
  Job.async (prio := .dedicated) do act

/-! `holdRelive`: `relC`'s task C2 joins `relA` during its creation, and `relA`'s creation reserves
`relB` (stack `[relB, relA]`). `relA`'s life ends and the lease E revives it. `relB`'s task B1 joins
`relC`, before or after that revival; `relC`'s creation stays open, so C2's edge into `relA` counts. -/

@[«package_facet»] def relAFacet : PackageFacetDecl :=
  ⟨`package.relA, mkFacetJobConfig fun pkg => do
    event "creation relA"
    signal "created-relA"
    discard <| waitCounts pkg `relA 1 1
    discard <| (pkg.facet `relB).fetch
    let e ← startLease "e-go" do
      let (_, _, live) ← reservationCounts (pkg.facet `relA).key
      event s!"E entered relA live={live}"
      signal "e-entered"
      waitFor "e-release"
    stash pkg "E" e
    return .pure ()⟩

@[«package_facet»] def relBFacet : PackageFacetDecl :=
  ⟨`package.relB, mkFacetJobConfig fun pkg => do
    event "creation relB"
    let b1 ← Job.async (prio := .dedicated) do
      waitFor "b1-go"
      discard <| (← recordingRaise "relC" (pkg.facet `relC).fetch).await
    stash pkg "B1" b1
    return .pure ()⟩

@[«package_facet»] def relCFacet : PackageFacetDecl :=
  ⟨`package.relC, mkFacetJobConfig fun pkg => do
    event "creation relC"
    let c2 ← Job.async (prio := .dedicated) do
      waitFor "c2-go"
      discard <| waitCounts pkg `relA 1 0
      discard <| (← (pkg.facet `relA).fetch).await
    stash pkg "C2" c2
    signal "created-relC"
    if (← caseName) == "reviveAfterJoin" then
      -- A store hit whose check reaches B1's join after the revival, which itself runs no check.
      waitFor "c-probe"
      try
        discard <| recordingRaise "relA" (pkg.facet `relA).fetch
        event "C hit relA"
      finally
        signal "c-probed"
    waitFor "c-return"
    return .pure ()⟩

def runRelive (pkg : Package) (reviveFirst : Bool) : FetchM Unit := do
  let c ← rootRequest do discard <| (← (pkg.facet `relC).fetch).await
  waitFor "created-relC"
  let a ← rootRequest do discard <| (← (pkg.facet `relA).fetch).await
  waitFor "created-relA"
  try
    signal "c2-go"
    waitFinished "C2" (← stashed pkg "C2")
    discard a.await
    waitNoLive (pkg.facet `relA).key
    if reviveFirst then
      signal "e-go"
      waitFor "e-entered"
      signal "b1-go"
      discard <| waitCounts pkg `relC 1 1
    else
      signal "b1-go"
      discard <| waitCounts pkg `relC 1 1
      signal "e-go"
      waitFor "e-entered"
      signal "c-probe"
      waitFor "c-probed"
  finally
    for gate in ["c2-go", "b1-go", "e-go", "c-probe", "c-return", "e-release"] do signal gate
  discard (← stashed pkg "E").await
  discard c.await
  discard (← stashed pkg "B1").await

/-! `holdMark`: `markA`'s task M joins `markB` during its creation and ends. Both lives end, so M's
join leaves the counter. The lease E0 revives `markA`, then in the lease L1 that revives `markB`, H
holds M: the hold makes M's join count again from `markB`. -/

@[«package_facet»] def markAFacet : PackageFacetDecl :=
  ⟨`package.markA, mkFacetJobConfig fun pkg => do
    event "creation markA"
    signal "created-markA"
    let m ← Job.async (prio := .dedicated) do
      waitFor "m-go"
      discard <| waitCounts pkg `markB 1 0
      discard <| (pkg.facet `markB).fetch
    stash pkg "M" m
    let e0 ← startLease "e0-go" do
      let (_, _, live) ← reservationCounts (pkg.facet `markA).key
      event s!"E0 entered markA live={live}"
      signal "e0-entered"
      waitFor "e0-release"
    stash pkg "E0" e0
    -- Keeps `markA`'s life after M ends, so K1C's check runs while M's join still counts.
    return ← Job.async (prio := .dedicated) do waitFor "ja-end"⟩

@[«package_facet»] def markBFacet : PackageFacetDecl :=
  ⟨`package.markB, mkFacetJobConfig fun pkg => do
    event "creation markB"
    signal "created-markB"
    let k1c ← Job.async (prio := .dedicated) do
      waitFor "k1c-go"
      discard <| (pkg.facet `markA).fetch
      event "K1C hit markA"
    stash pkg "K1C" k1c
    discard <| waitCounts pkg `markB 1 1
    let l1 ← startLease "l1-go" do
      let (_, _, live) ← reservationCounts (pkg.facet `markB).key
      event s!"L1 entered markB live={live}"
      let h ← (← stashed pkg "M").mapM fun _ => pure ()
      discard h.await
    stash pkg "L1" l1
    waitFor "b-return"
    return .pure ()⟩

def runMark (pkg : Package) : FetchM Unit := do
  let b ← rootRequest do discard <| (← (pkg.facet `markB).fetch).await
  waitFor "created-markB"
  let a ← rootRequest do discard <| (← (pkg.facet `markA).fetch).await
  waitFor "created-markA"
  try
    signal "m-go"
    discard <| waitCounts pkg `markB 1 1
    signal "b-return"
    waitFinished "M" (← stashed pkg "M")
    signal "k1c-go"
    waitFinished "K1C" (← stashed pkg "K1C")
    signal "ja-end"
    discard a.await
    waitNoLive (pkg.facet `markA).key
    discard b.await
    waitNoLive (pkg.facet `markB).key
    signal "e0-go"
    waitFor "e0-entered"
    signal "l1-go"
    waitFinished "L1" (← stashed pkg "L1")
  finally
    for gate in ["m-go", "b-return", "k1c-go", "ja-end", "e0-go", "l1-go", "e0-release"] do
      signal gate
  discard (← stashed pkg "E0").await
  discard (← stashed pkg "L1").await

/-! Holder keys across lives: `holdK`'s task t joins `holdA` during its creation; h in `holdH` holds t,
and g in `holdG` holds h and awaits the joined job. h's life ends while g keeps t's join counting
through it; the lease E revives `holdH`; then `holdA`'s job hits `holdH`'s finished job. -/

@[«package_facet»] def holdAFacet : PackageFacetDecl :=
  ⟨`package.holdA, mkFacetJobConfig fun pkg => do
    event "creation holdA"
    signal "created-holdA"
    discard <| waitCounts pkg `holdA 1 1
    waitFor "a-return"
    return ← Job.async (prio := .dedicated) do
      waitFor "aj-fetch"
      discard <| (← recordingRaise "holdH" (pkg.facet `holdH).fetch).await
      event "AJ hit holdH"⟩

@[«package_facet»] def holdKFacet : PackageFacetDecl :=
  ⟨`package.holdK, mkFacetJobConfig fun pkg => do
    event "creation holdK"
    let _ : OptDataKind (Job Unit) := .anonymous
    let t : Job (Job Unit) ← Job.async (prio := .dedicated) do
      discard <| waitCounts pkg `holdA 1 0
      return ← (pkg.facet `holdA).fetch
    (← sharedState pkg).t.set (some t)
    return .pure ()⟩

@[«package_facet»] def holdHFacet : PackageFacetDecl :=
  ⟨`package.holdH, mkFacetJobConfig fun pkg => do
    event "creation holdH"
    let state ← sharedState pkg
    let some t ← state.t.get | error "missing T"
    let _ : OptDataKind (Job Unit) := .anonymous
    let h ← t.mapM pure
    state.h.set (some h)
    let e ← startLease "e-go" do
      let (_, _, live) ← reservationCounts (pkg.facet `holdH).key
      event s!"E entered holdH live={live}"
      signal "e-entered"
      waitFor "e-release"
    stash pkg "E" e
    return .pure ()⟩

@[«package_facet»] def holdGFacet : PackageFacetDecl :=
  ⟨`package.holdG, mkFacetJobConfig fun pkg => do
    event "creation holdG"
    let some h ← (← sharedState pkg).h.get | error "missing H"
    stash pkg "G" (← h.bindM pure)
    return .pure ()⟩

def runHolder (pkg : Package) : FetchM Unit := do
  let state ← sharedState pkg
  let a ← rootRequest do discard <| (← (pkg.facet `holdA).fetch).await
  waitFor "created-holdA"
  try
    discard <| (pkg.facet `holdK).fetch
    discard <| waitCounts pkg `holdA 1 1
    discard <| (pkg.facet `holdH).fetch
    discard <| (pkg.facet `holdG).fetch
    signal "a-return"
    let some h ← state.h.get | error "missing H"
    waitFinished "H" h
    waitNoLive (pkg.facet `holdH).key
    signal "e-go"
    waitFor "e-entered"
    signal "aj-fetch"
    discard a.await
  finally
    for gate in ["a-return", "e-go", "aj-fetch", "e-release"] do signal gate
  discard (← stashed pkg "G").await
  discard (← stashed pkg "E").await

target run pkg : Unit := do
  let v ← caseName
  discard <| sharedState pkg
  match v with
  | "reviveBeforeJoin" => runRelive pkg true
  | "reviveAfterJoin" => runRelive pkg false
  | "revivedOwnerName" => runMark pkg
  | "holderAcrossLives" => runHolder pkg
  | _ => error s!"unknown lives case: {v}"
  event s!"{v}: success"
  return .nil
