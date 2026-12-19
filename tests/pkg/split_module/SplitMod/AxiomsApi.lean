module

public import SplitMod.Sorry
meta import Lean

/-! `Lean.collectAxioms` still names a deferred declaration whose proof is not loaded here, as it did
before split modules, so a check that rejects unexpected axioms keeps rejecting a proof it cannot
see. `Lean.collectAxiomsAndPending` tells the two apart. -/

#eval show Lean.CoreM Unit from do
  let axs ← Lean.collectAxioms ``usesSorryThm
  unless axs == #[``sorryThm] do
    throwError "collectAxioms usesSorryThm = {axs}, expected [sorryThm]"
  let (axs, pending) ← Lean.collectAxiomsAndPending ``usesSorryThm
  unless axs.isEmpty && pending == #[``sorryThm] do
    throwError "collectAxiomsAndPending usesSorryThm = {axs}, {pending}, expected [], [sorryThm]"
