import Lean.Util.ModuleUsage.Contrib
open Lean ModuleUsage

/-- `lean --run forge.lean FILE`: rewrites the contribution record FILE with the `exact` digest of its last constant row
that has one changed, its views' `moduleDigest` recomputed (`Contrib.withViews`), so that it still decodes and differs
only in an item no importer that does not ask about that constant reads; prints the constant. -/
def main (args : List String) : IO UInt32 := do
  let [file] := args | throw <| IO.userError "usage: forge.lean FILE"
  let c ← IO.ofExcept <| Contrib.decode? (← IO.FS.readBinFile file)
  let some i := (List.range c.consts.size).reverse.find? fun i => c.consts[i]!.exact != Digest.absent
    | throw <| IO.userError s!"UNKNOWN: {file} has no constant row with an exact digest"
  let r := c.consts[i]!
  let r' : ConstRow := { r with exact := { r.exact with lo := r.exact.lo ^^^ 1 } }
  let views : Array View := c.moduleDigest.map fun (p : View × Digest) => p.1
  let c' := Contrib.withViews { c with consts := c.consts.set! i r' } views
  let bytes := c'.encode
  discard <| IO.ofExcept (Contrib.decode? bytes)
  IO.FS.writeBinFile file bytes
  IO.println s!"forged the exact digest of {r.name} in {file}"
  return 0
