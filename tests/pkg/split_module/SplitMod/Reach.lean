module

/-! A split module whose public `rg` and private `rp` call the deferred `rf`, so `leanir` generates
their code. An `import all` importer calls both (`SplitMod.ReachAll`), and the `meta` code of a
`meta` importer calls `rg` (`SplitMod.ReachMeta`), as they can when the module is not split. -/

public def rf (n : Nat) : Nat

public def rg (n : Nat) : Nat := rf n + 1

def rp (n : Nat) : Nat := rf n * 2
