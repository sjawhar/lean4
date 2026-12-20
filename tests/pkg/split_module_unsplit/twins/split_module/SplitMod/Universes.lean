module

/-! Unsplit twin of SplitMod.Universes. Public universe parameter names, order, and their occurrences
in declaration types must agree with the deferred public headers. -/

namespace SplitMod.Universes

universe u v

@[expose] public def Holds {β : Type u} {α : Type v} (_b : β) (_a : α) : Prop := True

@[expose] public def Carrier {β : Type u} {α : Type v} (_b : β) (_a : α) : Type (max u v) := β × α

public section
section
variable {K : Type _} {V : Type _}

theorem pairHolds (k : K) (v : V) : Holds v k := trivial

def pairProof (k : K) (v : V) : Holds v k := trivial

def pairValue (k : K) (v : V) : Carrier v k := (v, k)

partial def pairPartial (k : K) (v : V) (h : Holds v k) (n : Nat) : Nat :=
  if n == 0 then 0 else pairPartial k v h (n - 1)

end
end

namespace Boundary
universe u_1 u_2 u_3 u_4 u_5 u_6 u_7 u_8

public theorem orderWitness (α : Type _) (β : Type _) : True := by trivial

end Boundary
end SplitMod.Universes
