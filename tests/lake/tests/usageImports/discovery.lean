import Lean
import Lake.CLI.UsageImports

/-!
The import discovery order that `lake usage-imports` computes from headers (`Lake.UsageImports.discoveryOrder`) is
Lean's: for each module named on the command line, the order of the environment's modules after Lean imports it as a
legacy file does, with every module's imports read from its `.olean`.
-/

open Lean

def main (args : List String) : IO UInt32 := do
  initSearchPath (← findSysroot)
  let mut fails := 0
  for a in args do
    let root := a.toName
    -- Every module of the closure, with its imports in header order
    let mut names : Array Name := #[]
    let mut index : Std.HashMap Name Nat := {}
    let mut imports : Array (Array Name) := #[]
    let mut todo := #[root]
    while !todo.isEmpty do
      let m := todo.back!
      todo := todo.pop
      if index.contains m then continue
      let (d, _) ← readModuleData (← findOLean m)
      index := index.insert m names.size
      names := names.push m
      let imps := d.imports.map (·.module)
      imports := imports.push imps
      todo := todo ++ imps
    let deps := imports.map fun imps => imps.map (index[·]!)
    let ours := (Lake.UsageImports.discoveryOrder names.size (deps[·]!) #[index[root]!]).map (names[·]!)
    let env ← importModules #[{ module := root }] {}
    let lean := env.header.moduleNames
    if ours == lean then
      IO.println s!"ok discovery {root}: {ours.size} modules"
    else
      let k := ((List.range (max ours.size lean.size)).find? fun k => ours[k]? != lean[k]?).getD 0
      IO.println s!"FAILURE discovery {root}: {ours.size} modules, Lean {lean.size}; first difference at {k}: \
        {ours[k]?} against {lean[k]?}"
      fails := fails + 1
  return if fails == 0 then 0 else 1
