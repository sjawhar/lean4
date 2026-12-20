module

import all SplitMod.MetaLateCsimp
meta import Lean

/-! An `import all` importer runs the `meta` code of `SplitMod.MetaLateCsimp` from the `.ir` that
`leanir` wrote: `totalM` must take its list borrowed, as in a plain importer and without the split. -/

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
  unless ← firstBorrowed (← irOf `SplitMod.MetaLateCsimp) ``totalM do
    Lean.throwError "`totalM` takes its list owned in the `.ir`"
