module

import SplitMod.Partial

/-! A plain module importer calls the declared partial definition, without naming its compiler-only
unsafe-rec auxiliary. Native linking and execution must work through the split module's IR. -/

public def main : IO Unit :=
  IO.println (steps 6)
