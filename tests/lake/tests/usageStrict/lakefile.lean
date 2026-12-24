import Lake
open Lake DSL

package strict where
  leanOptions := #[⟨`usage.strict, true⟩]

@[default_target]
lean_lib Strict
