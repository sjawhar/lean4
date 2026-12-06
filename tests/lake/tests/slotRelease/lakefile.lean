import Lake
open Lake DSL

/-!
Fixture for a build slot that comes back after a failure inside it (LINUX-2683, form D1), in the
`lake` process itself, with two slots (`LEAN_NUM_THREADS=2`). `probe` runs steps through `runWithClaimWaits`, the
runner of a module's step, and each step takes a slot with `withBuildSlot` in `JobK`, the form of a module's waits:

1. a success control, suspended in its slot at a promise;
2. a failure inside the slot after the step resumes there, caught outside the slot;
3. the same failure in the blocking form (`JobK.block`), which does not suspend;
4. two steps that meet in their slots: both enter only if steps 2 and 3 gave their slots back. Their waits hold no
   thread, so a lost slot fails `probe` after 30 s (`slot lost: <k> of 2 entered`) and Lake still exits.

Each step's job is read with `IO.wait`, so that its log stays out of `probe`'s.
-/

package test

/--
A step that takes a slot, waits in it for `gate`, and then, with `fail`, fails there without an error entry; the
failure is caught outside the slot, and `caught` records it.
-/
def inSlot {ρ : Type} (step : String) (gate : IO.Promise Unit) (fail : Bool) (caught : IO.Ref Bool) :
    JobK ρ (ClaimLoop Unit) := do
  try
    withBuildSlot do
      discard <| waitTask (pure gate.result?) (IO.wait gate.result?)
      if fail then
        logInfo s!"slotRelease: failing inside the slot ({step})"
        throw (← getLogPos)
  catch _ =>
    caught.set true
  return .done ()

/-- A step that takes a slot, counts itself in `entered`, resolves `both` as the second, and waits in its slot for
`both`. -/
def meetInSlot {ρ : Type} (entered : IO.Ref Nat) (both : IO.Promise Unit) : JobK ρ (ClaimLoop Unit) := do
  withBuildSlot do
    if (← entered.modifyGet fun n => (n + 1, n + 1)) == 2 then
      both.resolve ()
    discard <| waitTask (pure both.result?) (IO.wait both.result?)
  return .done ()

/-- A task that ends after 30 s, or at once when it is cancelled. -/
def deadline : BaseIO (Task (Except IO.Error Unit)) :=
  IO.asTask (prio := .dedicated) do
    for _ in [0:300] do
      if ← IO.checkCanceled then return
      IO.sleep 100

target probe : Unit := Job.async (prio := .dedicated) do
  -- 1. The step suspends in its slot, and its job ends `.ok` once `gate` resolves
  let gate : IO.Promise Unit ← IO.Promise.new
  let caught ← IO.mkRef false
  let job ← runWithClaimWaits fun _ => inSlot "success" gate false caught
  if ← IO.hasFinished job.task then error "slotRelease: step 1 did not suspend in its slot"
  gate.resolve ()
  unless (← IO.wait job.task) matches .ok .. do error "slotRelease: step 1's job failed"
  -- 2. The step suspends in its slot, fails there once `gate` resolves, and catches the failure outside the slot
  let gate : IO.Promise Unit ← IO.Promise.new
  let caught ← IO.mkRef false
  let job ← runWithClaimWaits fun _ => inSlot "continuation" gate true caught
  if ← IO.hasFinished job.task then error "slotRelease: step 2 did not suspend in its slot"
  gate.resolve ()
  unless (← IO.wait job.task) matches .ok .. do error "slotRelease: step 2's job failed"
  unless ← caught.get do error "slotRelease: step 2's failure was not caught"
  -- 3. The same failure in the blocking form, with `gate` resolved first
  let gate : IO.Promise Unit ← IO.Promise.new
  gate.resolve ()
  let caught ← IO.mkRef false
  discard <| JobK.block (inSlot "blocking" gate true caught)
  unless ← caught.get do error "slotRelease: step 3's failure was not caught"
  -- 4. Two steps meet in their slots, which they enter only if every slot came back
  let entered ← IO.mkRef 0
  let both : IO.Promise Unit ← IO.Promise.new
  for _ in [0:2] do
    discard <| runWithClaimWaits fun _ => meetInSlot entered both
  let timer ← deadline
  if ← IO.waitAny [both.result?.map (sync := true) fun _ => true, timer.map (sync := true) fun _ => false] then
    IO.cancel timer
    logInfo "slotRelease: 2 of 2 slots back after 2 failures"
  else
    error s!"slotRelease: slot lost: {← entered.get} of 2 entered"
