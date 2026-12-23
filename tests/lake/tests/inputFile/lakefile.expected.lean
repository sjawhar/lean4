import Lake

open System Lake DSL

package test

@[default_target] lean_exe test where needs := #[`@/foo, `@/barz]

lean_exe untraced where needs := #[`@/barz]

input_file foo where
  path := "inputs/foo.txt"
  text := true

input_dir barz where
  path := "inputs/barz"
  text := true
  filter := .fileName (.startsWith "b")
