module

/-! Supplies the declarations whose universe-sensitive public headers are compared with the unsplit
module in split_module_unsplit. -/

namespace SplitMod.Universes
section
variable {K : Type _} {V : Type _}

theorem pairHolds (k : K) (v : V) := trivial

def pairProof (k : K) (v : V) := trivial

def pairValue (k : K) (v : V) : Carrier v k := (v, k)

partial def pairPartial (k : K) (v : V) (h : Holds v k) (n : Nat) : Nat :=
  if n == 0 then 0 else pairPartial k v h (n - 1)

end

namespace Boundary

theorem orderWitness := by
  intros
  trivial

end Boundary
end SplitMod.Universes
