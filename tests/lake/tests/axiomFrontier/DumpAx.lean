import Lean
open Lean

/--
Writes the axiom entries of the `.olean` file `args[0]` (those of `exportedAxiomsExt`, and of
`exportedAxiomFrontiersExt` where it exists) to `args[1]` as module data with nothing else, so that
two of them compare byte for byte, whatever the type of the entries.
-/
def main (args : List String) : IO Unit := do
  let [olean, out] := args | throw <| IO.userError "usage: DumpAx OLEAN OUT"
  let some (md, _) := (← readModuleDataPartsOfFile olean)[0]? | throw <| IO.userError s!"{olean}: no data"
  let entries := md.entries.filter fun (n, _) =>
    let s := n.toString
    s.endsWith ".exportedAxiomsExt" || s.endsWith ".exportedAxiomFrontiersExt"
  saveModuleData out `AxDump
    { isModule := md.isModule, imports := #[], constNames := #[], constants := #[], extraConstNames := #[], entries }
