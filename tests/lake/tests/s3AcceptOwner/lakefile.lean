import Lake
open Lake DSL

package owner

lean_lib StrictLib where
  leanOptions := #[⟨`usage.strict, true⟩]

lean_lib Loose

lean_lib Toggle where
  leanOptions := if (get_config? strict).isSome then #[⟨`usage.strict, true⟩] else #[]
