import Lean

/-! Probe for S1Faults, never merged: `lean --run parts.lean FILE...` prints, for each module data file (an `.olean`
part or an `.ir` part), its entries of `Lean.regularInitAttr` and of the IR declaration map, and whether a declaration
named `aRef` or an `initFn` is among its constants. -/

open Lean

def main (files : List String) : IO UInt32 := do
  for f in files do
    let (md, _) ← readModuleData f
    let names := md.entries.map (·.1)
    IO.println s!"{f}: extensions {names.size}"
    for (ext, es) in md.entries do
      let s := ext.toString
      if (s.splitOn "regularInitAttr").length > 1 || (s.splitOn "declMapExt").length > 1 then
        IO.println s!"  {ext}: {es.size} entries"
    IO.println s!"  constants naming aRef: {md.constNames.filter (fun n => (n.toString.splitOn "aRef").length > 1) |>.size}"
    IO.println s!"  constants naming initFn: {md.constNames.filter (fun n => (n.toString.splitOn "initFn").length > 1) |>.size}"
  return 0
