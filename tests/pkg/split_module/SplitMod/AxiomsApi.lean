module

public import SplitMod.Sorry
meta import Lean

/-! `Lean.collectAxioms` refuses to report the axioms of a declaration that depends on one whose body
is not loaded here, such as a deferred declaration whose private file was not imported, unless asked
to leave those out, so a check that rejects unexpected axioms keeps rejecting a proof it cannot see.
`Lean.collectAxiomsCore` tells the known axioms and the unresolved declarations apart. -/

#eval show Lean.CoreM Unit from do
  let ok ← try
      let axs ← Lean.collectAxioms ``usesSorryThm
      throwError "collectAxioms usesSorryThm = {axs}, expected an error"
    catch e =>
      let msg ← e.toMessageData.toString
      pure (msg.contains "bodies are not loaded" && msg.contains "usesSorryThm")
  unless ok do
    throwError "collectAxioms usesSorryThm failed with an unexpected error"
  let axs ← Lean.collectAxioms ``usesSorryThm (onUnresolved := .ignore)
  unless axs.isEmpty do
    throwError "collectAxioms usesSorryThm (onUnresolved := .ignore) = {axs}, expected []"
  let { axioms, unresolved } ← Lean.collectAxiomsCore ``usesSorryThm
  unless axioms.isEmpty && unresolved == #[``usesSorryThm] do
    throwError "collectAxiomsCore usesSorryThm = {axioms}, {unresolved}, expected [], [usesSorryThm]"
