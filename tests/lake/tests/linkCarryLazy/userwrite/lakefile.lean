import Lake
open System Lake DSL

/-!
`linkCarryLazy`'s `lazyUserWrite`: the `tree` package under a Lean lakefile whose library `W` needs the target
`userWrite`. Where the tree's root holds the file `user-write`, the target's function writes a file into `W`'s output
directory with plain IO, so that its build writes there before Lake's first act. Its job keeps the nil trace, so that
`W`'s modules have the same traces whether or not the file is there.
-/

package lazy

@[default_target]
lean_lib W where
  globs := #[.andSubmodules `W]
  needs := #[`@/userWrite]

target userWrite pkg : Unit := Job.async do
  if (← (pkg.dir / "user-write").pathExists) then
    IO.FS.writeFile (pkg.buildDir / "lib" / "lean" / "W" / "user.txt") "user\n"
