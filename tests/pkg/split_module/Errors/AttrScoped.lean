module

/-! The private file adds the public theorem `ScopedNs.scopedThm` to the simp set of the namespace
`ScopedNs` (a scoped attribute), which importers that open `ScopedNs` would have without the split. -/

public theorem ScopedNs.scopedThm (n : Nat) : n + 0 = n := rfl

public theorem attrScoped_split : True
