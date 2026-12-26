import Lake
open Lake DSL

package test

/-
A process that Lake spawns during a build (here through `captureProc`, which every Lake process run
goes through, as a compile does) lists the files its own descriptors refer to, after its `exec` has
closed every close-on-exec descriptor. The glob's own directory descriptor is closed before
`readlink` reads it, so a failed `readlink` is skipped.
-/
target fds pkg : Unit := Job.async do
  let out ← captureProc {
    cmd := "sh", args := #["-c", "for f in /proc/$$/fd/*; do readlink \"$f\" || true; done"]
  }
  IO.FS.writeFile (pkg.dir / "fds.txt") (out ++ "\n")
