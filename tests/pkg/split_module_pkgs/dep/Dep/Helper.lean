module

/-! A split module of package `dep` with small public functions, which expose no body, calling
non-public helpers: one with a mangled native symbol (`helperD`), one with an `@[export]` name
(`helperE`) and one `@[extern]` (`log2D`). `leanir` generates its code, and its `.ir` holds the
module's private compiler data, which a `meta import` of it loads (`Client.Use`). -/

public section

@[noinline] private def helperD (n : Nat) : Nat := n * 3 + 1

@[noinline, export dep_helper_e] private def helperE (n : Nat) : Nat := n + 2

@[extern "lean_nat_log2"] private opaque log2D : Nat → Nat

def wrapD (n : Nat) : Nat := helperD n

def wrapE (n : Nat) : Nat := helperE n

def wrapL (n : Nat) : Nat := log2D n

theorem dep_split : True

end
