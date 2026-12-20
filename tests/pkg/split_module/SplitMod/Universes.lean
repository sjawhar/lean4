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

namespace Boundary
universe u_1 u_2 u_3 u_4 u_5 u_6 u_7 u_8

-- Fresh names cross the lexicographic u_9/u_10 boundary; their generated order must survive.
public theorem orderWitness (α : Type _) (β : Type _) : True

end Boundary
end SplitMod.Universes
