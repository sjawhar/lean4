module

import Pre.A

/-! LINUX-2856: a module of another library that loads a precompiled library's shared library. -/

public section

def usesPreValue : Nat := PreA.value + 1
