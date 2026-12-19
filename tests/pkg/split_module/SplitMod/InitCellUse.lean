module

meta import SplitMod.InitCell
meta import Lean

/-! A `meta` importer of `SplitMod.InitCell` runs its initializer by the interpreter, from the `.ir`
that `leanir` wrote, as no native module initializer is loaded: `cell` holds `7`. -/

run_meta do
  let v ← cell.get
  unless v == 7 do Lean.throwError m!"`cell` holds {v}"
