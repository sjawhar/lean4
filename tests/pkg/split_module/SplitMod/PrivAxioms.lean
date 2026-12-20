module

import SplitMod.PrivUser
meta import Lean

/-! A plain importer reaches an ordinary private theorem stand-in, not a split placeholder. Missing
axiom entries must fail closed: the default API rejects the unknown proof, the opt-out omits it,
and the detailed API reports the unresolved name separately. The printed result must say unknown. -/

set_option pp.privateNames true

#eval show Lean.CoreM Unit from do
  let mid := Lean.mkPrivateNameCore `SplitMod.PrivMid `SplitMod.PrivMid.midFact
  let user := `SplitMod.PrivUser.Release
  let env ← Lean.getEnv
  unless (env.find? mid).any (·.isAxiom) && (env.getModuleIdxFor? mid).isSome do
    throwError "control failed: {mid} is not an imported theorem stand-in"
  if Lean.SplitModule.isPlaceholder env mid then
    throwError "control failed: {mid} is a split placeholder, not the unsplit intermediary case"
  let rejected ← try
      let axs ← Lean.collectAxioms user
      throwError "collectAxioms {user} accepted {axs}, expected an error"
    catch e =>
      let msg ← e.toMessageData.toString
      pure (msg.contains "bodies are not loaded" && msg.contains mid.toString)
  unless rejected do
    throwError "collectAxioms {user} did not reject the unloaded private theorem {mid}"
  let ignored ← Lean.collectAxioms user (onUnresolved := .ignore)
  unless ignored.isEmpty do
    throwError "collectAxioms {user} with ignore = {ignored}, expected []"
  let { axioms, unresolved } ← Lean.collectAxiomsCore user
  unless axioms.isEmpty && unresolved == #[mid] do
    throwError "collectAxiomsCore {user} = {axioms}, {unresolved}, expected [], [{mid}]"
  unless (Lean.getOriginalConstKind? env mid).any (· matches .thm) do
    throwError "getOriginalConstKind? lost the private theorem kind of {mid}"

/--
info: 'SplitMod.PrivUser.Release' depends on imported declarations whose bodies are not loaded, so its axioms are unknown here; `import all` their modules to load them: [_private.SplitMod.PrivMid.0.SplitMod.PrivMid.midFact]
-/
#guard_msgs in
#print axioms SplitMod.PrivUser.Release
