module

import Lean
import Lake.CLI.Resident.Key

/-!
LINUX-2856, `residentLife`'s `hashIdentity`: the guard of the resident process's SHA-256 of its Lake
build's files. `Lake.Resident.LakeBuildFile.sha256? : LakeBuildFile → IO Unit → BaseIO (Option String)`
gives a file's digest only where the file's identity just before the open and just after the last
piece is the one recorded for the process, so that no digest of a replaced file is published beside
the original identity; its action runs before each read of a piece of 64 KiB.

`lean --run Guard.lean <file> <digest>`, in `lake env`, with `<digest>` the `sha256sum` of `<file>`,
calls it with the file's recorded identity, after the file is replaced by a copy of its bytes before
the call, and with the file replaced between two pieces. It runs in no resident process, so no exit
of one decides its result. The guard and `fileId?` are looked up by name in an environment that imports
Lake's modules again with their code: this file's own imports carry no code of Lake's functions that
`lean --run` can call, and the lookup lets this script run before the guard exists. It prints one
`FAIL:` line for each failed check and exits 1 where there is one.
-/

public section

open Lean System Lake.Resident

namespace ResidentGuard

private abbrev Guard := LakeBuildFile → IO Unit → BaseIO (Option String)
private abbrev Identity := FilePath → BaseIO (Option FileId)

private def guardName : Name := `Lake.Resident.LakeBuildFile.sha256?
private def identityName : Name := `Lake.Resident.fileId?

private unsafe def evalUnsafe (env : Environment) : IO Guard :=
  IO.ofExcept <| env.evalConst Guard {} guardName (checkMeta := false)

@[implemented_by evalUnsafe]
private opaque evalGuard (env : Environment) : IO Guard

private unsafe def evalIdentityUnsafe (env : Environment) : IO Identity :=
  IO.ofExcept <| env.evalConst Identity {} identityName (checkMeta := false)

@[implemented_by evalIdentityUnsafe]
private opaque evalIdentity (env : Environment) : IO Identity

private def check (fails : IO.Ref Nat) (ok : Bool) (message : String) : IO Unit := do
  unless ok do
    IO.println s!"FAIL: guard: {message}"
    fails.modify (· + 1)

/-- Replaces `path` by a new file of the same bytes: the content is the same, the identity another. -/
private def replaceFile (path : FilePath) : IO Unit := do
  let tmp : FilePath := path.toString ++ ".new"
  IO.FS.writeBinFile tmp (← IO.FS.readBinFile path)
  IO.FS.rename tmp path

/-- The file at `path` with its identity now, as a process records each file of its Lake build. -/
private def recorded (identity : Identity) (path : FilePath) : IO LakeBuildFile := do
  let some id ← identity path | throw <| IO.userError s!"no file {path}"
  return {path := path.toString, id}

end ResidentGuard

open ResidentGuard in
def main (args : List String) : IO UInt32 := do
  let [file, digest] := args | throw <| IO.userError "usage: lean --run Guard.lean <file> <digest>"
  let path : FilePath := file
  let env ← importModules #[{ module := `Lake.CLI.Resident.Server }] {}
  unless env.contains guardName do
    IO.println s!"FAIL: guard: {guardName} is missing"
    return 1
  let guard ← evalGuard env
  let recorded := recorded (← evalIdentity env)
  let fails ← IO.mkRef 0
  let reads ← IO.mkRef 0
  let count : IO Unit := reads.modify (· + 1)
  -- The recorded identity: the digest, with one action before each piece and one before the last read
  let f ← recorded path
  let pieces := (f.id.size.toNat + 65535) / 65536 + 1
  let got ← guard f count
  check fails (got == some digest) s!"{path} with its recorded identity gives {got}, not {digest}"
  let n ← reads.get
  check fails (n == pieces) s!"{n} actions for {path} of {f.id.size} bytes, not {pieces}"
  -- Replaced before the open: no digest, and no read
  replaceFile path
  reads.set 0
  let got ← guard f count
  check fails (got == none) s!"{path}, replaced before the hash, gives {got} beside its recorded identity"
  let n ← reads.get
  check fails (n == 0) s!"{path}, replaced before the hash, was read: {n} actions"
  -- Replaced between two pieces: the bytes read are those of the recorded file, but the path names another
  let f ← recorded path
  reads.set 0
  let replaceAtSecond : IO Unit := do
    reads.modify (· + 1)
    if (← reads.get) == 2 then replaceFile path
  let got ← guard f replaceAtSecond
  check fails (got == none) s!"{path}, replaced during the hash, gives {got} beside its recorded identity"
  -- The replacing file with its own identity: the same bytes, the same digest
  let got ← guard (← recorded path) (pure ())
  check fails (got == some digest) s!"{path}, replaced, with its own identity gives {got}, not {digest}"
  let n ← fails.get
  IO.println s!"residentLife guard: {n} failures"
  return if n == 0 then 0 else 1

end
