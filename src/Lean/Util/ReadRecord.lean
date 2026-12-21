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
tell whether the file changed while the compile ran, and with the phases that read it: the header's import (`h`,
`whileHeader`), compile-time code (`c`), or both, followed by `l` when a read listed it as a directory (`readDir`), not
only looked it up. Not recorded: a raw system call (e.g., in a precompiled extern),
which is code written to evade the record, the reads of a program the compile runs, past the program's own file, and
Lean's search for a module's package on the search path (`Lean.SearchPath.withoutReadRecord`).
-/

namespace Lean.ReadRecord

/-- The format version of a read record file; Lake reads a record of any other version, or none, as unknown. Version 4
added the working directory (`cwd`) and the phase letter `l` of a directory listing. -/
def version : Nat := 4

/-- Starts the read record of this process; before it, the runtime records nothing. -/
@[extern "lean_io_start_read_record"]
opaque start : IO Unit

/--
Each path read so far, with the file's state at its first read and the phases that read it (`h`, `c` or `hc`), followed
by `l` when a read listed it as a directory (`System.FilePath.readDir`), sorted by path; recording goes on.
-/
@[extern "lean_io_take_read_record"]
opaque take : IO (Array (String × String × String))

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
Writes the read record so far to `file`: `{"version": version, "cwd": …, "sysroot": …, "libDir": …,
"reads": [[path, state, phases], …]}`, with the working directory, against which each recorded path was made absolute
(on the build service, the action's input root, so that Lake can tell the files of the input root from the others),
and the toolchain directory and library directory this `lean` runs from (`getBuildDir`, `getLibDir`), which Lake
compares, by their real paths, with the real path of each recorded file, to leave the toolchain's files out: the
toolchain is keyed as a whole, by its identity.
-/
def write (file : System.FilePath) : IO Unit := do
  let sysroot ← getBuildDir
  let libDir ← getLibDir sysroot
  let cwd ← IO.currentDir
  let reads := (← take).map fun (p, s, k) => #[p, s, k]
  IO.FS.writeFile file <| Json.compress <| Json.mkObj [("version", toJson version), ("cwd", toJson cwd.toString),
    ("sysroot", toJson sysroot.toString), ("libDir", toJson libDir.toString), ("reads", toJson reads)]

end Lean.ReadRecord
