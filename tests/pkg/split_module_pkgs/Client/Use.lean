module

public import Dep.Helper
public meta import Dep.Helper

/-! A split module of package `client` whose code, compiled during elaboration while the `meta import`
of `Dep.Helper` (package `dep`) loads that module's `.ir`, inlines `wrapD`, `wrapE` and `wrapL` and so
calls `dep`'s non-public helpers. `leanir` emits that code, so its C file must name `helperD` with
`dep`'s package prefix, `helperE` by its `@[export]` name and `log2D` by its `@[extern]` name. The
executable `client` runs `useM`. -/

public section

def useM (n : Nat) : Nat := wrapL (wrapE (wrapD n))

theorem client_split : True

end
