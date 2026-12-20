module

import all Dep.Helper

/-! A split module of package `client` that `import all`s `Dep.Helper` and so sees its private code, as
without the split: `useAll` inlines the wrappers and calls `dep`'s private helpers, which its C file
must name as `dep`'s C file defines them: `helperD` with `dep`'s package prefix, `helperE` by its
`@[export]` name and `log2D` by its `@[extern]` name, all three declared in `Dep.Helper`'s private
file. -/

public section

def useAll (n : Nat) : Nat := wrapL (wrapE (wrapD n))

theorem clientAll_split : True

end
