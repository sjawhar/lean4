import Lean
open Lean

/-! `importModulesDescribed`, which `lake usage-imports` runs over a header graph it describes, discovers modules in
`importModulesCore`'s order: here on the closure of `Lean`, each module described by the header of its `.olean`, as the
tool describes a toolchain module (the same data for each of its parts). -/

#eval show IO Unit from do
  let roots : Array Import := #[{ module := `Init }, { module := `Lean }]
  let ((), real) ← (importModulesCore roots).run
  let mut headers : Std.HashMap Name ModuleData := {}
  for m in real.discoveryOrder do
    let (d, _) ← readModuleData (← findOLean m)
    headers := headers.insert m d
  let reader (i : Import) : IO (Array ModuleData) := do
    let some d := headers[i.module]? | throw <| IO.userError s!"no header of {i.module}"
    return #[d, d, d]
  let ((), described) ← (importModulesDescribed roots reader).run
  unless real.discoveryOrder.size > 100 do
    throw <| IO.userError s!"only {real.discoveryOrder.size} modules discovered"
  unless real.discoveryOrder == described.discoveryOrder do
    let k := (real.discoveryOrder.zip described.discoveryOrder).findIdx? (fun (a, b) => a != b)
    throw <| IO.userError s!"the orders differ ({real.discoveryOrder.size} and {described.discoveryOrder.size} \
      modules), first at {k}"
