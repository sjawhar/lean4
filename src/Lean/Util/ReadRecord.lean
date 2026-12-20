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
The read record of a compile (`lean --reads=file`): the paths that code running in the compile read through the
runtime's file system functions, and the programs it ran. It is the compile's dependency file, as a C compiler's
(`-MD`) is: Lake hashes the paths it records into the module's key, so that a file that compile-time code reads (e.g.,
with `include_str` or `IO.FS.readFile`), or a program it runs, is part of it (`Lake.ModuleReads`).

The runtime records each path that `IO.FS.Handle.mk` opens for reading, that `System.FilePath.readDir` lists, that
`System.FilePath.metadata`, `symlinkMetadata`, `isSameFile`, `IO.FS.realPath` and `CompactedRegion.read` (which reads
`.olean` files) look up, and the program that `IO.Process.spawn` runs (found through `PATH` as the spawn finds it),
made absolute against the working directory when it is read, each with the file's state just before its first read
(`absent`, or its kind, size and modification time): Lake compares it with the file's state after the compile, to tell
whether the file changed while the compile ran. Not recorded: a raw system call (e.g., in a precompiled extern), which
is code written to evade the record, and the reads of a program the compile runs, past the program's own file.
-/

namespace Lean.ReadRecord

/-- The format version of a read record file; Lake reads a record of any other version, or none, as unknown. -/
def version : Nat := 2

/-- Starts the read record of this process; before it, the runtime records nothing. -/
@[extern "lean_io_start_read_record"]
opaque start : IO Unit

/-- Each path read so far, with the file's state at its first read, sorted by path; recording goes on. -/
@[extern "lean_io_take_read_record"]
opaque take : IO (Array (String × String))

/--
Writes the read record so far to `file`: `{"version": version, "sysroot": …, "libDir": …, "reads": [[path, state], …]}`,
with the toolchain directory and library directory this `lean` runs from (`getBuildDir`, `getLibDir`), which Lake
leaves out of the record as it leaves out its own view of the toolchain: the two differ when the toolchain is a
directory of links, since `IO.appDir` resolves them.
-/
def write (file : System.FilePath) : IO Unit := do
  let sysroot ← getBuildDir
  let libDir ← getLibDir sysroot
  let reads := (← take).map fun (p, s) => #[p, s]
  IO.FS.writeFile file <| Json.compress <| Json.mkObj [("version", toJson version),
    ("sysroot", toJson sysroot.toString), ("libDir", toJson libDir.toString), ("reads", toJson reads)]

end Lean.ReadRecord
