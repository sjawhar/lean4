/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Init

public section

/-!
What runs a compile from outside the toolchain (`doc/dev/usage-trace.md`, C3, `src/runtime/runtime_digest.cpp`):
`runtimeDigest?`, the SHA-256 of the exact bytes of every file mapped into the `lean` process at startup outside the
toolchain directory (the dynamic loader, the host's shared libraries, mapped data), and the objects mapped after
startup, each bound by its bytes as a read-record observation (`loadedObjects`). Every `lean` measures at startup,
before any plugin loads; another program that links Lean measures nothing.
-/

namespace Lean.ModuleUsage

/-- The runtime digest measured at startup (32 bytes), or the first mapping that matched no file at its path (or why
none was measured). -/
@[extern "lean_runtime_digest_get"]
opaque runtimeDigestOrUnmatched : IO (Except String ByteArray)

/-- The runtime digest measured at startup (32 bytes); `none` when a mapping could not be matched to its file, which
makes the compile uncacheable (`uncacheable:runtime`). -/
def runtimeDigest? : IO (Option ByteArray) :=
  return (← runtimeDigestOrUnmatched).toOption

/-- The exit code of `lean --require-runtime=HEX` when the runtime digest it measured at startup is not `HEX`, or when
it measured none: the build service's worker reports that exit as an infrastructure error, never as the action's
result, so no result of a compile on another runtime is cached, stored or returned (Task 4.21 of LINUX-2693's plan,
the runtime admission contract). -/
def runtimeMismatchExitCode : UInt32 := 78

/--
The end-of-compile sweep: binds every object mapped since the last load (one the C library loads lazily, such as
`libgcc_s` for a backtrace) as a load binds it, and returns whether every object mapped after startup matched its file
and every file the startup digest hashed still has its stamp (device, inode, size, modification and status-change
times).
-/
@[extern "lean_runtime_sweep"]
opaque runtimeSweepOk : IO Bool

/-- The read-record rows of the objects mapped after startup (`#[path, "dlopen", "c", state, dev, ino, "0",
"<count>:<fnv>"]`, or `#[path, "mapping", "c", "unmatched", "", "", "0", ""]` for one that matched no file) and of the
loader's searches that found them (`#[path, "dlsearch", "c", state, dev, ino, "0", read]` for each place it looked at,
or `#[name, "dlsearch", "c", "unbound", "", "", "0", ""]` for a search that cannot be bound; `Lean.ReadRecord`), after
binding any mapped since the last load. -/
@[extern "lean_runtime_loaded_objects"]
opaque loadedObjects : IO (Array (Array String))

/-- How long the startup measurement took, in nanoseconds. -/
@[extern "lean_runtime_digest_nanos"]
opaque runtimeDigestNanos : IO Nat

end Lean.ModuleUsage
