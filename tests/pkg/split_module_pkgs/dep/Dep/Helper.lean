module

/-! A split module of package `dep` whose small public wrappers are deferred: the private file defines
the helpers they call, one with a mangled native symbol (`helperD`), one with an `@[export]` name
(`helperE`) and one `@[extern]` (`log2D`), and supplies the wrappers. An `import all` importer
inlines the wrappers and calls the helpers (`Client.UseAll`); other importers see only the wrappers'
signatures, as without the split (`Client.Use`). `wrapI` is `@[inline]`: the compiler exports the body
that the private file supplies, so a plain importer inlines it and calls `helperE` and `log2D`
(`Client.Inl`). `pickD`, `@[inline]` as well, matches on a private inductive type of the private file, so
an importer that inlines it needs that type (`Client.Inl`). -/

public section

def wrapD (n : Nat) : Nat

def wrapE (n : Nat) : Nat

def wrapL (n : Nat) : Nat

@[inline] def wrapI (n : Nat) : Nat

@[inline] def pickD (n : Nat) : Nat

end
