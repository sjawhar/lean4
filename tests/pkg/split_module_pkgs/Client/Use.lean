module

public meta import Dep.Helper

/-! A split module of package `client` whose `meta` code, compiled during elaboration against the
`.ir` of `Dep.Helper` (package `dep`), inlines `wrapD`, `wrapE` and `wrapL` and so calls `dep`'s
non-public helpers, which the `.ir.sig` that `leanir` compiles against lacks. `leanir` emits that
code, so its C file must name `helperD` with `dep`'s package prefix, `helperE` by its `@[export]`
name and `log2D` by its `@[extern]` name, as linking the executable `client` checks. -/

public section

meta def useM (n : Nat) : Nat := wrapL (wrapE (wrapD n))

theorem client_split : True

end
