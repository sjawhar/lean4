import Lean.Util.ModuleUsage.Trace

/-!
`lean --run qtraceplant.lean IN OUT NAME TAG`: writes to OUT the question trace IN (`.qtrace`) with the field byte of its
first `const NAME` question set to TAG and the question table's SHA-256 written again, so that the field byte is the
record's only defect. Prints `UNKNOWN` and fails when IN does not decode, does not encode back to its own bytes, has no
`const NAME` question, or its table or the table's SHA-256 is not found once in IN.
-/

open Lean.ModuleUsage

/-- The offsets at which `pat` occurs in `bytes`. -/
def occurrences (bytes pat : ByteArray) : Array Nat := Id.run do
  let mut out := #[]
  if pat.size == 0 || pat.size > bytes.size then return out
  for i in [0:bytes.size - pat.size + 1] do
    if bytes.extract i (i + pat.size) == pat then out := out.push i
  return out

/-- `bytes` with `new` written over the `new.size` bytes at offset `pos`. -/
def overwrite (bytes new : ByteArray) (pos : Nat) : ByteArray :=
  bytes.extract 0 pos ++ new ++ bytes.extract (pos + new.size) bytes.size

def unknown (msg : String) : IO UInt32 := do
  IO.eprintln s!"UNKNOWN: {msg}"
  return 1

def main : List String → IO UInt32
  | [inp, out, name, tagArg] => do
    let bytes ← IO.FS.readBinFile inp
    let t ← match Trace.decode? bytes with
      | .ok t => pure t
      | .error e => return (← unknown s!"{inp} does not decode: {e}")
    if t.encode != bytes then return (← unknown s!"{inp} does not encode back to its own bytes")
    let some tag := tagArg.toNat? | return (← unknown s!"field tag {tagArg} is no number")
    let n := name.toName
    let some i := t.questions.findIdx? (fun (q, _) => q.kind == .const && q.names == #[n])
      | return (← unknown s!"{inp} has no const {name} question")
    let ids := nameIds (nameTableOf (t.questions.foldl (fun acc (q, _) => acc ++ q.names) #[]))
    let enc (qs : Array (Question × Digest)) : ByteArray :=
      (qs.foldl (init := ({} : Enc)) fun e (q, a) => (e.u8 q.kind.tag |>.questionKey ids q).digest a).buf
    let table := enc t.questions
    let q := t.questions[i]!.1
    let keyLen := (({} : Enc).u8 q.kind.tag |>.questionKey ids q).buf.size
    let fieldAt := (enc (t.questions.extract 0 i)).size + keyLen - 1
    if table.get! fieldAt != q.field.tag then
      return (← unknown s!"byte {fieldAt} of the question table is {table.get! fieldAt}, not field {q.field.label}'s tag")
    let tables := occurrences bytes table
    let digests := occurrences bytes (sha256 table)
    if tables.size != 1 || digests.size != 1 then
      return (← unknown s!"the question table occurs {tables.size} times and its SHA-256 {digests.size} times in {inp}")
    let table' := table.set! fieldAt tag.toUInt8
    let planted := overwrite (overwrite bytes table' tables[0]!) (sha256 table') digests[0]!
    IO.FS.writeBinFile out planted
    IO.println s!"planted field tag {tag} in question {i} ({q.render}) at byte {tables[0]! + fieldAt} of {out}"
    match Trace.decode? planted with
    | .ok _ => IO.println "the planted trace decodes"
    | .error e => IO.println s!"the planted trace does not decode: {e}"
    return 0
  | _ => do
    IO.eprintln "usage: lean --run qtraceplant.lean IN OUT NAME TAG"
    return 2
