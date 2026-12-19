module

public import Dep.Helper
public meta import Dep.Helper

/-! A split module of package `client` whose code calls `dep`'s wrappers, whose bodies `Dep.Helper` does
not expose. As without the split, it calls the wrappers and not `dep`'s private helpers, also while
the `meta import` loads the `.ir` of `Dep.Helper`. -/

public section

def useM (n : Nat) : Nat := wrapL (wrapE (wrapD n))

theorem client_split : True

end
