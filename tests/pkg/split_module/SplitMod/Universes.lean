module

/-! Deferred theorem and proposition-valued definition headers must name universe parameters in the
same order as unsplit elaboration, before adding section binders. Non-proposition definitions and
partial definitions (whose kernel kind is opaque) keep their ordinary generalization path. -/

namespace SplitMod.Universes

universe u v

@[expose] public def Holds {β : Type u} {α : Type v} (_b : β) (_a : α) : Prop := True

@[expose] public def Carrier {β : Type u} {α : Type v} (_b : β) (_a : α) : Type (max u v) := β × α

public section
section
variable {K : Type _} {V : Type _}

theorem pairHolds (k : K) (v : V) : Holds v k

def pairProof (k : K) (v : V) : Holds v k

def pairValue (k : K) (v : V) : Carrier v k

partial def pairPartial (k : K) (v : V) (h : Holds v k) (n : Nat) : Nat

end
end
end SplitMod.Universes
