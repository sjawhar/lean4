import Lake
open Lake DSL

package test

require dep from "dep"

lean_lib A where
  globs := #[.andSubmodules `A]
  leanOptions := #[⟨`weak.lib, "A"⟩]

-- declared later, so it owns `A.Shadow`, which `A`'s glob also matches
lean_lib B where
  globs := #[.one `A.Shadow]
  leanOptions := #[⟨`weak.lib, "B"⟩]
  moreLeanArgs := #["--tstack=1000"]

lean_lib C where
  precompileModules := true
