import Lake

/-!
LINUX-3839: a build of many memoized keys, which `test.sh` times at two sizes. The `chain` facet of a
module of layer `l` fetches the `chain` of `fanIn` modules of layer `l - 1` and maps over their jobs,
so each key is reserved, published and finished, and its task holds its inputs' tasks. The modules
have no files. With `SCALE_MODE=tasks` the fetches run in a task that the creation starts, so
requests of one key overlap and join.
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
  let width ← envNat "SCALE_WIDTH" 100
  let mut deps : Array Module := #[]
  for j in [0:fanIn] do
    let some dep ← findModule? (modName (layer - 1) ((index + j) % width))
      | error s!"missing module {modName (layer - 1) ((index + j) % width)}"
    deps := deps.push dep
  if (← IO.getEnv "SCALE_MODE") == some "tasks" then
    let start : Job Unit := Job.nil
    start.bindM fun _ => do
      let jobs ← deps.mapM fun dep => fetch <| dep.facet `chain
      (Job.mixArray jobs).mapM fun _ => pure ()
  else
    let jobs ← deps.mapM fun dep => fetch <| dep.facet `chain
    (Job.mixArray jobs).mapM fun _ => pure ()

target scale _pkg : Unit := do
  let width ← envNat "SCALE_WIDTH" 100
  let layers ← envNat "SCALE_LAYERS" 20
  let mut jobs : Array (Job Unit) := #[]
  for index in [0:width] do
    let some mod ← findModule? (modName (layers - 1) index) | error "missing top module"
    jobs := jobs.push (← fetch <| mod.facet `chain)
  return Job.mixArray jobs
