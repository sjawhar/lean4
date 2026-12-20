module

import all SplitMod.Reach

/-! An `import all` importer of the split module `SplitMod.Reach` that calls `rg` and the private
`rp`, whose code `leanir` generated. -/

public def useAll (n : Nat) : Nat := rg n + rp n
