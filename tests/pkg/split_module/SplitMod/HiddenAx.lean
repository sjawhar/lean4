module

meta import SplitMod.HiddenEq
meta import Lean

/-! A `meta` importer of `SplitMod.HiddenEq`, which loads its `.ir.sig` and with it the constant of the
private `helperH`, but not the private theorem `hiddenEq` that its body uses: `helperH`'s axioms are
unknown here, not empty. -/

#eval show Lean.CoreM Unit from do
  let helper := Lean.mkPrivateNameCore `SplitMod.HiddenEq `helperH
  -- Control: the scenario needs the constant of `helperH` loaded here
  unless (← Lean.getEnv).contains helper do
    throwError "control failed: {helper} is not loaded here"
  let { axioms, unresolved } ← Lean.collectAxiomsCore helper
  if unresolved.isEmpty then
    throwError "collectAxiomsCore {helper} = {axioms} with nothing unresolved: the sorry of hiddenEq is hidden"
