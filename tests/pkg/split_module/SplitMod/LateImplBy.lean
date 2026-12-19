module

/-! A split module whose `implTarget` is compiled during elaboration, where a `#guard` evaluates it,
before a later `attribute [implemented_by]` redirects it to `implOther`, which returns another value.
Without the split, `implTarget` is compiled once, at its declaration, and keeps that code, which the
elaboration ran; the final code must have it (`SplitMod.LateIR`). -/

@[expose] public section

def implOther (n : Nat) : Nat := n + 2

def implTarget (n : Nat) : Nat := n + 1

#guard implTarget 1 = 2

attribute [implemented_by implOther] implTarget

theorem lateImplBy_split : True

end
