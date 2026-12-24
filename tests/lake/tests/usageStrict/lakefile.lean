import Lake
open Lake DSL

package strict where
  leanOptions := #[⟨if (get_config? weak).isSome then `weak.usage.strict else `usage.strict, true⟩]

@[default_target]
lean_lib Strict
