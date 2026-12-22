/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lean.Data.Json
public import Std.Internal.UV.TCP
import Std.Internal.UV.Timer
import Init.While

/-! # The protocol between a `lake` client and the resident Lake process

One TCP connection on `127.0.0.1` for each request. Each frame is a 4-byte big-endian length, which
counts the type byte and the payload, then a 1-byte type and its payload. The client sends `hello`
(`format`, `cookie`, `requestKind`, `workspace`, and for a build `keyHash` and the key's parts) and
the process answers `welcome` (its `pid` and `state`) or `mismatch` (the `part` that differs).

With `requestKind` `build` (also where it is missing), the client sends `build` (`args`, `cwd`, `env`,
`stdoutTty`, `stderrTty`, `clientPid`); the process sends `out` frames (the stream, 1 or 2, then the
raw bytes) and one `exit` frame (`exit`, `reloaded`, `configImports`, `missedHandover`, `peakKiB`, and
the watch's `watch`, `reusedModules`, `checkedModules`, `targetModules` and `refetchedKeys`). With
`requestKind` `status`, the client sends `status` (`{}`, or `place`: paths to place) and the process
answers `status` (`jobResults`, `storeEntries`, `builds`, `buildCap`, `memoryReads`, `memoryReadAtMs`,
`memoryReadMs`, `watch`, `named`, `namedPaths`, and with `place` one line for each path). The payloads
but `out`'s are JSON.
-/

open Lean Std.Internal.UV

namespace Lake.Resident

namespace Frame
public def hello : UInt8 := 1
public def welcome : UInt8 := 2
public def mismatch : UInt8 := 3
public def build : UInt8 := 4
public def out : UInt8 := 5
public def exit : UInt8 := 6
public def status : UInt8 := 7
end Frame

/-- The longest frame either side reads. -/
public def maxFrame : Nat := 256 * 1024 * 1024

/-- The frame of type `type` with `payload`. -/
public def encodeFrame (type : UInt8) (payload : ByteArray) : ByteArray :=
  let n := (payload.size + 1).toUInt32
  ⟨#[(n >>> 24).toUInt8, (n >>> 16).toUInt8, (n >>> 8).toUInt8, n.toUInt8, type]⟩ ++ payload

/-- The `out` frame of `bytes` on the stream `stream` (1: standard output, 2: standard error). -/
public def outFrame (stream : UInt8) (bytes : ByteArray) : ByteArray :=
  encodeFrame Frame.out (⟨#[stream]⟩ ++ bytes)

/-- The frame of type `type` with the JSON payload `json`. -/
public def jsonFrame (type : UInt8) (json : Json) : ByteArray :=
  encodeFrame type json.compress.toUTF8

/-- The JSON of a payload, or `none` where it is not JSON. -/
public def parsePayload? (payload : ByteArray) : Option Json := do
  let text ← String.fromUTF8? payload
  (Json.parse text).toOption

/-- Waits for `task` at most `ms` milliseconds; `none` where it has not finished by then. -/
public def waitWithin (task : Task α) (ms : Nat) : IO (Option α) := do
  let timer ← Timer.mk ms.toUInt64 false
  let tick ← timer.next
  let r ← IO.waitAny [task.map (sync := true) some, tick.result?.map (sync := true) fun _ => none]
  timer.stop
  return r

/-- A connection, with the bytes it has received and the offset of the first one not read yet. -/
public structure Conn where
  socket : TCP.Socket
  pending : IO.Ref (ByteArray × Nat)

public def Conn.new (socket : TCP.Socket) : BaseIO Conn :=
  return {socket, pending := ← IO.mkRef (.empty, 0)}

/-- Connects to `127.0.0.1:port`, waiting at most `ms` milliseconds. -/
public def Conn.connect (port : Nat) (ms : Nat) : IO Conn := do
  let socket ← TCP.Socket.new
  let addr : Std.Net.SocketAddress := .v4 {addr := .ofParts 127 0 0 1, port := port.toUInt16}
  let p ← socket.connect addr
  match ← waitWithin p.result? ms with
  | some (some (.ok ())) => Conn.new socket
  | some (some (.error e)) => throw e
  | _ => throw <| IO.userError s!"no connection to port {port} within {ms} ms"

/-- Sends `bytes` and waits until they are sent. -/
public def Conn.send (c : Conn) (bytes : ByteArray) : IO Unit := do
  let p ← c.socket.send #[bytes]
  match ← IO.wait p.result? with
  | some (.ok ()) => pure ()
  | some (.error e) => throw e
  | none => throw <| IO.userError "the send was dropped"

/-- Receives more bytes, waiting at most `ms?` milliseconds; `false` at the end of the connection or
after the wait. -/
def Conn.receive (c : Conn) (ms? : Option Nat) : IO Bool := do
  let p ← c.socket.recv? 65536
  let r? ← match ms? with
    | some ms => waitWithin p.result? ms
    | none => some <$> IO.wait p.result?
  let some r := r?
    | c.socket.cancelRecv
      return false
  match r with
  | some (.ok (some bytes)) =>
    -- Read bytes are dropped only when more arrive: a read copies only the bytes it returns
    c.pending.modify fun (buf, off) =>
      if off == 0 then (buf ++ bytes, 0) else (buf.extract off buf.size ++ bytes, 0)
    return true
  | some (.error e) => throw e
  | _ => return false

/-- Reads `n` bytes; `none` where the connection ends first or `deadline?` (monotonic ms) passes. -/
def Conn.readExact (c : Conn) (n : Nat) (deadline? : Option Nat) : IO (Option ByteArray) := do
  repeat
    let (buf, off) ← c.pending.get
    if buf.size - off ≥ n then
      c.pending.set (buf, off + n)
      return some (buf.extract off (off + n))
    let now ← IO.monoMsNow
    if deadline?.any (now ≥ ·) then return none
    unless ← c.receive (deadline?.map (· - now)) do return none
  return none

/--
Reads a frame of at most `maxLen` bytes: its type and payload. `none` where the connection ends, a
frame is longer, or `ms?` milliseconds pass first.
-/
public def Conn.readFrame? (c : Conn) (ms? : Option Nat := none) (maxLen := maxFrame) :
    IO (Option (UInt8 × ByteArray)) := do
  let now ← IO.monoMsNow
  let deadline? := ms?.map (now + ·)
  let some header ← c.readExact 5 deadline? | return none
  let n := (header[0]!.toNat <<< 24) + (header[1]!.toNat <<< 16) + (header[2]!.toNat <<< 8) + header[3]!.toNat
  if n < 1 || n > maxLen then return none
  let some payload ← c.readExact (n - 1) deadline? | return none
  return some (header[4]!, payload)

/-- Whether `a` and `b` are equal, in a time that depends on their lengths alone. -/
public def sameSecret (a b : String) : Bool :=
  let x := a.toUTF8
  let y := b.toUTF8
  x.size == y.size && (List.range x.size).foldl (init := (0 : UInt8)) (fun acc i => acc ||| (x[i]! ^^^ y[i]!)) == 0

end Lake.Resident
