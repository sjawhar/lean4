module

import Pre.A

/-! LINUX-2856: precompiled modules must recreate a removed module dynlib. -/

public section

def preValue : Nat := PreA.value
