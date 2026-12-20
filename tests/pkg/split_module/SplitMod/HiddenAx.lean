module

meta import SplitMod.HiddenEq
meta import Lean

/-! The bounded `.ir.sig` carries helperH's code and name, not its kernel payload: an absent constant
with no stored axiom entry must be unresolved, not silently have no axioms. `hiddenPublic` also tests
a legitimately loaded public theorem whose deferred proof uses the private sorry lemma `hiddenEq`;
its proof is not loaded here, so its axioms must be unresolved as well. -/

#eval show Lean.CoreM Unit from do
  let helper := Lean.mkPrivateNameCore `SplitMod.HiddenEq `helperH
  if (← Lean.getEnv).contains helper then
    throwError "control failed: {helper}'s kernel payload should not be loaded here"
  let { axioms, unresolved } ← Lean.collectAxiomsCore helper
  if unresolved.isEmpty then
    throwError "collectAxiomsCore {helper} = {axioms} with nothing unresolved: the sorry of hiddenEq is hidden"
  unless unresolved.contains helper do
    throwError "collectAxiomsCore did not report the absent {helper} as unresolved"
  let publicThm := `hiddenPublic
  let env ← Lean.getEnv
  unless env.contains publicThm do
    throwError "control failed: {publicThm} is not loaded here"
  let hidden := Lean.mkPrivateNameCore `SplitMod.HiddenEq `hiddenEq
  if env.contains hidden then
    throwError "control failed: the private sorry lemma {hidden} is loaded here"
  let { axioms, unresolved } ← Lean.collectAxiomsCore publicThm
  if unresolved.isEmpty then
    throwError "collectAxiomsCore {publicThm} = {axioms} with nothing unresolved"
