import Lake

/-!
LINUX-3839: a build of many memoized keys while one join stays live, which `test.sh` times at two
sizes. `scale` makes two requests of `hub`, whose creation lasts until `scale` has built its keys, so
the second request joins the first and stays joined while the keys are fetched: with no live join,
`StoreReservations.recordEdge` checks no fetch. `hub`'s creation fetches nothing, so a check from its
join reaches none of the keys. The `chain` facet of a module of layer `l` fetches the `chain` of
`fanIn` modules of layer `l - 1` and maps over their jobs, so each key is reserved, published and
finished, and its task holds its inputs' tasks. The modules have no files.
-/

open Lake DSL

package storeOnceScale

lean_lib R

def envNat (name : String) (default : Nat) : IO Nat :=
  return ((← IO.getEnv name).bind String.toNat?).getD default

def fanIn : Nat := 4

def modName (layer index : Nat) : Lean.Name :=
  .num (.num `R layer) index

def position : Lean.Name → Option (Nat × Nat)
  | .num (.num (.str .anonymous "R") layer) index => some (layer, index)
  | _ => none

module_facet chain mod : Unit := do
  let some (layer, index) := position mod.name | error s!"not a scale module: {mod.name}"
  if layer == 0 then return Job.nil
  let width ← envNat "SCALE_WIDTH" 50
  let mut jobs : Array (Job Unit) := #[]
  for j in [0:fanIn] do
    let name := modName (layer - 1) ((index + j) % width)
    let some dep ← findModule? name | error s!"missing module {name}"
    jobs := jobs.push (← fetch <| dep.facet `chain)
  (Job.mixArray jobs).mapM fun _ => pure ()

def releasedPath (pkg : Package) : System.FilePath :=
  pkg.buildDir / "hub.released"

target hub pkg : Unit := do
  while !(← (releasedPath pkg).pathExists) do
    IO.sleep 5
  return .nil

open Lean Elab Command in
-- A Lake without the build store's reservations, as at the r24 cut that this case is also run on,
-- has neither `reservationCounts` nor the live-join counter.
run_cmd do
  let state ← if (← getEnv).contains `Lake.reservationCounts then
      `(fun pkg => do
        let (_, joined, _) ← Lake.reservationCounts (pkg.target `hub).key
        return some (joined, ← (← Lake.getBuildContext).storeReservations.liveJoins.get))
    else
      `(fun _ => return none)
  elabCommand <| ← `(command|
    def $(mkIdent `joinState) : Lake.Package → Lake.FetchM (Option (Nat × Nat)) := $state)

/--
Builds the `chain` of the top layer of `SCALE_LAYERS` layers of `SCALE_WIDTH` modules once a second
request of `hub` has joined the first, and prints the milliseconds that took and the live joins before
and after.
-/
target scale pkg : Unit := do
  let width ← envNat "SCALE_WIDTH" 50
  let layers ← envNat "SCALE_LAYERS" 20
  let released := releasedPath pkg
  IO.FS.createDirAll pkg.buildDir
  if ← released.pathExists then IO.FS.removeFile released
  let requests ← (Array.range 2).mapM fun _ =>
    Job.async (prio := .dedicated) do (← hub.fetch).await
  let mut jobs : Array (Job Unit) := #[]
  try
    let deadline := (← IO.monoMsNow) + 60000
    while (← joinState pkg).any (·.1 == 0) do
      if (← IO.monoMsNow) > deadline then error "the second request of hub did not join the first"
      IO.sleep 1
    let before ← joinState pkg
    let start ← IO.monoNanosNow
    for index in [0:width] do
      let some mod ← findModule? (modName (layers - 1) index) | error "missing top module"
      jobs := jobs.push (← fetch <| mod.facet `chain)
    for job in jobs do
      discard <| IO.wait job.task
    let ms := ((← IO.monoNanosNow) - start) / 1000000
    let after ← joinState pkg
    let joins := match before, after with
      | some (_, b), some (_, a) => s!"{b},{a}"
      | _, _ => "-"
    if before.any (·.2 == 0) || after.any (·.2 == 0) then
      error s!"no join was live while the keys were fetched: live joins before,after={joins}"
    IO.println s!"scale keys={width * layers} ms={ms} joins={joins}"
  finally
    IO.FS.writeFile released ""
  return Job.mixArray (requests ++ jobs)
