import Lake

/-!
LINUX-3839: a retained job from an earlier build drops its build's registry tracking state once
that build's context is released (`forgetContext := false`), and a second build in the same process
with colliding `RecId`/`JoinId` takes no foreign activation, traversal, or resumed join from it. Build
1 also ends with an entry in its store's log, and Build 2's log starts empty.
-/

open System Lean Lake DSL

package storeOnceCross

structure CrossState where
  j1 : IO.Ref (Option (Job Nat))
  held : IO.Ref (Array (Job Nat))
  tokens : IO.Ref (Array WorkToken)

def gateDir : IO FilePath := do
  let some dir ← IO.getEnv "STORE_ONCE_GATE_DIR"
    | throw <| IO.userError "STORE_ONCE_GATE_DIR not set"
  return dir

def gateFile (name : String) : IO FilePath := return (← gateDir) / name

def event (line : String) : IO Unit := do
  let h ← IO.FS.Handle.mk ((← gateDir) / "events.log") .append
  h.putStrLn s!"[{← IO.monoMsNow} ms] {line}"
  h.flush

def signal (name : String) : IO Unit := do
  IO.FS.writeFile (← gateFile name) "go\n"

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

def waitFor (name : String) (timeoutMs : Nat := 30000) : IO Unit := onDedicated do
  let path ← gateFile name
  let start ← IO.monoMsNow
  while !(← path.pathExists) do
    if (← IO.monoMsNow) - start > timeoutMs then
      throw <| IO.userError s!"crossBuildRetainedJob: latch timed out: {name}"
    IO.sleep 10

def waitCounts (pkg : Package) (name : Name) (made joined : Nat) (timeoutMs : Nat := 30000) :
    FetchM Unit := onDedicatedFetch do
  let key := (pkg.facet name).key
  let start ← IO.monoMsNow
  let mut cur ← reservationCounts key
  while cur.1 < made || cur.2.1 < joined do
    if (← IO.monoMsNow) - start > timeoutMs then
      error s!"crossBuildRetainedJob: count latch timed out on {key}: {cur}"
    IO.sleep 10
    cur ← reservationCounts key
  event s!"counts {key} reservations={cur.1} joins={cur.2.1}"

def waitNoLive (key : BuildKey) (timeoutMs : Nat := 30000) : FetchM Unit := onDedicatedFetch do
  let start ← IO.monoMsNow
  let mut cur ← reservationCounts key
  while cur.2.2 > 0 do
    if (← IO.monoMsNow) - start > timeoutMs then
      error s!"crossBuildRetainedJob: live-record latch timed out on {key}: {cur}"
    IO.sleep 10
    cur ← reservationCounts key
  event s!"no live record {key}"

def waitNoJoins (timeoutMs : Nat := 30000) : FetchM Unit := onDedicatedFetch do
  let res := (← getBuildContext).storeReservations
  let start ← IO.monoMsNow
  while (← res.liveJoins.get) != 0 do
    if (← IO.monoMsNow) - start > timeoutMs then
      error s!"crossBuildRetainedJob: a join still counts at Build 1's end: {← res.liveJoins.get}"
    IO.sleep 10

def waitQueued (n : Nat) (timeoutMs : Nat := 30000) : FetchM Nat := onDedicatedFetch do
  let start ← IO.monoMsNow
  let mut length ← storeLogLength
  while length < n do
    if (← IO.monoMsNow) - start > timeoutMs then
      error s!"crossBuildRetainedJob: Build 1's log holds {length} entries, not {n}"
    IO.sleep 10
    length ← storeLogLength
  return length

package_data k1 : Nat
package_data b1 : Unit
package_data x : Unit
package_data a : Unit
package_data state : CrossState
package_data j1snap : Nat
package_data l : Nat
package_data c1 : Unit
package_data c2 : Unit
package_data q1 : Unit

@[«package_facet»] def stateFacet : PackageFacetDecl :=
  ⟨`package.state, mkFacetJobConfig fun _ => do
    let j1 ← IO.mkRef (none : Option (Job Nat))
    let held ← IO.mkRef (#[] : Array (Job Nat))
    let tokens ← IO.mkRef (#[] : Array WorkToken)
    return .pure {j1, held, tokens}⟩

def sharedState (pkg : Package) : FetchM CrossState := do
  (← (pkg.facet `state).fetch).await

@[«package_facet»] def xFacet : PackageFacetDecl :=
  ⟨`package.x, mkFacetJobConfig fun pkg => do
    event "build2 creation x"
    let recId := (← getBuildContext).storeReservations.work?.map (·.id)
    unless recId == some 1 do
      error s!"build2: expected X RecId 1, got {recId}"
    event "build2 X recId=1"
    signal "x-reserved"
    waitFor "a-reserved"
    let c ← Job.async (prio := .dedicated) do
      waitCounts pkg `a 1 0
      discard <| (pkg.facet `a).fetch
    discard c.wait
    let nextJoin ← (← getBuildContext).storeReservations.state.atomically (return (← get).table.nextJoin)
    unless nextJoin == 1 do
      error s!"build2: expected X->A JoinId 0 (nextJoin=1), got {nextJoin}"
    event "build2 X->A joinId=0"
    return .pure ()⟩

@[«package_facet»] def aFacet : PackageFacetDecl :=
  ⟨`package.a, mkFacetJobConfig fun pkg => do
    event "build2 creation a"
    let recId := (← getBuildContext).storeReservations.work?.map (·.id)
    unless recId == some 2 do
      error s!"build2: expected A RecId 2, got {recId}"
    signal "a-reserved"
    waitCounts pkg `a 1 1
    return ← Job.async (prio := .dedicated) do
      event "build2 A waits for a-fetch-x"
      waitFor "a-fetch-x"
      discard <| (← (pkg.facet `x).fetch).await
      event "build2 A fetched X cleanly"
      signal "a-fetched-x"⟩

@[«package_facet»] def j1SnapFacet : PackageFacetDecl :=
  ⟨`package.j1snap, mkFacetJobConfig fun pkg => do
    let some j1 ← (← sharedState pkg).j1.get | error "build2: missing J1"
    return j1⟩

@[«package_facet»] def lFacet : PackageFacetDecl :=
  ⟨`package.l, mkFacetJobConfig fun pkg => do
    event "build2 creation l"
    let st ← sharedState pkg
    let some j1 ← st.j1.get | error "build2: missing J1 in L"
    let m1 ← j1.mapM fun v => do
      waitFor "a-fetched-x"
      return v + 10
    let m2a ← (Job.pure ()).bindM fun _ => pure j1
    discard m2a.wait
    let m2 ← m2a.mapM fun v => do
      waitFor "a-fetched-x"
      return v + 20
    let z := j1.zipWith (fun a _ => a) (Job.pure ())
    let m3 ← z.mapM fun v => do
      waitFor "a-fetched-x"
      return v + 30
    let snap ← getBuildStoreSnapshot
    unless (snap.getInfo? (pkg.facet `j1snap) (α := Nat)).isSome do
      error "build2: missing j1snap in snapshot"
    let m4 ← fetchFrom snap (pkg.facet `j1snap)
    st.held.set #[m1, m2, m3, m4]
    let mut toks : Array WorkToken := #[]
    for tok? in #[m1.token?, m2a.token?, m2.token?, m3.token?] do
      if let some tok := tok? then toks := toks.push tok
    st.tokens.set toks
    return j1⟩

@[«package_facet»] def c1Facet : PackageFacetDecl :=
  ⟨`package.c1, mkFacetJobConfig fun pkg => do
    signal "c1-reserved"
    waitCounts pkg `c1 1 1
    return ← Job.async (prio := .dedicated) do
      waitFor "c2-returned"
      discard <| (← (pkg.facet `c2).fetch).await⟩

@[«package_facet»] def c2Facet : PackageFacetDecl :=
  ⟨`package.c2, mkFacetJobConfig fun pkg => do
    let c ← Job.async (prio := .dedicated) do
      waitCounts pkg `c1 1 0
      discard <| (← (pkg.facet `c1).fetch).await
    return c⟩

@[«package_facet»] def q1Facet : PackageFacetDecl :=
  ⟨`package.q1, mkFacetJobConfig fun _ => return .pure ()⟩

def rootRequest (act : FetchM Unit) : FetchM (Job Unit) :=
  Job.async (prio := .dedicated) do act

@[noinline]
def readSentinel (p : IO.Promise Unit) : Option WorkToken :=
  match p.result?.get with
  | some () => some (.task 0)
  | none => none

-- Non-inlined helper so Build 1's `BuildContext`, `StoreReservations` and registry drop on return.
@[noinline]
def runBuild1 (ws : Workspace) (gateTask : Task (Option Unit)) :
    IO (Job Nat × Task (Option Unit) × Nat) :=
  ws.runBuild (cfg := {forgetContext := false}) do
    let pkg := (← getWorkspace).root
    let probeRef : IO.Ref (Option (Task (Option Unit))) ← IO.mkRef none
    let cellIdRef : IO.Ref (Option Nat) ← IO.mkRef none
    let b1Gate : IO.Promise Unit ← IO.Promise.new
    let b1Reserved : IO.Promise Unit ← IO.Promise.new
    let b1Root ← rootRequest do
      discard <| IO.wait b1Gate.result!
      let b1Job : Job Unit ← fetchOrCreate (pkg.facet `b1).key do
        b1Reserved.resolve ()
        waitCounts pkg `b1 1 1
        return .pure ()
      discard b1Job.await
    let j1 : Job Nat ← fetchOrCreate (pkg.facet `k1).key do
      let res := (← getBuildContext).storeReservations
      let recId := res.work?.map (·.id)
      unless recId == some 1 do
        error s!"build1: expected K1 RecId 1, got {recId}"
      b1Gate.resolve ()
      discard <| IO.wait b1Reserved.result!
      let t1 ← Job.async (prio := .dedicated) do
        waitCounts pkg `b1 1 0
        let _ : Job Unit ← JobM.runFetchM <| fetchOrCreate (pkg.facet `b1).key (return .pure ())
      discard t1.wait
      let nextJoin ← res.state.atomically (return (← get).table.nextJoin)
      unless nextJoin == 1 do
        error s!"build1: expected T1->B1 JoinId 0 (nextJoin=1), got {nextJoin}"
      let p : IO.Promise Unit ← IO.Promise.new
      let probe := p.result?
      -- Pure `Task.map` closure calling `@[noinline] readSentinel p` so `p` is genuinely captured.
      let inner : Task (Option WorkToken) :=
        gateTask.map fun opt =>
          match opt with
          | some () => readSentinel p
          | none => none
      let (_, token?, cycle?) ← res.withToken [] inner
      if cycle?.isSome then error "build1: unexpected cycle from withToken"
      let some tok := token? | error "build1: withToken returned none"
      let [id] := WorkToken.taskIds (some tok) | error "build1: expected one task token"
      res.dropToken token?
      if ← IO.hasFinished probe then error "build1: probe finished before Build 1 ended"
      if (← res.token id).isNone then error "build1: cell missing from registry"
      probeRef.set (some probe)
      cellIdRef.set (some id)
      return {Job.pure 7 with token? := WorkToken.combine? [some tok, t1.token?]}
    discard b1Root.await
    waitNoLive (pkg.facet `k1).key
    let some probe ← probeRef.get | error "build1: missing probe"
    let some cellId ← cellIdRef.get | error "build1: missing cellId"
    let res := (← getBuildContext).storeReservations
    if ← IO.hasFinished probe then error "build1: probe finished before Build 1 returned"
    if (← res.token cellId).isNone then error "build1: cell missing from registry before return"
    event s!"build1 registered recId=1 joinId=0 cell={cellId} probe-alive=true"
    -- With no join counting, `q1`'s finish goes through the gate into the log and stays there.
    waitNoJoins
    discard <| (← (pkg.facet `q1).fetch).await
    let queued ← waitQueued 1
    event s!"build1 end queue length={queued}"
    event s!"build1 registry slots={← res.registrySlots}"
    let _ : OptDataKind (Job Nat × Task (Option Unit) × Nat) := .anonymous
    return Job.pure (j1, probe, cellId)

def runBuild2 (ws : Workspace) (j1 : Job Nat) (build1CellId : Nat) : IO Unit :=
  ws.runBuild (cfg := {forgetContext := false}) do
    let pkg := (← getWorkspace).root
    let res := (← getBuildContext).storeReservations
    if (← res.token build1CellId).isSome then
      error "build2: foreign cell unexpectedly present in Build 2 registry"
    -- Whatever Build 1 left in its log, this build's log starts empty.
    let length ← storeLogLength
    unless length == 0 do
      error s!"build2: the store's log did not start empty: {length} entries"
    event "build2 start queue length=0"
    let x ← rootRequest do discard <| (← (pkg.facet `x).fetch).await
    waitFor "x-reserved"
    let a ← rootRequest do discard <| (← (pkg.facet `a).fetch).await
    discard x.await
    event "build2 X returned"
    waitNoLive (pkg.facet `x).key
    let liveAfterX ← res.liveJoins.get
    unless liveAfterX == 0 do
      error s!"build2: expected liveJoins == 0 after X ended, got {liveAfterX}"
    let st ← sharedState pkg
    st.j1.set (some j1)
    let snapVal ← (← (pkg.facet `j1snap).fetch).await
    unless snapVal == 7 do
      error s!"build2: unexpected j1snap value: {snapVal}"
    event "build2 j1snap fetched"
    let lJob ← (pkg.facet `l).fetch
    event "build2 L returned"
    let liveAfterL ← res.liveJoins.get
    unless liveAfterL == 0 do
      error s!"build2: holding J1 resumed a join (liveJoins={liveAfterL})"
    let foreignIds := WorkToken.taskIds j1.token?
    unless foreignIds.contains build1CellId && foreignIds.length == 2 do
      error s!"build2: unexpected J1 foreign token ids: {foreignIds}"
    for fid in foreignIds do
      if (← res.token fid).isSome then
        error s!"build2: foreign id {fid} present in Build 2 registry"
    for tok in (← st.tokens.get) do
      for id in WorkToken.taskIds (some tok) do
        if let some view ← res.token id then
          for fid in foreignIds do
            if view.inputs.contains fid || view.inner.contains fid then
              error s!"build2: foreign token id {fid} entered Build 2 registry cell {id}"
    event "build2 liveJoins=0 foreign-closure=clean"
    signal "a-fetch-x"
    discard a.await
    let lVal ← lJob.await
    unless lVal == 7 do
      error s!"build2: unexpected L value: {lVal}"
    let #[h1, h2, h3, h4] ← st.held.get
      | error "build2: expected 4 held jobs"
    let v1 ← h1.await
    let v2 ← h2.await
    let v3 ← h3.await
    let v4 ← h4.await
    unless v1 == 17 && v2 == 27 && v3 == 37 && v4 == 7 do
      error s!"build2: unexpected held values: {[v1, v2, v3, v4]}"
    unless (← IO.hasFinished j1.task) && (← j1.wait?) == some 7 do
      error "build2: J1 task identity or value changed"
    event s!"build2 registry slots={← res.registrySlots}"
    event "observation-b: build2-no-foreign-activation pass"
    return .nil

def runBuild3Control (ws : Workspace) : IO Unit := do
  let mut caught := false
  try
    ws.runBuild (cfg := {forgetContext := false}) do
      let pkg := (← getWorkspace).root
      let c1 ← rootRequest do discard <| (← (pkg.facet `c1).fetch).await
      waitFor "c1-reserved"
      let c2 ← (pkg.facet `c2).fetch
      signal "c2-returned"
      discard c1.await
      discard c2.await
      return .nil
  catch _ =>
    caught := true
  unless caught do
    throw <| IO.userError "observation-b-control: all-current-build cycle control did not fail"
  event "observation-b-control: current-build cycle detected"

script crossBuildRetainedJob do
  let ws ← getWorkspace
  let gate : IO.Promise Unit ← IO.Promise.new
  let (j1, probe, cellId) ← runBuild1 ws gate.result?
  onDedicated do
    let start ← IO.monoMsNow
    while !(← IO.hasFinished probe) do
      if (← IO.monoMsNow) - start > 5000 then
        throw <| IO.userError "observation-a: retention probe timed out (J1 retained Build 1 state)"
      IO.sleep 10
  if (← IO.wait probe).isSome then
    throw <| IO.userError "observation-a: retention probe resolved to some instead of none"
  if ← gate.isResolved then
    throw <| IO.userError "observation-a: gate unexpectedly resolved"
  unless (← IO.hasFinished j1.task) && (← j1.wait?) == some 7 do
    throw <| IO.userError "observation-a: J1 not usable after Build 1 ended"
  event "observation-a: retention-probe pass"
  runBuild2 ws j1 cellId
  runBuild3Control ws
  if ← gate.isResolved then
    throw <| IO.userError "gate unexpectedly resolved during Build 2/3"
  event "crossBuildRetainedJob: success"
  return 0
