import Lean

/-! LINUX-2676 W-0: Verify exact byte ranges through Lean-generated native string calls. -/

@[extern "lean_source_watch_start"]
private opaque startWatch (source path : @& String) : IO Unit

@[extern "lean_source_watch_stop"]
private opaque stopWatch : IO (ByteArray × UInt32)

private def offsets (bytes : ByteArray) : List Nat :=
  (List.range (8 * bytes.size)).filter fun i =>
    (bytes[i / 8]! &&& ((1 : UInt8) <<< UInt8.ofNat (i % 8))) != 0

@[noinline] private def sample [Inhabited α] [BEq α] (source name : String)
    (read : Unit → α) (value : α) (want : List Nat) : IO Unit := do
  let result ← IO.mkRef (default : α)
  startWatch source ""
  result.set (read ())
  let (bitmap, flags) ← stopWatch
  let got := offsets bitmap
  unless got == want && flags == 0 && (← result.get) == value do
    throw <| IO.userError s!"W-0 native {name}: bytes {got}, expected {want}, flags {flags}"
  IO.println s!"{name}: {got}"

set_option linter.deprecated false in
unsafe def main : IO Unit := do
  let input ← IO.mkRef "xé😀z"
  let source ← input.get
  let other := String.ofList source.toList
  if ptrEq source other then throw <| IO.userError "W-0 native: storage is shared"
  let pos : String.Pos.Raw := ⟨1⟩
  if hend : pos.atEnd source then
    throw <| IO.userError "W-0 native: byte 1 is out of bounds"
  else
    sample source "String.get" (fun _ => source.get pos) 'é' [1, 2]
    sample source "String.get'" (fun _ => source.get' pos hend) 'é' [1, 2]
    sample source "String.next" (fun _ => (source.next pos).byteIdx) 3 [1]
    sample source "String.next'" (fun _ => (source.next' pos hend).byteIdx) 3 [1]
  if h : pos < source.rawEndPos then
    sample source "String.getUTF8Byte" (fun _ => source.getUTF8Byte pos h) 0xc3 [1]
  else throw <| IO.userError "W-0 native: invalid getUTF8Byte fixture"
  if h : (2 : USize).toNat < source.utf8ByteSize then
    sample source "String.Internal.ugetUTF8Byte" (fun _ => String.Internal.ugetUTF8Byte source 2 h) 0xa9 [2]
  else throw <| IO.userError "W-0 native: invalid ugetUTF8Byte fixture"
  sample source "other String.get" (fun _ => other.get pos) 'é' []
