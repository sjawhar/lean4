import Lake.Build.Usage.ToolchainIndex

/-!
Crafts stored toolchain indexes (`Lake.Usage.ToolchainIndex`) from a good blob, for usageToolchainIndex's rows:

- `rekey IN OUT KEY`: IN's index under the key KEY, as the index of another toolchain, Lake or format is.
- `faults IN OUT`: IN's index with one fault of each kind `lake usage index verify` lists: one contributor of one
  question left out, one contributor added with another digest, one declarer count raised by 5, and one view slot whose
  key names no view. Prints one line per fault.
-/

open Lean Lean.ModuleUsage Lake.Usage

unsafe def readIndex (path : System.FilePath) : IO ToolchainIndex :=
  return (← CompactedRegion.read (α := ToolchainIndex) path #[]).1

unsafe def saveIndex (path : System.FilePath) (t : ToolchainIndex) : IO Unit :=
  discard <| CompactedRegion.save path `usageToolchainIndexForge t #[] none

def faults (t : ToolchainIndex) : IO ToolchainIndex := do
  let entries := t.index.toList
  let some (q1, cs1) := entries.find? (·.2.size ≥ 2) | throw <| IO.userError "no question has two contributors"
  let some (q2, cs2) := entries.find? (fun (q, cs) => q != q1 && cs.size ≥ 1)
    | throw <| IO.userError "no second question"
  let some (n, k) := t.declarers.toList.head? | throw <| IO.userError "no declarer count"
  let some slot := t.indexed.toList.head? | throw <| IO.userError "no view slot"
  let sha := (slot.takeWhile (· != ':')).copy
  let some dropped := cs1.back? | throw <| IO.userError "no contributor to leave out"
  let some first := cs2[0]? | throw <| IO.userError "no contributor to copy"
  let added := {first with digest := {first.digest with lo := first.digest.lo + 1}}
  IO.println s!"fault missing: {q1} {dropped.module} {dropped.view}"
  IO.println s!"fault extra: {q2} {added.module} {added.view}"
  IO.println s!"fault declarers: {n} stored {k + 5} fresh {k}"
  IO.println s!"fault view: {sha}:noview"
  return {t with
    index := (t.index.insert q1 cs1.pop).insert q2 (cs2.push added)
    declarers := t.declarers.insert n (k + 5)
    indexed := t.indexed.insert s!"{sha}:noview" }

def main (args : List String) : IO UInt32 := do
  match args with
  | ["rekey", i, o, key] =>
    let t ← unsafe readIndex i
    unsafe saveIndex o {t with key}
    IO.println s!"rekeyed {t.key} to {key}"
    return 0
  | ["faults", i, o] =>
    let t ← unsafe readIndex i
    let t ← faults t
    unsafe saveIndex o t
    return 0
  | _ =>
    IO.eprintln "usage: forge.lean rekey IN OUT KEY | faults IN OUT"
    return 2
