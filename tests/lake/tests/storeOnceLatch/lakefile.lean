import Lake

/-!
LINUX-3839: reservations share creations, fetch failures and creator tokens without
serializing unrelated keys or waiting for a joined job. The sync case covers the
lakefile boundary; the three-key cycle keeps an edge after its creation returns.
-/

open Lake DSL

package storeOnceLatch

def caseName : IO String := return (← IO.getEnv "LATCH_CASE").getD ""
def targetForm : IO Bool := return (← IO.getEnv "LATCH_FORM") == some "target"

def gatePath (name : String) : IO System.FilePath := do
  let some dir ← IO.getEnv "STORE_ONCE_GATE_DIR"
    | throw <| IO.userError "STORE_ONCE_GATE_DIR is not set"
  return System.FilePath.mk dir / name

def signal (name : String) : IO Unit := do
  IO.FS.writeFile (← gatePath name) ""

def nextCreation : IO Nat := do
  let mut n := 1
  while true do
    try
      discard <| IO.FS.Handle.mk (← gatePath s!"creation-{n}") .writeNew
      return n
    catch e =>
      match e with
      | .alreadyExists .. => n := n + 1
      | _ => throw e
  return n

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

def waitFor (label : String) (ready : BaseIO Bool) (bounded := true) : IO Unit := onDedicated do
  let start ← IO.monoMsNow
  while !(← ready) do
    if bounded && (← IO.monoMsNow) - start ≥ 60000 then
      throw <| IO.userError s!"{← caseName}: latch timed out: {label}"
    IO.sleep 10

def waitGate (name : String) (bounded := true) : IO Unit := do
  let path ← gatePath name
  waitFor name path.pathExists bounded

def recordingRaise (act : FetchM α) : FetchM α := do
  try act catch pos =>
    signal "join-raised"
    throw pos

def waitCounts (key : BuildKey) (joins : Nat) : FetchM Unit := onDedicatedFetch do
  let start ← IO.monoMsNow
  while true do
    let (made, joined, _) ← reservationCounts key
    if made + joined ≥ joins + 1 then return
    if ← (← gatePath "join-raised").pathExists then return
    if (← IO.monoMsNow) - start ≥ 60000 then
      error s!"{← caseName}: counts latch timed out: {key}, reservations={made}, joins={joined}"
    IO.sleep 10

def checkCounts (key : BuildKey) (made joined : Nat) : FetchM Unit := do
  let (gotMade, gotJoined, _) ← reservationCounts key
  unless (gotMade, gotJoined) == (made, joined) do
    error s!"{← caseName}: {key}: expected counts {(made, joined)}, got {(gotMade, gotJoined)}"
  IO.println s!"counts {key} reservations={gotMade} joins={gotJoined}"

def create (key : BuildKey) (i : Nat) : FetchM (Job String) := do
  let n ← nextCreation
  let token := s!"creator-{n}"
  IO.println s!"creation {i} token={token}"
  signal s!"started-{i}"
  let name ← caseName
  if name == "differentKeys" then
    waitGate s!"started-{1-i}" (bounded := false)
  else if name == "syncBoundary" then
    waitGate "release-creation"
  else if name == "failShared" then
    if n == 1 then
      logInfo "creation-log"
      waitCounts key 2
      error "creation-error"
  else
    waitCounts key (if name == "oneCreation" then 2 else 1)
  IO.FS.writeFile (← gatePath "creator-token") token
  if name == "joinReturns" then
    return ← Job.async do
      waitGate "fetch-returned"
      return token
  return .pure token

package_data held : String
package_data other : String

@[«package_facet»] def heldFacet : PackageFacetDecl :=
  ⟨`package.held, mkFacetJobConfig fun pkg => create (pkg.facet `held).key 0⟩

@[«package_facet»] def otherFacet : PackageFacetDecl :=
  ⟨`package.other, mkFacetJobConfig fun pkg => create (pkg.facet `other).key 1⟩

family_def heldTarget : CustomOut (__name__, `heldTarget) := String
family_def otherTarget : CustomOut (__name__, `otherTarget) := String

-- Fetch failures must reach the caller, rather than being wrapped by the target DSL's ensureJob.
abbrev rawTarget (name : Lean.Name) [FamilyOut (CustomData __name__) name String]
    (i : Nat) : TargetDecl :=
  let cfg : TargetConfig __name__ name := mkTargetJobConfig fun pkg =>
    create (pkg.target name).key i
  .mk (.mk __name__ name .anonymous (.mk cfg)
    (by simp [Lake.Name.isAnonymous_iff_eq_anonymous])) rfl

abbrev heldTarget : TargetDecl := rawTarget `heldTarget 0
abbrev otherTarget : TargetDecl := rawTarget `otherTarget 1

@[«target»] def heldTargetDecl : ConfigDecl := heldTarget.toConfigDecl
@[«target»] def otherTargetDecl : ConfigDecl := otherTarget.toConfigDecl

def heldKey (pkg : Package) : FetchM BuildKey := do
  return if ← targetForm then (pkg.target `heldTarget).key else (pkg.facet `held).key

def otherKey (pkg : Package) : FetchM BuildKey := do
  return if ← targetForm then (pkg.target `otherTarget).key else (pkg.facet `other).key

def fetchHeld (pkg : Package) : FetchM (Job String) := recordingRaise do
  if ← targetForm then heldTarget.fetch else (pkg.facet `held).fetch

def fetchOther (pkg : Package) : FetchM (Job String) := do
  if ← targetForm then otherTarget.fetch else (pkg.facet `other).fetch

def checkToken (token : String) : FetchM Unit := do
  unless token == (← IO.FS.readFile (← gatePath "creator-token")) do
    error s!"wrong creator token: {token}"

def request (pkg : Package) (i : Nat) : FetchM (Job Unit) := do
  (Job.pure ()).mapM fun _ => do
    let job ← fetchHeld pkg
    if i == 1 then signal "fetch-returned"
    let token ← job.await
    checkToken token
    IO.println s!"request {i} token={token}"

def observeFailure (pkg : Package) (i : Nat) : FetchM Unit := do
  let saved ← getLog
  set ({} : Log)
  let mut earlier := #[]
  for j in [0:i+1] do
    let line := s!"before-{i}-{j}"
    logInfo line
    earlier := earlier.push line
  let failedAt ← try
    discard <| fetchHeld pkg
    pure none
  catch pos =>
    pure (some pos)
  let log ← getLog
  set saved
  let some pos := failedAt | error s!"request {i}: failed creation returned a job"
  unless log.entries.map (·.message) == earlier ++ #["creation-log", "creation-error"] do
    error s!"request {i}: wrong failure log: {log}"
  unless pos.val == earlier.size + 1 do
    error s!"request {i}: wrong error position: {pos.val}"
  unless log.entries[pos.val]!.level == .error do
    error s!"request {i}: error position does not point to an error"
  IO.println s!"failure {i} log-ok position={pos.val}"

def failingRequest (pkg : Package) (i : Nat) : FetchM (Job Unit) := do
  (Job.pure ()).mapM fun _ => do observeFailure pkg i

def runOneCreation (pkg : Package) : FetchM (Job Unit) := do
  let a ← request pkg 0
  waitGate "started-0"
  let b ← request pkg 1
  let c ← request pkg 2
  discard <| (Job.collectArray #[a, b, c]).await
  checkCounts (← heldKey pkg) 1 2
  return .nil

def runFailShared (pkg : Package) : FetchM (Job Unit) := do
  let a ← failingRequest pkg 0
  waitGate "started-0"
  let b ← failingRequest pkg 1
  let c ← failingRequest pkg 2
  discard <| (Job.collectArray #[a, b, c]).await
  checkCounts (← heldKey pkg) 1 2
  let token ← (← fetchHeld pkg).await
  unless token == "creator-2" do error s!"failed creation was memoized: {token}"
  checkCounts (← heldKey pkg) 2 2
  IO.println s!"retry token={token}"
  return .nil

def runDifferentKeys (pkg : Package) : FetchM (Job Unit) := do
  let a ← (Job.pure ()).mapM fun _ => do
    discard <| (← fetchHeld pkg).await
  let b ← (Job.pure ()).mapM fun _ => do
    discard <| (← fetchOther pkg).await
  discard <| (Job.collectArray #[a, b]).await
  checkCounts (← heldKey pkg) 1 0
  checkCounts (← otherKey pkg) 1 0
  IO.println "different keys completed"
  return .nil

def runJoinReturns (pkg : Package) : FetchM (Job Unit) := do
  let a ← request pkg 0
  waitGate "started-0"
  let b ← request pkg 1
  discard <| (Job.collectArray #[a, b]).await
  checkCounts (← heldKey pkg) 1 1
  IO.println "join fetch returned before job ended"
  return .nil

def runSyncBoundary (pkg : Package) : FetchM (Job Unit) := do
  let overlap := (← IO.getEnv "LATCH_OVERLAP") != some "0"
  if !overlap then signal "release-creation"
  let creator ← request pkg 0
  waitGate "started-0"
  if !overlap then discard creator.wait
  let input : IO.Promise (JobResult Unit) ← IO.Promise.new
  let deferred := Job.ofTask input.result!
  let joined ← deferred.mapM (sync := true) fun _ => do
    let token ← (← fetchHeld pkg).await
    checkToken token
    IO.println s!"sync request token={token}"
  -- The sync join runs inside `input.resolve` on the root's worker; its `Task.get` adds no worker.
  let release ← Job.async (prio := .dedicated) do
    if overlap then
      waitCounts (← heldKey pkg) 1
      -- Let the registered join enter Task.get before publishing the creator's job.
      IO.sleep 200
      signal "release-creation"
  input.resolve (.ok () {})
  discard <| (Job.collectArray #[creator, joined, release]).await
  checkCounts (← heldKey pkg) 1 (if overlap then 1 else 0)
  IO.println "sync verdict=success"
  return .nil

package_data k : Unit
package_data m : Unit
package_data x : Unit

-- Fetch failure can discard captured IO, so creation events need a separate log.
def recordCycleCreation (key : String) : IO Unit := do
  IO.FS.withFile (← gatePath "events.log") .append fun h =>
    h.putStrLn s!"cycle creation {key}"

@[«package_facet»] def kFacet : PackageFacetDecl :=
  ⟨`package.k, mkFacetJobConfig fun pkg => do
    recordCycleCreation "k"
    let job : Job Unit ← (pkg.facet `m).fetch
    signal "m-returned"
    discard job.await
    return .nil⟩

@[«package_facet»] def mFacet : PackageFacetDecl :=
  ⟨`package.m, mkFacetJobConfig fun pkg => do
    recordCycleCreation "m"
    Job.async do
      waitGate "m-returned"
      let job : Job Unit ← fetchFrom (← getBuildStoreSnapshot) (pkg.facet `x)
      signal "x-fetched"
      discard job.await⟩

@[«package_facet»] def xFacet : PackageFacetDecl :=
  ⟨`package.x, mkFacetJobConfig fun pkg => do
    recordCycleCreation "x"
    Job.async do
      waitGate "x-fetched"
      let job : Job Unit ← (pkg.facet `k).fetch
      discard job.await⟩

def runCycleAfterCreation (pkg : Package) : FetchM (Job Unit) := do
  let _x : Job Unit ← (pkg.facet `x).fetch
  let job : Job Unit ← (pkg.facet `k).fetch
  return job

target run pkg : Unit := do
  match ← caseName with
  | "oneCreation" => runOneCreation pkg
  | "failShared" => runFailShared pkg
  | "differentKeys" => runDifferentKeys pkg
  | "joinReturns" => runJoinReturns pkg
  | "syncBoundary" => runSyncBoundary pkg
  | "cycleAfterCreation" => runCycleAfterCreation pkg
  | name => error s!"unknown latch case: {name}"
