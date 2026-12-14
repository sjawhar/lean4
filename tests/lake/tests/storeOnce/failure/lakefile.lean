import Lake

/-! LINUX-3839: export-info failures stay in the job, and failed elaboration never waits for input. -/

open System Lake DSL

package storeOnceFailure

lean_lib T

def gateFile (name : String) : IO FilePath := do
  let some dir ← IO.getEnv "STORE_ONCE_GATE_DIR"
    | throw <| IO.userError "STORE_ONCE_GATE_DIR is not set"
  return FilePath.mk dir / name

def signal (name : String) : IO Unit := do
  IO.FS.writeFile (← gateFile name) ""

-- `IO.sleep` keeps its pool worker, while a pool task blocked in `IO.wait` lets the task manager
-- start another; so each latch polls on a dedicated thread and its caller waits for it.
def onDedicated (loop : IO α) : IO α := do
  match ← IO.wait (← IO.asTask (prio := .dedicated) loop) with
  | .ok a => return a
  | .error e => throw e

def waitFor (name : String) : IO Unit := onDedicated do
  let file ← gateFile name
  let start ← IO.monoMsNow
  while !(← file.pathExists) do
    if (← IO.monoMsNow) - start ≥ 60000 then
      throw <| IO.userError s!"gate timed out: {name}"
    IO.sleep 10

@[«module_facet»] def replacedElabArts : ModuleFacetDecl :=
  ⟨Module.elabArtsFacet, mkFacetJobConfig fun _ => do
    if (← IO.getEnv "EXPORT_FAILURE_VARIANT") == some "b" then
      Job.async do error "elabArts failed"
    else
      return Job.pure {isModule := false, olean := default, ilean := default}⟩

@[«module_facet»] def replacedInput : ModuleFacetDecl :=
  ⟨Module.inputFacet, mkFacetJobConfig fun _ => do
    signal "input-created"
    if (← IO.getEnv "EXPORT_FAILURE_VARIANT") == some "b" then
      Job.async (prio := .dedicated) do
        waitFor "releaseInput"
        error "released input failed"
    else
      error "input creation failed"⟩

def showResult (r : JobResult ModuleExportInfo) : IO Unit := do
  match r with
  | .ok _ s =>
    IO.println "export job: success"
    IO.println s.log.toString
  | .error pos s =>
    IO.println s!"export job: failure position={pos.val}"
    for entry in s.log.entries do
      IO.println s!"export log: {entry}"

target exportInfoFailure pkg : Unit := do
  let some mod := pkg.findModule? `T | error "missing T"
  try
    let job ← mod.exportInfo.fetch
    IO.println "export fetch: returned job"
    showResult (← job.wait)
  catch pos =>
    IO.println s!"export fetch: threw position={pos.val}"
    for entry in (← getThe Log).entries do
      IO.println s!"export fetch log: {entry}"
  signal "releaseInput"
  return .nil
