module

import L.M

/-! Executable root whose link keys reach an extern library. -/

public section

def main : IO Unit := IO.println s!"natives {m}"
