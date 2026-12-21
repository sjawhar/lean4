module
import Lake

/-! # The fixture of `lake usage-setup`'s test

`Meta`'s shared library depends on `P1`'s and `P2`'s, in the order `Meta`'s modules reach them; `Main.X` loads it.
`Shadow`, declared after `Main`, takes `Main.S` from it. `Gen` needs `genG`, which writes its module `Gen.G` into
`Gen`'s source directory, as machcsl's `LakeGen` is written.
-/
open Lake DSL

package test

lean_lib P1 where
  precompileModules := true

lean_lib P2 where
  precompileModules := true

-- (its root is not `Meta`, which has no module, so its shared library loads as a library, not as a plugin)
lean_lib Meta where
  roots := #[`Meta.A]
  globs := #[.submodules `Meta]
  precompileModules := true

lean_lib Main where
  globs := #[.submodules `Main]
  leanOptions := #[⟨`weak.lib, "Main"⟩]
  allowImportAll := true

lean_lib Shadow where
  globs := #[.one `Main.S]

target genG pkg : Unit := Job.async do
  IO.FS.createDirAll (pkg.dir / ".lake" / "gen" / "Gen")
  IO.FS.writeFile (pkg.dir / ".lake" / "gen" / "Gen" / "G.lean") "import Main.X\ndef g := x\n"

lean_lib Gen where
  srcDir := ".lake/gen"
  roots := #[`Gen.G]
  needs := #[`@/genG]
