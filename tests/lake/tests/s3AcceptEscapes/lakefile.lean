import Lake
open Lake DSL

package esc

lean_lib Esc where
  leanOptions := #[⟨`usage.strict, true⟩]
  globs := #[.submodules `Esc]

lean_lib NS where
  globs := #[.submodules `NS]
