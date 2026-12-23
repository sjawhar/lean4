import Lake
open System Lake DSL

/-!
`residentWatch`'s carry cases: the plain package's libraries `W` and `Warn` under a Lean lakefile,
with the target `scribble`, whose function writes a file into `W`'s output directory, a write of a
build that records no link there.
-/

package watch

@[default_target]
lean_lib W where
  globs := #[.andSubmodules `W]

@[default_target]
lean_lib Warn

target scribble pkg : Unit := Job.async do
  IO.FS.writeFile (pkg.buildDir / "lib" / "lean" / "W" / "scribble.txt") "scribble\n"
