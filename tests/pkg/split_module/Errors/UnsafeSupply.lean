module

/-! A deferred `def` that the private file supplies with an `unsafe def`. -/

public def unsafeD : False

public theorem usesUnsafeD : False := unsafeD
