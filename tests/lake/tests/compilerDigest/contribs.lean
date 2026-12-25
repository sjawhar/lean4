import Lean.Util.ModuleUsage.Contrib

open Lean ModuleUsage

/-- `lean --run contribs.lean ROOT`: decodes each `.qcontrib` that the manifest of the toolchain at `ROOT` lists with
`Contrib.decode?`. Prints how many it decoded (and how many of them are core modules', `Init`, `Std` and `Lean`), and
one line for each record that does not decode or whose provenance is not `reconstructed`; exits 1 on any such record,
or when the manifest lists no `.qcontrib`. -/
def main (args : List String) : IO UInt32 := do
  let [root] := args | throw <| IO.userError "usage: contribs.lean ROOT"
  let root : System.FilePath := root
  let lines ← IO.FS.lines (root / "lib" / "lean" / "compiler-digest.manifest")
  let paths := lines.filterMap fun l =>
    match l.splitOn "\t" with
    | [_, _, p] => if p.endsWith ".qcontrib" then some p else none
    | _ => none
  if paths.isEmpty then
    IO.println s!"UNKNOWN: the manifest of {root} lists no .qcontrib"
    return 1
  let mut bad := 0
  let mut core := 0
  for p in paths do
    match Contrib.decode? (← IO.FS.readBinFile (root / p)) with
    | .error e =>
      IO.println s!"{p}: does not decode: {e}"
      bad := bad + 1
    | .ok c =>
      if c.provenance != .reconstructed then
        IO.println s!"{p}: provenance compiled, not reconstructed"
        bad := bad + 1
      else if [`Init, `Std, `Lean].contains c.module.getRoot then
        core := core + 1
  IO.println s!".qcontrib records the manifest lists: {paths.size}; decoded as reconstructed: {paths.size - bad} \
    ({core} of core modules); refused: {bad}"
  return if bad == 0 then 0 else 1
