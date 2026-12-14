import Lake
import Lake.CLI.Resident.Keep

/-!
LINUX-3839: the resident background check reruns a non-memoized facet through
checkFetch; its join of a memoized key ends before that key's job fetches a key
on the joiner's frozen stack, so the check sees no build cycle.
-/

open System Lean Lake DSL

package storeOnceHookCheck

structure CheckState where
  checkIndex : IO.Ref (Option (IndexBuildFn RecBuildM))
  joining : IO.Ref (Option (Job Unit))

package_data c : Unit
package_data f : Unit
package_data k : Unit
package_data checkState : CheckState

namespace HookCheck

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
      throw <| IO.userError s!"checkFetchEndedJoin: gate timed out: {name}"
    IO.sleep 10

-- The check prints no job log, so each observation is an exclusive event file.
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

def recordEvent (event : String) : IO Unit := do
  discard <| nextEvent event

def armed : IO Bool := do
  (← gatePath "check-armed").pathExists

-- The check discards each rerun's log, so a failure keeps its messages in a file.
def traced (label : String) (act : FetchM α) : FetchM α :=
  try act catch e => do
    let messages := (← getLog).entries.map (·.message)
    IO.FS.writeFile (← gatePath s!"failed-{label}") ("\n".intercalate messages.toList)
    throw e

def nativeIndex : FetchM (IndexBuildFn RecBuildM) := .mk fun fetch => pure fetch

def withIndex (fetch : IndexBuildFn RecBuildM) (act : FetchM α) : FetchM α :=
  .mk fun _ => EquipT.run act fetch

-- The check cannot reserve K, so these fetches use Lake's build index. An index saved from a facet
-- would restore that facet's stack; `FetchT.run` starts from the current stack instead.
def withBuildIndex (act : FetchM α) (root := false) : FetchM α :=
  .mk fun _ => if root then withCallStack ([] : CallStack BuildKey) (FetchT.run act) else FetchT.run act

def checkState (pkg : Package) : FetchM CheckState := do
  let job : Job CheckState ← (pkg.facet `checkState).fetch
  job.await

def storeRef : FetchM (IO.Ref BuildStore) :=
  .ofFn fun _ _ _ store _ log => return .ok store log

def waitFinished (job : Job Unit) : IO Unit := onDedicated do
  let start ← IO.monoMsNow
  while !(← IO.hasFinished job.task) do
    if (← IO.monoMsNow) - start ≥ 60000 then
      throw <| IO.userError "checkFetchEndedJoin: joining task timed out"
    IO.sleep 10

def waitJoined (key : BuildKey) : FetchM Unit := onDedicatedFetch do
  let start ← IO.monoMsNow
  while true do
    let (made, joined, live) ← reservationCounts key
    if joined ≥ 1 then
      recordEvent s!"k-counts-{made}-{joined}"
      return
    if (← IO.monoMsNow) - start ≥ 60000 then
      error s!"checkFetchEndedJoin: join latch timed out: {key}, reservations={made}, joins={joined}, live={live}"
    IO.sleep 10

def fetchCFromK (pkg : Package) : FetchM Unit := do
  try
    let _c : Job Unit ← (pkg.facet `c).fetch
    recordEvent "k-fetched-c"
  catch e =>
    recordEvent "k-fetch-failed"
    if (← getLog).entries.any (·.message.startsWith "build cycle detected") then
      recordEvent "k-cycle"
    throw e
  finally
    signal "k-done"

def createK (pkg : Package) : FetchM (Job Unit) := traced "k" do
  recordEvent "creation-k"
  signal "k-reserved"
  waitJoined (pkg.facet `k).key
  Job.async (prio := .dedicated) do
    waitGate "joining-ended"
    fetchCFromK pkg

end HookCheck

open HookCheck

@[«package_facet»] def checkStateFacet : PackageFacetDecl :=
  ⟨`package.checkState, mkFacetJobConfig (buildable := false) fun _ => do
    return .pure {checkIndex := ← IO.mkRef none, joining := ← IO.mkRef none}⟩

@[«package_facet»] def kFacet : PackageFacetDecl :=
  ⟨`package.k, mkFacetJobConfig createK⟩

@[«package_facet»] def cFacet : PackageFacetDecl :=
  ⟨`package.c, mkFacetJobConfig fun pkg => traced "c" do
    unless (← armed) do return .nil
    let state ← checkState pkg
    if ← (← gatePath "native-c").pathExists then
      recordEvent "creation-c"
      let some index ← state.checkIndex.get
        | error "checkFetchEndedJoin: checker index is absent"
      let joining : Job Unit ← Job.async (prio := .dedicated) do
        recordEvent "joining-started"
        let _f : Job Unit ← traced "joining" <| withIndex index (pkg.facet `f).fetch
        recordEvent "f-returned"
      state.joining.set (some joining)
      -- This sibling keeps C live without keeping the joining task live.
      Job.async (prio := .dedicated) do waitGate "release-c"
    else
      recordEvent "rerun-c"
      state.checkIndex.set (some (← nativeIndex))
      let holder : Job Unit ← Job.async (prio := .dedicated) do
        let k : Job Unit ← traced "holder" <| withBuildIndex (root := true) (pkg.facet `k).fetch
        discard k.await
      waitGate "k-reserved"
      (← storeRef).modify (·.erase (pkg.facet `c).key)
      signal "native-c"
      let c : Job Unit ← withBuildIndex (root := true) (pkg.facet `c).fetch
      try
        let some joining ← state.joining.get
          | error "checkFetchEndedJoin: joining job is absent"
        waitFinished joining
        recordEvent "joining-ended"
        signal "joining-ended"
        waitGate "k-done"
        discard holder.await
      finally
        signal "release-c"
      discard c.await
      return .nil⟩

@[«package_facet»] def fFacet : PackageFacetDecl :=
  ⟨`package.f, mkFacetJobConfig (memoize := false) fun pkg => traced "f" do
    recordEvent "rerun-f"
    let _k : Job Unit ← withBuildIndex (pkg.facet `k).fetch
    recordEvent "f-joined-k"
    return .nil⟩

target run pkg : Unit := do
  discard <| checkState pkg
  let c : Job Unit ← (pkg.facet `c).fetch
  discard c.await
  let snapshot ← getBuildStoreSnapshot
  let r ← Resident.Reuse.new {(← Resident.Settings.read) with watch := true}
  unless r.active do
    error "checkFetchEndedJoin: the resident watch is unavailable"
  r.kept.set (some {ws := ← getWorkspace, store := snapshot, cfg := "", includes := 0})
  r.keptRef.set snapshot
  signal "check-armed"
  recordEvent "check-started"
  r.check 0 (some (← gatePath "check.jsonl"))
  recordEvent "check-completed"
  IO.println "checkFetchEndedJoin: check returned"
  return .nil
