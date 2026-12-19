module
import Lake

/-! # A chain of plain imports after a split module

`Chain.S` is split, `Chain.A` plainly imports it and `Chain.B` plainly imports `Chain.A`. `Chain.A`
postpones its code generation, so its `.olean` is complete after its elaboration, and `leanir`
generates its code later, from the IR of `Chain.S`, which exists only after the private file of
`Chain.S`. The private file waits, for up to 60 s, for the marker `SPLIT_MARKER` that `Chain.B`
writes while it elaborates: the build succeeds only if `Chain.B` elaborates before `leanir` runs
for `Chain.A`.
-/
open Lake DSL

package test

lean_lib Chain where
  globs := #[.submodules `Chain]
