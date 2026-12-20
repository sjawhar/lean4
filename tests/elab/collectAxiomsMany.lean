import Lean

/-! Batch axiom collection agrees with independent walks, including shared dependency cycles. -/

open Lean

/-- warning: declaration uses `sorry` -/
#guard_msgs in
theorem batchSorry : True := sorry

theorem batchNative : 1 + 1 = 2 := by native_decide

theorem batchClassical (p : Prop) : p ∨ ¬p := Classical.em p

def batchPure : Nat := 42

theorem batchSharedLeft : True ∧ True := ⟨batchSorry, trivial⟩
theorem batchSharedRight : True ∧ True := ⟨trivial, batchSorry⟩

noncomputable def batchPick : Nat := Classical.choice ⟨0⟩
mutual
inductive BatchA where
  | mk : Fin (batchPick + 1) → BatchB → BatchA
  | nil : BatchA
inductive BatchB where
  | mk : BatchA → BatchB
end

/-- info: collectAxiomsMany: loaded equivalence passed -/
#guard_msgs in
#eval show CoreM Unit from do
  let cs := #[``batchSorry, ``batchNative, ``batchClassical, ``batchPure,
    ``batchSharedLeft, ``batchSharedRight, ``BatchA, ``BatchB, ``BatchA.mk, ``BatchB.mk,
    ``batchSorry, `batchMissing]
  -- Literal checks ensure the fixtures exercise distinct axiom sets.
  unless (← collectAxioms ``batchSorry) == #[``sorryAx] do
    throwError "sorry fixture did not use sorryAx"
  unless (← collectAxioms ``batchNative) == #[`batchNative._native.native_decide.ax_1_1] do
    throwError "native fixture did not use its generated axiom"
  unless (← collectAxioms ``batchClassical) == #[``propext, ``Classical.choice, ``Quot.sound].qsort Name.lt do
    throwError "classical fixture did not use the classical axioms"
  unless (← collectAxioms ``batchPure).isEmpty do
    throwError "pure fixture unexpectedly used axioms"
  for localOnly in #[false, true] do
    for order in #[cs, cs.reverse, #[]] do
      let batch ← collectAxiomsManyCore order (localOnly := localOnly)
      unless batch.size == order.size do throwError "batch size mismatch"
      for (name, got) in batch, expectedName in order do
        unless name == expectedName do throwError "batch order mismatch"
        let expected ← collectAxiomsCore name (localOnly := localOnly)
        unless got.axioms == expected.axioms && got.unresolved == expected.unresolved do
          throwError "core batch mismatch for {name}"
  for policy in #[CollectAxioms.OnUnresolved.error, .ignore, .interactive] do
    let batch ← collectAxiomsMany cs (onUnresolved := policy)
    unless batch.size == cs.size do throwError "batch size mismatch"
    for (name, got) in batch, expectedName in cs do
      unless name == expectedName do throwError "batch order mismatch"
      unless got == (← collectAxioms name (onUnresolved := policy)) do
        throwError "batch mismatch for {name}"
  unless (← collectAxiomsMany #[]).isEmpty do throwError "empty batch mismatch"
  IO.println "collectAxiomsMany: loaded equivalence passed"
