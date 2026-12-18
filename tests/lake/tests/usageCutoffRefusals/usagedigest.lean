import Lean.Util.ModuleUsage.Basic

/-! Prints the digest that a `.usekey` records of the `.usage` it was written from (`Lean.ModuleUsage.Digest.ofBytes`)
for the bytes of the file given, so that `rf_noskip_only` can rebind a key to a rewritten `.usage`. -/

open Lean ModuleUsage

def main (args : List String) : IO Unit := do
  IO.println (Digest.ofBytes (← IO.FS.readBinFile args[0]!)).hex
