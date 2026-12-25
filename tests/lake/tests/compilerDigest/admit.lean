import Lean.Util.ToolchainDigest

/-- `lean --run admit.lean ROOT FALLBACK`: the admission of the toolchain at `ROOT` with the fallback directory
`FALLBACK` (`Lean.Toolchain.admitVerifying`, which gives the manifest it checked); prints `admitted`, or
`unverified: <file>: <why>` and exits 1. -/
def main (args : List String) : IO UInt32 := do
  let [root, fallback] := args | throw <| IO.userError "usage: admit.lean ROOT FALLBACK"
  match ← Lean.Toolchain.admitVerifying root fallback with
  | .ok _ =>
    IO.println "admitted"
    return 0
  | .error (file, why) =>
    IO.println s!"unverified: {file}: {why}"
    return 1
