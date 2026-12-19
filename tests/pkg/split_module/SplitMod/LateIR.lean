module

import all SplitMod.LateCsimp
import all SplitMod.LateSpec
import all SplitMod.LateImplBy
meta import Lean

/-! An `import all` importer loads the `.ir` that `leanir` wrote for these split modules: each
declaration compiled during elaboration has the code it was compiled to then, as without the split,
not code compiled again after later attributes. -/

/-- The IR that `leanir` wrote for `mod` (its `.ir`), as an `import all` importer loads it. -/
meta def irOf (mod : Lean.Name) : Lean.MetaM (Array Lean.IR.Decl) := do
  let env ← Lean.getEnv
  let some idx := env.getModuleIdx? mod | Lean.throwError m!"module `{mod}` is not imported"
  let ir := Lean.IR.declMapExt.getModuleIREntries env idx
  if ir.isEmpty then Lean.throwError m!"no `.ir` of `{mod}` is loaded"
  return ir

/-- Whether the first parameter of `decl` in `ir` is borrowed. -/
meta def firstBorrowed (ir : Array Lean.IR.Decl) (decl : Lean.Name) : Lean.MetaM Bool := do
  let some (.fdecl _ xs ..) := ir.find? (·.name == decl)
    | Lean.throwError m!"no code for `{decl}`"
  return xs[0]!.borrow

run_meta do
  -- `total` takes its list borrowed, as compiled before the `@[csimp]` theorem
  unless ← firstBorrowed (← irOf `SplitMod.LateCsimp) ``total do
    Lean.throwError "`total` takes its list owned in the `.ir`"
  -- `specTotal` calls the specialization of `mapBefore` made when it was compiled
  unless (← irOf `SplitMod.LateSpec).any (·.name.toString == "mapBefore._at_.specTotal.spec_0") do
    Lean.throwError "no code for `mapBefore._at_.specTotal.spec_0` in the `.ir`"
  -- `implTarget` keeps the code it was compiled to before `implemented_by`
  unless (← irOf `SplitMod.LateImplBy).any (·.name == ``implTarget) do
    Lean.throwError "no code for `implTarget` in the `.ir`"
