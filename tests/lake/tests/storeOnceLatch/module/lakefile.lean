import Lake

/-!
LINUX-3839: replaced elaboration and IR jobs expose export-info callbacks that
fetch a reserved input or importInfo without having fetched presetup first.
The seed build supplies real artifacts for the non-module source T.
-/

open Lake DSL

package storeOnceLatchModule

lean_lib T

def variant : IO String := return (← IO.getEnv "LATCH_MODULE").getD "seed"

def gatePath (name : String) : IO System.FilePath := do
  let some dir ← IO.getEnv "STORE_ONCE_GATE_DIR"
    | throw <| IO.userError "STORE_ONCE_GATE_DIR is not set"
  return System.FilePath.mk dir / name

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

def waitFor (label : String) (ready : BaseIO Bool) : IO Unit := onDedicated do
  let start ← IO.monoMsNow
  while !(← ready) do
    if (← IO.monoMsNow) - start ≥ 60000 then
      throw <| IO.userError s!"{← variant}: latch timed out: {label}"
    IO.sleep 10

def waitGate (name : String) : IO Unit := do
  let path ← gatePath name
  waitFor name path.pathExists

def hold (key : BuildKey) : FetchM Unit := do
  IO.println s!"held creation {key}"
  signal "held-started"
  waitGate "release-held"

def waitForJoin (key : BuildKey) : FetchM Unit := onDedicatedFetch do
  let start ← IO.monoMsNow
  while true do
    let (made, joined, _) ← reservationCounts key
    if made + joined ≥ 2 then return
    if ← (← gatePath "join-raised").pathExists then return
    if (← IO.monoMsNow) - start ≥ 60000 then
      error s!"{← variant}: join latch timed out: {key}, reservations={made}, joins={joined}"
    IO.sleep 10

def checkCounts (key : BuildKey) : FetchM Unit := do
  let (made, joined, _) ← reservationCounts key
  unless (made, joined) == (1, 1) do
    error s!"{← variant}: expected one creation and one join of {key}, got {(made, joined)}"
  IO.println s!"counts {key} reservations={made} joins={joined}"

def savedArtifacts (mod : Module) : JobM ModuleOutputArtifacts := do
  let olean ← computeArtifact mod.oleanFile "olean"
  let ilean ← computeArtifact mod.ileanFile "ilean"
  return {isModule := false, olean, ilean}

@[«module_facet»] def replacedInput : ModuleFacetDecl :=
  ⟨Module.inputFacet, mkFacetJobConfig fun mod => do
    if (← variant) == "elab-input" then hold mod.input.key
    Module.inputFacetConfig.run mod⟩

@[«module_facet»] def replacedImportInfo : ModuleFacetDecl :=
  ⟨Module.importInfoFacet, mkFacetJobConfig fun mod => do
    let v ← variant
    if v == "elab-importInfo" || v == "meta" then hold mod.importInfo.key
    Module.importInfoFacetConfig.run mod⟩

@[«module_facet»] def replacedElabArts : ModuleFacetDecl :=
  ⟨Module.elabArtsFacet, mkFacetJobConfig fun mod => do
    let v ← variant
    if v == "elab-input" || v == "elab-importInfo" then
      return ← Job.async do
        waitGate "elab-ready"
        savedArtifacts mod
    Module.elabArtsFacetConfig.run mod⟩

@[«module_facet»] def replacedIRArts : ModuleFacetDecl :=
  ⟨Module.irArtsFacet, mkFacetJobConfig fun mod => do
    if (← variant) == "meta" then
      let result : IO.Promise (JobResult ModuleOutputArtifacts) ← IO.Promise.new
      let producer ← Job.async do
        let outcome : JobResult ModuleOutputArtifacts ← try
          waitGate "ir-ready"
          let arts ← savedArtifacts mod
          pure (.ok arts (← getThe JobState))
        catch pos =>
          pure (.error pos (← getThe JobState))
        result.resolve outcome
        signal "ir-resolved"
      discard <| registerJob "IR latch producer" producer
      return Job.ofTask result.result!
    Module.irArtsFacetConfig.run mod⟩

@[«module_facet»] def replacedExportInfo : ModuleFacetDecl :=
  ⟨Module.exportInfoFacet, mkFacetJobConfig fun mod => do
    if (← variant) == "meta" then
      return ← Job.async do
        waitGate "export-ready"
        let arts ← savedArtifacts mod
        let srcTrace : BuildTrace ← computeTrace (TextFilePath.mk mod.leanFile)
        return {
          srcTrace
          arts := .ofArrays #[#[arts.olean.path]]
          artsTrace := arts.olean.trace
          transTrace := .nil "seed transitive imports"
        }
    Module.exportInfoFacetConfig.run mod⟩

target run pkg : Unit := do
  let some mod := pkg.findModule? `T | error "missing T"
  let v ← variant
  unless v == "elab-input" || v == "elab-importInfo" || v == "meta" do
    error s!"unknown replacement variant: {v}"
  let arts ← savedArtifacts mod
  let srcTrace : BuildTrace ← computeTrace (TextFilePath.mk mod.leanFile)
  let holdInput := v == "elab-input"
  let key := if holdInput then mod.input.key else mod.importInfo.key
  let holder ← (Job.pure ()).mapM fun _ => do
    if holdInput then
      discard <| (← mod.input.fetch).await
    else
      discard <| (← mod.importInfo.fetch).await
  waitGate "held-started"
  let info ← if v == "meta" then do
    let info ← mod.metaExportInfo.fetch
    pure info.toOpaque
  else do
    let info ← mod.exportInfo.fetch
    pure info.toOpaque
  let observed ← Job.async do
    try discard info.await catch pos =>
      signal "join-raised"
      throw pos
  IO.println "export fetch returned; callbacks attached"
  let release ← Job.async do
    waitForJoin key
    -- Keep the reservation unfinished until the callback enters its wait.
    IO.sleep 200
    signal "release-held"
  if v == "meta" then
    let ir ← mod.irArts.fetch
    signal "ir-ready"
    -- The raw IR promise resolves its sync outer callback before this event is written.
    waitGate "ir-resolved"
    discard ir.await
    signal "export-ready"
  else
    signal "elab-ready"
  discard info.await
  discard observed.wait
  discard holder.await
  discard release.await
  checkCounts key
  if v == "meta" then
    let result ← (← mod.metaExportInfo.fetch).await
    unless result.allArts.olean? == some arts.olean.path do
      error "meta export info lost the seed olean"
    unless result.srcTrace.hash == srcTrace.hash do
      error "meta export info lost the seed source trace"
  else
    let result ← (← mod.exportInfo.fetch).await
    unless result.arts.olean? == some arts.olean.path do
      error "export info lost the seed olean"
    unless result.srcTrace.hash == srcTrace.hash do
      error "export info lost the source trace"
  IO.println s!"replacement {v} completed"
  return .nil
