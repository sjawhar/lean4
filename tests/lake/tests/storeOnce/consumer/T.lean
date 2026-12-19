module

public import T.A

/-! The importer whose dynlib fetch requests T.A's dynlib in LINUX-3839. -/

public def storeOnceTop : Nat := storeOnceBase + 1
