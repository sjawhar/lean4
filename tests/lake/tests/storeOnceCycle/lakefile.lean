import Lake

/-!
LINUX-3839: six cross-request cycle shapes, snapshot hits, an inline facet, non-cycle controls, and
two orders of the model's `doubleFinish` system. The creation and body gates separate a key's
reservation lifetime from its job's lifetime.
-/

open System Lake DSL

package storeOnceCycle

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
