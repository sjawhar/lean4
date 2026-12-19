module

public import Chain.S

/-! An ordinary module after the split module: it postpones its code generation, which `leanir`
runs after the private file of `Chain.S`. -/

public def aValue : Nat := sValue + 1
