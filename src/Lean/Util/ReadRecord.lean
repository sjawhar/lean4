/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module
prelude
public import Lean.Data.Json.FromToJson
import Init.System.IO
import Lean.Util.Path

public section

/-!
The read record of a compile (`lean --reads=file`), format version 5: every observation that the compile made of the
file system through the runtime's primitives, as a dependency file records a compile's inputs (a C compiler's `-MD`).
Lake decides from it whether the compile gets a key (`Lake.ModuleReads`): an observation the key determines is keyed,
one of an object the compile itself allocated is scratch, and any other leaves the module with no key.

Each entry is one distinct (spelling, operation, device, inode), with the phases that made it merged: the path as the
primitive got it, made absolute against the working directory; the operation: `open` (`IO.FS.Handle.mk` for reading),
`exists` (`System.FilePath.pathExists`, `isDir`), `metadata`, `lstat` (`symlinkMetadata`), `realpath`, `samefile`
(`isSameFile`, one entry per path), `readdir`, `exec` (the program `IO.Process.spawn` runs; each `PATH` candidate it
rejected is a failed `exists`), `mmap` (`CompactedRegion.read`, which reads `.olean` files), `digest`
(`Lean.ModuleUsage.fileDigest`, `fileDigestStamped`, `readFileStamped`), `stamp` (`fileStamp`, `fileMode`), `statfs`
(`stampsFine`), `dlopen` (`Lean.loadDynlib`, `loadPlugin`), `create` (an allocation at a fixed name: a write-mode
open, `IO.FS.createDir`) or `mktemp` (an allocation at a random name: `IO.FS.createTempFile`, `createTempDir`); the
phases: the header's import (`h`, `whileHeader`), compile-time code (`c`), or both; the object's state as the operation
found it (`absent`, or its kind, size and modification time; for `readdir`, `list:` and the names it returned, sorted,
joined by `/`); the device and inode of the object it reached, from the descriptor where it opened one, empty if it
failed; whether the operation allocated the object (`1`, for `create` and `mktemp` only: the name was absent and the
allocation succeeded); and, for an `open` or a `digest`, the bytes that reads through its handle handed back, from the
start of the file, as `<count>:<FNV-1a 64, 16 hex digits>` (`digest`), `varied` if two handles of the same object read
different bytes or one wrote, rewound or truncated, and empty otherwise.

Not recorded: a raw system call (e.g., in a precompiled extern), which is code written to evade the record, what a
program the compile runs does, past the program's own file, and, during the header's import only, Lean's search for a
module on the search path (`Lean.SearchPath.withoutReadRecord`).
-/

namespace Lean.ReadRecord

/-- The format version of a read record file; Lake reads a record of any other version, or none, as unknown. -/
def version : Nat := 5

/-- Starts the read record of this process; before it, the runtime records nothing. -/
@[extern "lean_io_start_read_record"]
opaque start : IO Unit

/--
Each observation so far, sorted, as `#[spelling, op, phases, state, dev, ino, created, read]` (see the module doc);
recording goes on.
-/
@[extern "lean_io_take_read_record"]
opaque take : IO (Array (Array String))

/-- FNV-1a 64 over the first `n` bytes of `bytes`: the hash in an entry's `read` (`<count>:<hash, 16 hex digits>`). -/
@[extern "lean_read_record_digest"]
opaque digest (bytes : @& ByteArray) (n : USize) : UInt64

@[extern "lean_io_read_record_header_begin"] private opaque beginHeader : IO Unit
@[extern "lean_io_read_record_header_end"] private opaque endHeader : IO Unit

/--
Runs `act`, the header's import of the module's imports, with the observations on this thread tagged as the header's
(`h`): Lake keys the header's load of a handed import by the import's key in both modes, and a compile-time read of it
(`c`) only with the usage cutoff off, when the key holds the import's bytes.
-/
def whileHeader (act : IO α) : IO α := do
  beginHeader
  try act finally endHeader

/--
Writes the read record so far to `file`: `{"version": version, "cwd": …, "sysroot": …, "libDir": …, "reads":
[[spelling, op, phases, state, dev, ino, created, read], …]}`, with the working directory (on the build service, the
action's input root) and the toolchain directory and library directory this `lean` runs from (`getBuildDir`,
`getLibDir`). The observations are taken first, so that the writer's own lookups (`getBuildDir` takes the real path
of `lean`'s directory) are not among them.
-/
def write (file : System.FilePath) : IO Unit := do
  let reads ← take
  let sysroot ← getBuildDir
  let libDir ← getLibDir sysroot
  let cwd ← IO.currentDir
  IO.FS.writeFile file <| Json.compress <| Json.mkObj [("version", toJson version), ("cwd", toJson cwd.toString),
    ("sysroot", toJson sysroot.toString), ("libDir", toJson libDir.toString), ("reads", toJson reads)]

end Lean.ReadRecord
