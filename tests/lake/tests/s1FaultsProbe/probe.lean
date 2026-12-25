import Lean

/-! Probe for S1Faults, never merged: `lean --run probe.lean FILE.olean` prints, per part of the module, the kind of
`pub` there and the entries of the original-constant-kind table, and the size of every extension's entry array. -/

open Lean

unsafe def kindEntriesUnsafe (es : Array EnvExtensionEntry) : Array (Name × ConstantKind) :=
  es.map fun e => unsafeCast e

@[implemented_by kindEntriesUnsafe]
opaque kindEntries (es : Array EnvExtensionEntry) : Array (Name × ConstantKind)

def main : List String → IO UInt32
  | [file] => do
    let parts ← readModuleDataPartsOfFile file
    if parts.isEmpty then
      IO.println s!"UNKNOWN: {file} has no parts"
      return 1
    let labels := #["exported", "server", "private"]
    let kindsExt := mkPrivateNameCore `Lean.OriginalConstKind `Lean.privateConstKindsExt
    for ((md, _), i) in parts.zipIdx do
      let lvl := labels[i]?.getD s!"part{i}"
      match md.constNames.findIdx? (· == `pub) with
      | some j => IO.println s!"{lvl}: pub kind {repr (ConstantKind.ofConstantInfo md.constants[j]!)}"
      | none => IO.println s!"{lvl}: pub absent"
      for (ext, es) in md.entries do
        if ext == kindsExt then
          IO.println s!"{lvl}: originalKinds {(kindEntries es).map fun (n, k) => s!"{n}:{repr k}"}"
        IO.println s!"{lvl}: entries {ext} {es.size}"
    return 0
  | _ => do
    IO.eprintln "usage: lean --run probe.lean FILE.olean"
    return 2
