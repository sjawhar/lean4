module

public import SplitMod.MetaLateCsimp
meta import Lean

/-! A plain importer runs the `meta` code of `SplitMod.MetaLateCsimp` from its `.olean`: `totalM` takes
its list borrowed. -/

run_meta do
  let some (.fdecl _ xs ..) := Lean.IR.findEnvDecl (← Lean.getEnv) ``totalM
    | Lean.throwError "no code for `totalM`"
  unless xs[0]!.borrow do Lean.throwError "`totalM` takes its list owned"
