import Lake

/-!
LINUX-3839: six cross-request cycle shapes, snapshot hits, an inline facet, non-cycle controls, two
orders of the model's `doubleFinish` system, the model's `jobEndedLag` and `siblingJoin` fetches into a
counted join's joined key, a joiner that catches a failed creation's error, also while that creation's
task joins the catching creation, and a fetch whose closing search re-enters its path to the new
edge's source. `joinErrHandoff` is a d-raw boundary form whose outcome is recorded, not checked. The
creation and body gates separate a key's reservation lifetime from its job's lifetime.
-/

open System Lake DSL

package storeOnceCycle

/-- The lakefile's own state, through which `joinErrHandoff` hands a job between keys. -/
structure Handed where
  t : IO.Ref (Option (Job Unit))

package_data handed : Handed

def created := "created"
def returned := "returned"
def creationGo := "creation"
def bodyGo := "body"
def fetching := "fetching"

def gateFile (gates : String) (i : Nat) : IO FilePath := do
  let some dir ← IO.getEnv "STORE_ONCE_GATE_DIR"
    | throw <| IO.userError "STORE_ONCE_GATE_DIR is not set"
  return FilePath.mk dir / s!"{gates}-{i}"

def signal (gates : String) (i : Nat) : IO Unit := do
  IO.FS.writeFile (← gateFile gates i) ""

-- `IO.sleep` keeps its pool worker, while a pool task blocked in `IO.wait` lets the task manager
-- start another; so each latch polls on a dedicated thread and its caller waits for it.
def onDedicated (loop : IO α) : IO α := do
  match ← IO.wait (← IO.asTask (prio := .dedicated) loop) with
  | .ok a => return a
  | .error e => throw e

def waitFor (gates : String) (i : Nat) : IO Unit := onDedicated do
  let file ← gateFile gates i
  let start ← IO.monoMsNow
  while !(← file.pathExists) do
    if (← IO.monoMsNow) - start ≥ 60000 then
      throw <| IO.userError s!"gate timed out: {gates}-{i}"
    IO.sleep 10

def spawn (act : JobM Unit) : SpawnM (Job Unit) := Job.async (prio := .dedicated) act

def nodeName : Nat → Lean.Name
  | 0 => `a | 1 => `b | 2 => `c | 3 => `d | _ => `e

def nodeInfo (pkg : Package) (i : Nat) : BuildInfo := pkg.facet (nodeName i)

def fetchNode (pkg : Package) (i : Nat) (snapshot := false) : FetchM OpaqueJob := do
  let info := nodeInfo pkg i
  let job : Job (BuildData info.key) ← if snapshot then do
    let store ← getBuildStoreSnapshot
    unless (store.getInfo? info (α := BuildData info.key)).isSome do
      error s!"expected a snapshot hit for {info.key}"
    fetchFrom store info
  else info.fetch
  return job.toOpaque

def dependency (pkg : Package) (src dst : Nat) (snapshot := false) (awaitJob := true) : FetchM Unit := do
  signal fetching src
  let job ← fetchNode pkg dst snapshot
  if awaitJob then discard job.await

def getShape : IO String := return (← IO.getEnv "CYCLE_SHAPE").getD ""
def useSnapshot : IO Bool := return (← IO.getEnv "CYCLE_SNAPSHOT") == some "1"

def runNode (pkg : Package) (i : Nat) : FetchM (Job Unit) := do
  let shape ← getShape
  let snapshot ← useSnapshot
  signal created i
  if shape == "guardCycle" && i == 0 then
    let job ← spawn do
      waitFor bodyGo 0
      dependency pkg 0 0
    discard <| registerJob "guardCycle delayed body" job
    return .pure ()
  if shape == "mutual" && i < 2 then
    return ← spawn do
      waitFor bodyGo i
      dependency pkg i (1-i) (awaitJob := false)
  if shape == "reentry" then
    -- B's creation joins A during A's creation, and stays in it until the end.
    if i == 1 then
      waitFor creationGo 1
      dependency pkg 1 0 (awaitJob := false)
      waitFor creationGo 11
      return ← spawn do waitFor bodyGo 11
    if i == 0 then
      let job ← spawn do
        waitFor bodyGo 0
        dependency pkg 0 2 (awaitJob := false)
        waitFor bodyGo 10
      waitFor creationGo 0
      return job
    -- C's body hits D, then closes the join's cycle by joining B, and stays live with its edges.
    if i == 2 then
      return ← spawn do
        waitFor bodyGo 2
        dependency pkg 2 3 (awaitJob := false)
        try dependency pkg 2 1 (awaitJob := false) catch _ => pure ()
        waitFor bodyGo 12
    -- D's body hits C: its closing search re-enters the path from A to D at C.
    return ← spawn do
      waitFor bodyGo 3
      dependency pkg 3 2 (awaitJob := false)
  if i == 3 then
    waitFor creationGo i
    return .pure ()
  if i == 4 then
    return ← spawn do
      waitFor bodyGo i
      dependency pkg i 3
  if shape == "1" then
    waitFor creationGo i
    dependency pkg i (1-i)
    return .pure ()
  if shape == "2" then
    if i == 0 then
      waitFor creationGo 0
      dependency pkg 0 1 snapshot
      return .pure ()
    else
      return ← spawn do
        waitFor bodyGo 1
        dependency pkg 1 0
  if shape == "3" then
    if i == 0 then
      return ← spawn do
        waitFor bodyGo 0
        dependency pkg 0 1
    else
      waitFor creationGo 1
      dependency pkg 1 0 snapshot
      return .pure ()
  if shape == "4" || shape == "inline" || shape == "finishedJoin" then
    if i == 0 then
      return ← spawn do
        waitFor bodyGo 0
        dependency pkg 0 1 (awaitJob := shape != "finishedJoin")
    else
      waitFor creationGo 1
      return ← spawn do
        waitFor bodyGo 1
        if shape == "inline" then
          let info := pkg.facet `through
          let job : Job (BuildData info.key) ← info.fetch
          discard job.await
        else
          dependency pkg 1 0 (snapshot || shape == "finishedJoin")
  if shape == "5" then
    if i == 0 then
      return ← spawn do
        waitFor bodyGo 0
        dependency pkg 0 1
    else if i == 1 then
      waitFor creationGo 1
      signal fetching 1
      let job ← fetchNode pkg 2
      return ← spawn do discard job.await
    else
      waitFor creationGo 2
      return ← spawn do
        waitFor bodyGo 2
        dependency pkg 2 0 snapshot
  if shape == "6" then
    if i == 0 then
      let job ← spawn do
        waitFor bodyGo 0
        dependency pkg 0 1
      waitFor creationGo 0
      return job
    else
      return ← spawn do
        waitFor bodyGo 1
        dependency pkg 1 0
  if shape == "acyclic" then
    if i == 0 then
      return ← spawn do
        waitFor bodyGo 0
        dependency pkg 0 1
    else
      waitFor creationGo 1
      return .pure ()
  if shape == "doubleFinish" then
    if i == 0 then
      waitFor creationGo 0
      dependency pkg 0 1 (awaitJob := false)
      return ← spawn do waitFor bodyGo 0
    else if i == 1 then
      waitFor creationGo 1
      return ← spawn do
        waitFor bodyGo 1
        dependency pkg 1 0 (awaitJob := false)
        dependency pkg 1 2
    else
      return ← spawn do
        waitFor bodyGo 2
        dependency pkg 2 1
  if shape == "joinedKey" then
    let ba := (← IO.getEnv "CYCLE_ORDER") == some "ba"
    -- The joined key is A in order ab and B in order ba; the other of the two owns the join.
    let (joined, owner) := if ba then (1, 0) else (0, 1)
    if i == 2 then
      return ← spawn do
        waitFor bodyGo 2
        dependency pkg 2 joined (awaitJob := false)
    if i == joined then
      -- The body closes the join's cycle and gets its error, and stays live with its edge.
      let job ← spawn do
        waitFor bodyGo i
        try dependency pkg i owner (awaitJob := false) catch _ => pure ()
        waitFor bodyGo (10 + i)
      waitFor creationGo i
      if ba then return job
      -- A's published job would hold the body and its edge to B, and close the join's cycle again.
      discard <| registerJob "joinedKey body" job
      return .pure ()
    if ba then
      -- A's detached task joins B during B's creation; A's body hits C's stored job.
      let detached ← spawn do
        waitFor bodyGo 20
        dependency pkg 5 1 (awaitJob := false)
        waitFor bodyGo 21
      discard <| registerJob "joinedKey detached" detached
      return ← spawn do
        waitFor bodyGo 0
        dependency pkg 0 2 (awaitJob := false)
        waitFor bodyGo 10
    -- B's creation joins A during A's creation, then hits C's stored job. It stays in its creation
    -- while C's body fetches A, so the join counts without a published job of B's.
    waitFor creationGo 1
    dependency pkg 1 0 (awaitJob := false)
    dependency pkg 1 2 (awaitJob := false)
    signal "hit" 1
    waitFor creationGo 11
    return ← spawn do waitFor bodyGo 11
  if shape == "joinErr" then
    if i == 1 then
      -- B's creation starts a task that still runs, then fails, so B's record stays live.
      let task ← spawn do
        waitFor bodyGo 1
        dependency pkg 1 0 (awaitJob := false)
      discard <| registerJob "joinErr task" task
      waitFor creationGo 1
      error "joinErr: B's creation fails"
    -- A's creation joins B, catches B's error and goes on; its job keeps running.
    waitFor creationGo 0
    try dependency pkg 0 1 catch _ => pure ()
    return ← spawn do waitFor bodyGo 0
  if shape == "joinErr2" then
    if i == 1 then
      -- B's creation starts a task that still runs, then fails. The task fetches A while A's creation,
      -- which caught B's failure, still runs, so it joins A.
      let task ← spawn do
        waitFor bodyGo 1
        dependency pkg 1 0 (awaitJob := false)
      discard <| registerJob "joinErr2 task" task
      waitFor creationGo 1
      error "joinErr2: B's creation fails"
    -- A's creation joins B, catches B's failure and stays in its creation, with its key edge to B.
    waitFor creationGo 0
    try dependency pkg 0 1 catch _ => pure ()
    signal "caught" 0
    waitFor creationGo 10
    return .pure ()
  if shape == "joinErrHandoff" then
    let handed := (← (← (pkg.facet `handed).fetch).await).t
    if i == 1 then
      -- B's creation starts T, hands T's job over through the lakefile's state, and fails. T fetches A
      -- after A's creation returned, a store hit, and awaits A's job.
      let t ← spawn do
        waitFor bodyGo 1
        dependency pkg 1 0
      handed.set (some t)
      waitFor creationGo 1
      error "joinErrHandoff: B's creation fails"
    -- A's creation joins B and catches the failure; A's job takes T from the state and awaits it.
    waitFor creationGo 0
    try dependency pkg 0 1 catch _ => pure ()
    return ← spawn do
      waitFor bodyGo 0
      let some t ← handed.get | error "joinErrHandoff: T was not handed over"
      discard t.await
  error s!"unknown cycle shape: {shape}"

package_data a : Unit
package_data b : Unit
package_data c : Unit
package_data d : Unit
package_data e : Unit
package_data through : Unit

@[«package_facet»] def aFacet : PackageFacetDecl := ⟨`package.a, mkFacetJobConfig (runNode · 0)⟩
@[«package_facet»] def bFacet : PackageFacetDecl := ⟨`package.b, mkFacetJobConfig (runNode · 1)⟩
@[«package_facet»] def cFacet : PackageFacetDecl := ⟨`package.c, mkFacetJobConfig (runNode · 2)⟩
@[«package_facet»] def dFacet : PackageFacetDecl := ⟨`package.d, mkFacetJobConfig (runNode · 3)⟩
@[«package_facet»] def eFacet : PackageFacetDecl := ⟨`package.e, mkFacetJobConfig (runNode · 4)⟩
@[«package_facet»] def handedFacet : PackageFacetDecl :=
  ⟨`package.handed, mkFacetJobConfig fun _ => do return .pure {t := ← IO.mkRef none}⟩
@[«package_facet»] def throughFacet : PackageFacetDecl :=
  ⟨`package.through, mkFacetJobConfig (memoize := false) fun pkg => do
    let job ← fetchNode pkg 0
    return ← spawn do discard job.await⟩

def root (pkg : Package) (i : Nat) : FetchM (Job Unit) :=
  .ofFn fun _ pkg? _ store ctx log =>
    -- Recursive fetches capture their creator's stack in the index closure.
    let act : FetchM (Job Unit) := spawn do
      let job ← fetchNode pkg i
      signal returned i
      discard job.await
    (FetchT.run act pkg? [] store ctx).run log

def letFetchStart (i : Nat) : IO Unit := do
  waitFor fetching i
  IO.sleep 200

target run pkg : Unit := do
  let shape ← getShape
  let reverse := (← IO.getEnv "CYCLE_ORDER") == some "ba"
  if shape == "guardCycle" then
    let job ← root pkg 0
    discard job.await
    signal bodyGo 0
    return .pure ()
  if shape == "reentry" then
    -- C and D are stored first. The join forms, then C's body closes its cycle, then D's body hits C.
    let jc ← root pkg 2
    waitFor returned 2
    let jd ← root pkg 3
    waitFor returned 3
    let ja ← root pkg 0
    waitFor created 0
    let jb ← root pkg 1
    waitFor created 1
    signal creationGo 1
    letFetchStart 1
    signal creationGo 0
    waitFor returned 0
    signal bodyGo 0
    letFetchStart 0
    signal bodyGo 2
    letFetchStart 2
    signal bodyGo 3
    letFetchStart 3
    signal creationGo 11
    for g in [10, 11, 12] do signal bodyGo g
    return (Job.collectArray #[ja, jb, jc, jd]).map fun _ => ()
  if shape == "doubleFinish" then
    -- C's body joins B during B's creation. In order ab, A's creation joins B after C; in order
    -- ba, it hits B's stored job. A's returned job keeps A's edge to B live while B's body hits A.
    let ja ← root pkg 0
    waitFor created 0
    let jc ← root pkg 2
    waitFor created 2
    let jb ← root pkg 1
    waitFor created 1
    waitFor returned 2
    signal bodyGo 2
    letFetchStart 2
    if reverse then
      signal creationGo 1
      waitFor returned 1
      signal creationGo 0
      waitFor returned 0
    else
      signal creationGo 0
      letFetchStart 0
      signal creationGo 1
      waitFor returned 0
      waitFor returned 1
    signal bodyGo 1
    letFetchStart 1
    signal bodyGo 0
    return (Job.collectArray #[ja, jb, jc]).map fun _ => ()
  if shape == "joinedKey" then
    -- The join forms and its cycle is reported first. Then C's body fetches the joined key over a
    -- loop of fetch edges that passes no join's link, so that fetch raises nothing.
    let ja ← root pkg 0
    waitFor created 0
    let jb ← root pkg 1
    waitFor created 1
    let jc ← root pkg 2
    waitFor returned 2
    if reverse then
      waitFor returned 0
      signal bodyGo 20
      letFetchStart 5
      signal bodyGo 0
      letFetchStart 0
      signal creationGo 1
      waitFor returned 1
      signal bodyGo 1
      letFetchStart 1
    else
      signal creationGo 1
      letFetchStart 1
      signal bodyGo 0
      letFetchStart 0
      signal creationGo 0
      waitFor returned 0
      waitFor "hit" 1
    signal bodyGo 2
    letFetchStart 2
    signal creationGo 11
    for g in [10, 11, 21] do signal bodyGo g
    return (Job.collectArray #[ja, jb, jc]).map fun _ => ()
  if shape == "joinErr" then
    -- A's creation joins B during B's creation and catches B's error. Then B's task fetches A, whose
    -- job still runs, and the only join on that cycle is A's.
    let jb ← root pkg 1
    waitFor created 1
    let ja ← root pkg 0
    waitFor created 0
    signal creationGo 0
    letFetchStart 0
    signal creationGo 1
    waitFor returned 0
    signal bodyGo 1
    letFetchStart 1
    signal bodyGo 0
    return (Job.collectArray #[ja, jb]).map fun _ => ()
  if shape == "joinErr2" then
    -- B's task joins A while A's creation runs: the cycle runs through that join and A's key edge to B.
    let jb ← root pkg 1
    waitFor created 1
    let ja ← root pkg 0
    waitFor created 0
    signal creationGo 0
    letFetchStart 0
    signal creationGo 1
    waitFor "caught" 0
    signal bodyGo 1
    letFetchStart 1
    signal creationGo 10
    return (Job.collectArray #[ja, jb]).map fun _ => ()
  if shape == "joinErrHandoff" then
    -- A's creation joins B during B's creation and catches B's failure. Then A's job awaits B's task T,
    -- taken from the lakefile's state, while T fetches A's stored job and awaits it. No join is live.
    let jb ← root pkg 1
    waitFor created 1
    let ja ← root pkg 0
    waitFor created 0
    signal creationGo 0
    letFetchStart 0
    signal creationGo 1
    waitFor returned 0
    signal bodyGo 0
    signal bodyGo 1
    return (Job.collectArray #[ja, jb]).map fun _ => ()
  let (first, second) := if reverse then (1, 0) else (0, 1)
  let jFirst ← root pkg first
  waitFor created first
  let jSecond ← root pkg second
  waitFor created second
  let ja := if reverse then jSecond else jFirst
  let jb := if reverse then jFirst else jSecond
  if shape == "1" then
    signal creationGo first
    letFetchStart first
    signal creationGo second
  else if shape == "2" then
    waitFor returned 1
    if reverse then
      signal bodyGo 1
      letFetchStart 1
      signal creationGo 0
    else
      signal creationGo 0
      letFetchStart 0
      signal bodyGo 1
  else if shape == "3" then
    waitFor returned 0
    if reverse then
      signal creationGo 1
      letFetchStart 1
      signal bodyGo 0
    else
      signal bodyGo 0
      letFetchStart 0
      signal creationGo 1
  else if shape == "4" || shape == "inline" || shape == "finishedJoin" then
    waitFor returned 0
    signal bodyGo 0
    letFetchStart 0
    signal creationGo 1
    waitFor returned 1
    if shape == "finishedJoin" then discard ja.await
    signal bodyGo 1
  else if shape == "5" then
    let _jc ← root pkg 2
    waitFor created 2
    waitFor returned 0
    signal creationGo 1
    letFetchStart 1
    signal bodyGo 0
    letFetchStart 0
    signal creationGo 2
    waitFor returned 1
    waitFor returned 2
    signal bodyGo 2
  else if shape == "6" then
    waitFor returned 1
    signal bodyGo 0
    letFetchStart 0
    signal bodyGo 1
    letFetchStart 1
    signal creationGo 0
  else if shape == "acyclic" then
    waitFor returned 0
    signal bodyGo 0
    letFetchStart 0
    signal creationGo 1
  else if shape == "mutual" then
    waitFor returned 0
    waitFor returned 1
    let liveJoin := (← IO.getEnv "CYCLE_LIVE_JOIN") == some "1"
    let extra ← if liveJoin then do
      let jd ← root pkg 3
      waitFor created 3
      let je ← root pkg 4
      waitFor returned 4
      signal bodyGo 4
      letFetchStart 4
      pure #[jd, je]
    else pure #[]
    signal bodyGo 0
    signal bodyGo 1
    discard ja.await
    discard jb.await
    if liveJoin then signal creationGo 3
    return (Job.collectArray extra).map fun _ => ()
  else
    error s!"unknown cycle shape: {shape}"
  if shape == "finishedJoin" || shape == "acyclic" then
    return (Job.collectArray #[ja, jb]).map fun _ => ()
  return ja
