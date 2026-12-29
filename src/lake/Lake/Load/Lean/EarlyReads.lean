/-
Copyright (c) 2026 Lean FRO. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Authors: Sami Jawhar
-/
module

prelude
public import Lean.Setup
import Lean.Data.NameMap.Basic
import Lean.Elab.ParseImportsFast
import Lean.Environment
import Lean.Util.Path

/-! # Early Configuration Reads

The importer maps each module file and faults its pages in one after another. From a slow disk,
that is most of the time of a cold `lake` start. `readImportsEarly` first reads the files in
large blocks, several at once, so that the importer finds them in memory.

The reads are only a hint. They return no result and store none, and they skip whatever they cannot
find or read. The importer then runs as it would without them.
-/

open System Lean

namespace Lake

/-- The artifacts whose first block was read, and how many of them came from a device. -/
structure EarlyReads where
  total : Nat := 0
  slow : Nat := 0
  stop : Bool := false

namespace EarlyReads

def stopped (reads : IO.Ref EarlyReads) : BaseIO Bool := do
  if ← IO.checkCanceled then
    reads.modify ({· with stop := true})
  return (← reads.get).stop

/--
Between the two states with room on both sides: opening a cached file and copying its first block
takes some 10 µs, and network disks answer in 600 µs or more.
-/
def slowNanos : Nat := 200000

/--
Opens a regular file, or a link to one, and never waits. Anything else is `none`: a FIFO or a device
can stall a reader forever, and the importer may never open the path. Always `none` on Windows.
-/
@[extern "lake_open_regular"]
opaque openRegular? (path : @& FilePath) : BaseIO (Option IO.FS.Handle)

/--
Reads the artifact unless its first block came from memory: rereading cached files would only slow
down a warm start. Once most of the first artifacts did, no later one is worth a look. A wrong
guess costs time alone, because the importer reads what it needs.
-/
def readArtifact (reads : IO.Ref EarlyReads) (path : FilePath) : IO Unit := do
  let start ← IO.monoNanosNow
  let some handle ← openRegular? path | return
  let mut bytes ← handle.read 65536
  let slow := (← IO.monoNanosNow) - start ≥ slowNanos
  reads.modify fun r =>
    let total := r.total + 1
    let slow := if slow then r.slow + 1 else r.slow
    {total, slow, stop := r.stop || (total == 48 && slow * 4 < total)}
  unless slow do return
  while !bytes.isEmpty && !(← stopped reads) do
    bytes ← handle.read 65536

/-- The imports that the module's source names. A header past the first MiB is not found. -/
def readHeader (sourcePath : Lean.SearchPath) (mod : Name) : IO (Array Import) := do
  let path ← findLean sourcePath mod
  let some handle ← openRegular? path | return #[]
  let bytes ← handle.read 1048576
  let some input := String.fromUTF8? bytes | return #[]
  return (← parseImports' input path.toString).imports

/-- Reads the modules' files, and returns the modules they import that are not `known`. -/
def readModules (reads : IO.Ref EarlyReads) (sourcePath oleanPath : Lean.SearchPath)
    (known : NameSet) (mods : Array Name) : BaseIO (Array Name) := do
  let mut known := known
  let mut next := #[]
  for mod in mods do
    if ← stopped reads then break
    if let .ok imports ← (readHeader sourcePath mod).toBaseIO then
      for imp in imports do
        unless known.contains imp.module do
          known := known.insert imp.module
          next := next.push imp.module
    -- `findOLean` would store what it finds for the importer.
    if let .ok (some olean) ← (oleanPath.findWithExt "olean" mod).toBaseIO then
      for path in #[olean, OLeanLevel.server.adjustFileName olean,
          OLeanLevel.private.adjustFileName olean,
          olean.withExtension "ir.sig", olean.withExtension "ir"] do
        if ← stopped reads then break
        discard <| (readArtifact reads path).toBaseIO
  return next

end EarlyReads

open EarlyReads in
/-- Reads the files of the imported modules and of all modules they need, at most eight at once. -/
public def readImportsEarly (imports : Array Import) : BaseIO Unit := do
  let .ok sourcePath ← getSrcSearchPath.toBaseIO | return
  let oleanPath ← searchPathRef.get
  let reads ← IO.mkRef {}
  let mut known : NameSet := {}
  let mut frontier := #[]
  for imp in imports do
    unless known.contains imp.module do
      known := known.insert imp.module
      frontier := frontier.push imp.module
  while !frontier.isEmpty && !(← stopped reads) do
    let workers := min 8 frontier.size
    let mut tasks := #[]
    for worker in [0:workers] do
      let mods := frontier.extract (frontier.size * worker / workers)
        (frontier.size * (worker + 1) / workers)
      tasks := tasks.push (← BaseIO.asTask (prio := .dedicated)
        (readModules reads sourcePath oleanPath known mods))
    let mut next := #[]
    for task in tasks do
      -- A blocking `IO.wait` would hide the caller's cancellation from the readers.
      while !(← IO.hasFinished task) do
        discard <| stopped reads
        IO.sleep 1
      for name in ← IO.wait task do
        unless known.contains name do
          known := known.insert name
          next := next.push name
    frontier := next

end Lake
