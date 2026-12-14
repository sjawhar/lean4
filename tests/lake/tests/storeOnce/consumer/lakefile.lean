import Lake

/-! LINUX-3839: overlap built-in module dynlib creations and a configured link-library target. -/

open System Lake DSL

package storeOnceConsumer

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

target heldLibrary pkg : Dynlib := do
  IO.println "heldLibrary creation"
  signal "held"
  IO.sleep 3000
  let src ← inputFile (pkg.dir / "delay.c") false
  let obj ← buildO (pkg.buildDir / "delay.o") src #[] #["-fPIC"]
  buildSharedLib "store_once_delay" (pkg.sharedLibDir / nameToSharedLib "store_once_delay") #[obj] #[]

lean_lib T where
  moreLinkLibs := #[heldLibrary]

target race pkg : Unit := do
  let a := PartialBuildKey.mk (.facet (.module `T.A) `dynlib)
  let t := PartialBuildKey.mk (.facet (.module `T) `dynlib)
  let ja ← a.fetchIn pkg
  let jt ← (Job.pure ()).bindM (prio := .dedicated) fun _ => do
    waitFor "held"
    t.fetchIn pkg
  let jl ← (Job.pure ()).bindM (prio := .dedicated) fun _ => do
    waitFor "held"
    heldLibrary.fetch
  return (Job.collectArray #[ja, jt, jl.toOpaque]).map fun _ => ()
