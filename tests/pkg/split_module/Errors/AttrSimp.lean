module

/-! The private file adds the public theorem `pubThm` to the simp set, which every importer's simp
set would have without the split. -/

public theorem pubThm (n : Nat) : n + 0 = n := rfl

public theorem attrSimp_split : True
