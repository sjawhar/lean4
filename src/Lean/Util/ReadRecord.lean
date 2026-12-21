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
The read record of a compile (`lean --reads=file`): the paths that the compile read through the runtime's file system
functions, and the programs it ran. It is the compile's dependency file, as a C compiler's (`-MD`) is: Lake hashes the
paths it records into the module's key, so that a file that compile-time code reads (e.g., with `include_str` or
`IO.FS.readFile`), a program it runs, or an import artifact that the header resolves outside the inputs Lake hands the
compile (e.g., a prebuilt `.olean` on the search path) is part of it (`Lake.ModuleReads`).

The runtime records each path that `IO.FS.Handle.mk` opens for reading, that `System.FilePath.readDir` lists, that
`System.FilePath.metadata`, `symlinkMetadata`, `isSameFile`, `IO.FS.realPath` and `CompactedRegion.read` (which reads
`.olean` files) look up, and the program that `IO.Process.spawn` runs (found through `PATH` as the spawn finds it),
made absolute against the working directory when it is read, each with the file's state just before its first read
(`absent`, or its kind, size and modification time), which Lake compares with the file's state after the compile, to
tell whether the file changed while the compile ran, with the phases that read it: the header's import (`h`,
`whileHeader`), compile-time code (`c`), or both, and with where the read went when it happened: the real path it
reached and the real location of each link it traversed (no real path if it did not resolve; `varied` if a later read
of the same path, or the open of the file it named, went elsewhere). Lake leaves a read out of a module's key only by where
it went when it happened. Not recorded: a raw system call (e.g., in a precompiled extern),
which is code written to evade the record, the reads of a program the compile runs, past the program's own file, and
Lean's search for a module's package on the search path (`Lean.SearchPath.withoutReadRecord`).
-/

namespace Lean.ReadRecord

/-- The format version of a read record file; Lake reads a record of any other version, or none, as unknown. Version 4
added where each read went when it happened. -/
def version : Nat := 4

/-- Starts the read record of this process; before it, the runtime records nothing. -/
@[extern "lean_io_start_read_record"]
opaque start : IO Unit

/--
Each path read so far, sorted by path, as `#[path, state, phases, real, link, …]`: the file's state at its first read,
the phases that read it (`h`, `c` or `hc`), the real path the read reached (empty if it did not resolve; `varied` if a
later read of the path, or the open of the file it named, went elsewhere), and the real location of each link it
traversed; recording goes on.
-/
@[extern "lean_io_take_read_record"]
opaque take : IO (Array (Array String))

@[extern "lean_io_read_record_header_begin"] private opaque beginHeader : IO Unit
@[extern "lean_io_read_record_header_end"] private opaque endHeader : IO Unit

/--
Runs `act`, the header's import of the module's imports, with the reads on this thread tagged as the header's (`h`):
Lake keys the import artifacts the header resolves outside the inputs it hands the compile, and leaves the header's
load of the handed ones out, while it keeps a compile-time read of them (`c`) with the usage cutoff on.
-/
def whileHeader (act : IO α) : IO α := do
  beginHeader
  try act finally endHeader

/--
Writes the read record so far to `file`: `{"version": version, "sysroot": …, "libDir": …,
"reads": [[path, state, phases, real, link, …], …]}`, with the toolchain directory and library directory this `lean` runs from
(`getBuildDir`, `getLibDir`), which Lake takes for left-out roots, as spelled and by their real paths: a read that
went under them, through links all under left-out roots, is left out, since the toolchain is keyed as a whole, by its
identity.
-/
def write (file : System.FilePath) : IO Unit := do
  let sysroot ← getBuildDir
  let libDir ← getLibDir sysroot
  let reads ← take
  IO.FS.writeFile file <| Json.compress <| Json.mkObj [("version", toJson version),
    ("sysroot", toJson sysroot.toString), ("libDir", toJson libDir.toString), ("reads", toJson reads)]

end Lean.ReadRecord
