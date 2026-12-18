module

/-! A private deferred declaration, proved by `sorry` in the private file, used by the body of a
public theorem of the public file. -/

theorem privSorry : 2 = 2

public theorem usesPriv : 2 = 2 := privSorry
