module

/-! The value of a deferred theorem may use a public-file theorem that uses its placeholder. -/

public theorem cycA : False

public theorem cycC : False := cycA
