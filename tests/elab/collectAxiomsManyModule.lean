module

import Lean

/-! Batch collection preserves partial results and the error policy for unloaded imported proofs. -/

open Lean

public axiom batchLocalAx : True
public theorem batchMixed : True ∧ (0 + 1 = 1 + 0) := ⟨batchLocalAx, Nat.add_comm 0 1⟩
public theorem batchLocal : True := batchLocalAx

/-- info: collectAxiomsMany: unloaded equivalence and errors passed -/
#guard_msgs in
#eval show CoreM Unit from do
  let cs := #[``batchMixed, ``batchLocal, ``Nat.add_comm, ``Classical.em, ``batchMixed]
  let unloaded ← collectAxiomsCore ``Nat.add_comm
  unless unloaded.axioms.isEmpty && unloaded.unresolved == #[``Nat.add_comm] do
    throwError "fixture did not leave Nat.add_comm's body unloaded"
  let mixed ← collectAxiomsCore ``batchMixed
  unless mixed.axioms == #[``batchLocalAx] && mixed.unresolved == #[``Nat.add_comm] do
    throwError "fixture did not retain both partial axioms and unresolved dependencies"
  for localOnly in #[false, true] do
    for order in #[cs, cs.reverse, #[]] do
      let batch ← collectAxiomsManyCore order (localOnly := localOnly)
      unless batch.size == order.size do throwError "batch size mismatch"
      for (name, got) in batch, expectedName in order do
        unless name == expectedName do throwError "batch order mismatch"
        let expected ← collectAxiomsCore name (localOnly := localOnly)
        unless got.axioms == expected.axioms && got.unresolved == expected.unresolved do
          throwError "unloaded core batch mismatch for {name}"
  let ignored ← collectAxiomsMany cs (onUnresolved := .ignore)
  unless ignored.size == cs.size do throwError "ignored batch size mismatch"
  for (name, got) in ignored, expectedName in cs do
    unless name == expectedName do throwError "ignored batch order mismatch"
    unless got == (← collectAxioms name (onUnresolved := .ignore)) do
      throwError "ignored batch mismatch for {name}"
  -- Compare failures after IO errors have been lifted into CoreM.
  for name in cs do
    let singleError ← try
      discard <| collectAxioms name
      pure none
    catch e => pure (some (← e.toMessageData.toString))
    let batchError ← try
      discard <| collectAxiomsMany #[``batchLocal, name]
      pure none
    catch e => pure (some (← e.toMessageData.toString))
    unless singleError == batchError do
      throwError "default error mismatch for {name}"
    if name == ``Nat.add_comm && singleError.isNone then
      throwError "default policy did not reject the unloaded proof"
  IO.println "collectAxiomsMany: unloaded equivalence and errors passed"
