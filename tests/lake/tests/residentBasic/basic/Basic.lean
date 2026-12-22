module

public import Basic.A
public import Basic.W

/-! The library root of `residentBasic`'s package: imports every module, so `lake build` builds them all. -/

public section

def top : Nat := a + w
