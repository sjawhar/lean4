module

public import Dep.Helper

/-! A plain importer of the split module `Dep.Helper` (package `dep`) that inlines `wrapI`, declared
`@[inline]` in `Dep.Helper`'s public file and supplied by its private file, and so calls the private
file's `@[export]` helper `helperE` and `@[extern]` helper `log2D`, which its C file must name as `dep`'s C
file defines them, as without the split. It also inlines `pickD`, which matches on a private inductive
type of `Dep.Helper`'s private file that it must therefore see. -/

public def useInl (n : Nat) : Nat := wrapI n

public def usePick (n : Nat) : Nat := pickD n + 10
