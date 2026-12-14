module
import Lake
import all Lake.Build.Module
import all Lake.Build.RemoteExec
import Lake.Load.Workspace
open System Lake

def selected (name : Lean.Name) : JobM Module := do
  let some mod ← findModule? name | error s!"missing test module {name}"
  return mod

def promoteTest (mod : Module) (s : RemoteSession) : JobM Unit := do
  match ← mod.serviceFor s with
  | .ok _ => pure ()
  | .error _ => error s!"test promotion failed: {mod.name}"

def traced (mod : Module) (setup : ModulePreSetup) (s : RemoteSession)
    (view : ModulePromotionState) : JobM BuildTrace := do
  match ← mod.retraceInputsIn setup s view with
  | .ok trace => return trace
  | .error why => error why

def snapshot : FetchM (Job Unit) := withRegisterJob "snapshot fixture" <| Job.async do
  let root ← selected `T.Root
  let leaf ← selected `T.A0
  let right ← selected `T.Right
  let setup ← (← root.presetup.fetch).await
  let some session ← remoteSession? | error "the snapshot fixture needs service mode"
  promoteTest leaf session
  let before ← moduleRetraceView
  let traceBefore ← traced root setup session before
  let build ← moduleBuildState
  promoteTest right session
  let after ← moduleRetraceView
  let traceAfter ← traced root setup session after
  let cached ← moduleRetraceView
  unless cached.summaries.contains right.name do error "the final selection did not become closed"
  let oldReader ← traced root setup session before
  unless sameRetrace oldReader traceBefore do error "a later memo contaminated an earlier promoted snapshot"
  if traceBefore.hash == traceAfter.hash then error "the fixture did not change the consumer's dependency key"
  let openMemo ← build.retrace.atomically (m := BaseIO) get
  unless openMemo.selections.contains right.name do error "the late producer did not settle"
  promoteTest root session
  logInfo "PASS snapshot: open results stay local and late promotion preserves earlier readers"

def failedSelection : FetchM (Job Unit) := withRegisterJob "materialization fixture" <| Job.async do
  let root ← selected `T.Root
  let right ← selected `T.Right
  discard <| (← root.presetup.fetch).await
  let some session ← remoteSession? | error "the failure fixture needs service mode"
  match ← right.serviceFor session with
  | .ok _ => error "the invalid materialization unexpectedly succeeded"
  | .error _ => pure ()
  let state ← moduleRetraceView
  if state.selections.contains right.name || state.summaries.contains right.name then
    error "a failed producer was sealed or cached"
  logInfo "PASS failedSelection: invalid materialization produces neither a seal nor a memo entry"

def retrySelection : FetchM (Job Unit) := withRegisterJob "retry fixture" <| Job.async do
  let root ← selected `T.Root
  let leaf ← selected `T.A0
  let other ← selected `T.Z
  let setup ← (← root.presetup.fetch).await
  let some session ← remoteSession? | error "the retry fixture needs service mode"
  let some down ← IO.getEnv "FAKE_DOWN_FILE" | error "the retry fixture needs a service outage path"
  promoteTest other session
  IO.FS.writeFile down "down"
  match ← leaf.serviceFor session with
  | .error (.unavailable ..) => pure ()
  | _ => error "the first producer attempt did not report UNAVAILABLE"
  IO.FS.removeFile down
  let unavailable ← moduleRetraceView
  let traceBefore ← traced root setup session unavailable
  promoteTest leaf session
  let traceAfter ← traced root setup session (← moduleRetraceView)
  if traceBefore.hash == traceAfter.hash then error "retry selected no changed producer bytes"
  promoteTest root session
  if unavailable.selections.contains leaf.name || unavailable.summaries.contains leaf.name then
    error "an unavailable attempt was sealed or cached"
  logInfo "PASS retrySelection: a new successful attempt replaces no unfinished or negative shared summary"

def cancelled : FetchM (Job Unit) := withRegisterJob "cancellation fixture" <| Job.async do
  let root ← selected `T.Root
  let leaf ← selected `T.A0
  discard <| (← root.presetup.fetch).await
  let some session ← remoteSession? | error "the cancellation fixture needs service mode"
  let some tk := (← getBuildContext).cancelTk? | error "the cancellation fixture needs a build token"
  let some barrier ← IO.getEnv "FAKE_ANSWER_BARRIER" | error "the cancellation fixture needs an answer barrier"
  let held := FilePath.mk (barrier ++ ".ran")
  let release := FilePath.mk (barrier ++ ".answer")
  let pending ← Job.async (prio := .dedicated) do
    discard <| leaf.serviceFor session
  for _ in [:6000] do
    if ← held.pathExists then break
    IO.sleep 10
  unless ← held.pathExists do error "no promotion reached the post-restore cancellation point"
  tk.set
  IO.FS.writeFile release ""
  let result ← pending.wait
  unless result.isCanceled do error "the held producer ignored build cancellation"
  let state ← moduleRetraceView
  if state.promoted.contains leaf.name || state.selections.contains leaf.name ||
      state.summaries.contains leaf.name then
    error "a cancelled producer published promotion, seal or memo state"
  let trace ← readTraceFile leaf.traceFile
  if trace.remote?.isSome then error "a cancelled promotion published a service record"
  logInfo "PASS cancelled: cancellation after restore publishes no trace, promotion, seal or summary"

def memoryLimit : FetchM (Job Unit) := withRegisterJob "memory fixture" <| Job.async do
  let root ← selected `T.Root
  let right ← selected `T.Right
  let setup ← (← root.presetup.fetch).await
  let some session ← remoteSession? | error "the memory fixture needs service mode"
  promoteTest right session
  let build ← moduleBuildState
  build.retrace.atomically (m := BaseIO) do
    modify fun state => {state with summaries := {}, retained := retraceMemoLimit}
  let view ← moduleRetraceView
  let trace ← traced root setup session view
  let fresh ← traced root setup session {view with summaries := {}}
  unless sameRetrace trace fresh do error "memo exhaustion changed the dependency trace"
  let state ← moduleRetraceView
  unless state.summaries.isEmpty && state.retained == retraceMemoLimit do
    error "the closed-summary memo exceeded its retention allowance"
  logInfo "PASS memoryLimit: exhausted memo allowance keeps exact fresh tracing without retaining summaries"

def lateClosure (race : Bool) : FetchM (Job Unit) := withRegisterJob "closure fixture" <| Job.async do
  let root ← selected `T.Root
  let other ← selected `T.Other
  let w ← selected `T.W
  let x ← selected `T.X
  let z ← selected `T.Z
  let setup ← (← root.presetup.fetch).await
  let otherSetup ← (← other.presetup.fetch).await
  let some session ← remoteSession? | error "the late-closure fixture needs service mode"
  promoteTest w session
  promoteTest x session
  let before ← moduleRetraceView
  if before.promoted.contains z.name || before.selections.contains z.name then
    error "the fixture settled Z before X's first summary"
  let first ← traced root setup session before
  let pending? ← if race then do
      let some barrier ← IO.getEnv "RETRACE_VIEW_BARRIER" | error "the race fixture needs a view barrier"
      IO.FS.writeFile (barrier ++ ".armed") ""
      let reader ← Job.async (prio := .dedicated) do
        traced root setup session (← moduleRetraceView)
      for _ in [:6000] do
        if (← IO.hasFinished reader.task) || (← (FilePath.mk (barrier ++ ".held")).pathExists) then break
        IO.sleep 10
      unless (← IO.hasFinished reader.task) || (← (FilePath.mk (barrier ++ ".held")).pathExists) do
        error "the earlier reader reached neither its view nor the reversed-order barrier"
      pure (some (reader, barrier))
    else pure none
  promoteTest z session
  discard <| traced other otherSetup session (← moduleRetraceView)
  if let some (reader, barrier) := pending? then
    IO.FS.writeFile (barrier ++ ".release") ""
    let earlier ← reader.await
    unless sameRetrace earlier first do error "an earlier reader took a later summary"
  let last ← traced root setup session (← moduleRetraceView)
  if sameRetrace first last then error "Z's changed output did not change the consumer trace"
  let earlier ← traced root setup session before
  unless sameRetrace earlier first do error "late publication changed an immutable earlier view"
  logInfo "PASS lateClosure: W/X/Z traces and closed summaries match fresh recursion before and after Z"

def serviceRequests : IO (Array Lean.Json) := do
  let mut requests := #[]
  for line in (← IO.FS.readFile "requests.jsonl").splitOn "\n" do
    if line.isEmpty then continue
    let .ok value := Lean.Json.parse line | throw <| IO.userError "invalid fake-service request log"
    let method := (value.getObjValAs? String "method").toOption
    if method == some "run" || method == some "materialize" then
      requests := requests.push value
  return requests

/-- Builds `target` here without the service or the artifact cache, so its outputs are local and promotable. -/
def localBuild (target : String) : IO Unit := do
  let some lake ← IO.getEnv "LAKE" | throw <| IO.userError "precondition failed: LAKE names no Lake to build with"
  let out ← IO.Process.output {
    cmd := lake, args := #["build", target]
    env := #[("LAKE_REMOTE_EXEC", none), ("LAKE_ARTIFACT_CACHE", some "false"), ("LAKE_RESTORE_ARTIFACTS", some "false")]}
  unless out.exitCode == 0 do
    throw <| IO.userError s!"precondition failed: the local build of {target} failed:\n{out.stdout}{out.stderr}"

/--
One build that promotes A0 and then traces its consumer A1. The earlier build requires that the memo then holds A0's
summary; the later build requires the retrace oracle, which compares A1's trace with fresh recursion.
-/
def promotedPair (label : String) (later : Bool) : FetchM (Job Unit) :=
  withRegisterJob s!"generation fixture ({label})" <| Job.async do
    let some session ← remoteSession? | error "the generation fixture needs service mode"
    let producer ← selected `T.A0
    let consumer ← selected `T.A1
    promoteTest producer session
    unless (← moduleRetraceView).promoted.contains producer.name do
      error s!"precondition failed: A0 is not promoted in the {label} build"
    logInfo s!"precondition: A0 is promoted in the {label} build"
    if later then
      unless (← getLakeEnv).verifyRetrace do error "precondition failed: the retrace oracle is off"
      logInfo "precondition: the retrace oracle is on"
    let setup ← (← consumer.presetup.fetch).await
    discard <| traced consumer setup session (← moduleRetraceView)
    unless later do
      unless (← moduleRetraceView).summaries.contains producer.name do
        error "precondition failed: the memo holds no summary of A0"
      logInfo "precondition: the memo holds A0's summary"

def generations (ws : Workspace) : IO Unit := do
  let seedA0 ← IO.FS.readFile "T/A0.lean"
  let build : FetchM (Job Unit) := withRegisterJob "generation fixture" <| Job.async do
    let some session ← remoteSession? | error "the generation fixture needs service mode"
    let initial ← moduleRetraceView
    let root ← selected `T.Root
    let setup ← (← root.presetup.fetch).await
    discard <| traced root setup session initial
    discard <| (← root.elabArts.fetch).await
    promoteTest root session
  ws.runBuild build {verbosity := .verbose}
  let requests ← serviceRequests
  let output ← IO.FS.readBinFile ".lake/build/lib/lean/T/Root.olean"
  ws.runBuild build {verbosity := .verbose}
  unless (← serviceRequests) == requests do
    throw <| IO.userError "an unchanged second build sent new service requests"
  unless (← IO.FS.readBinFile ".lake/build/lib/lean/T/Root.olean") == output do
    throw <| IO.userError "an unchanged second build changed its selected output"
  IO.println "PASS generations: an unchanged second build preserves requests, outputs and fresh trace identity"
  IO.FS.writeFile "T/A0.lean" ((← IO.FS.readFile "T/A0.lean") ++ "\n")
  ws.runBuild build {verbosity := .verbose}
  IO.println "PASS generations: changed same-name producers match fresh traces in a later build"
  -- A carried summary reaches a trace only when a later build promotes the producer again. The earlier build uses
  -- the seed source, whose summary the first build already computed, so only the later build's change is new.
  IO.FS.writeFile "T/A0.lean" seedA0
  localBuild "T.A0"
  ws.runBuild (promotedPair "earlier" false) {verbosity := .verbose}
  let earlier ← IO.FS.readBinFile ".lake/build/lib/lean/T/A0.olean"
  IO.FS.writeFile "T/A0.lean" (seedA0 ++ "def a0Generation : Nat := 2390\n")
  localBuild "T.A0"
  if (← IO.FS.readBinFile ".lake/build/lib/lean/T/A0.olean") == earlier then
    throw <| IO.userError "precondition failed: A0's output did not change"
  IO.println "precondition: A0's output changed"
  ws.runBuild (promotedPair "later" true) {verbosity := .verbose}
  -- The driver's `--no-build` check needs A0's consumers built against its changed output.
  ws.runBuild build {verbosity := .verbose}
  IO.println "PASS generations: a later build traces A1 with the A0 summary that it computes, not an earlier build's"

public def main (args : List String) : IO UInt32 := do
  let [tree, action] := args
    | throw <| IO.userError "usage: lean --run cases.lean TREE {snapshot|failedSelection|retrySelection|cancelled|memoryLimit|lateClosure|snapshotRace|generations}"
  unless ["snapshot", "failedSelection", "retrySelection", "cancelled", "memoryLimit", "lateClosure", "snapshotRace", "generations"].contains action do
    throw <| IO.userError s!"unknown retrace fixture: {action}"
  let tree ← IO.FS.realPath tree
  let (elan?, lean?, lake?) ← findInstall?
  let some lean := lean? | throw <| IO.userError "Lean installation not found"
  let some lake := lake? | throw <| IO.userError "Lake installation not found"
  let lakeEnv ← Env.compute lake lean elan? |>.toIO IO.userError
  let some ws ← (loadWorkspace {lakeEnv, wsDir := tree, updateToolchain := false}).toBaseIO
    | throw <| IO.userError "could not load the retrace fixture workspace"
  IO.Process.setCurrentDir tree
  match action with
  | "snapshot" => ws.runBuild snapshot {verbosity := .verbose}
  | "failedSelection" => ws.runBuild failedSelection {verbosity := .verbose}
  | "retrySelection" => ws.runBuild retrySelection {verbosity := .verbose}
  | "cancelled" => ws.runBuild cancelled {verbosity := .verbose, failFast := true}
  | "memoryLimit" => ws.runBuild memoryLimit {verbosity := .verbose}
  | "lateClosure" => ws.runBuild (lateClosure false) {verbosity := .verbose}
  | "snapshotRace" => ws.runBuild (lateClosure true) {verbosity := .verbose}
  | _ => generations ws
  return 0
