module

/-! Unsplit twin of PrivBase. Its proof is available while PrivMid computes stored axioms, so the
ordinary intermediary can store the full classical dependency list for its private theorem. -/

@[expose] public section
namespace SplitMod.PrivBase

theorem baseFact (n : Nat) : n + 0 = n := by
  have := Classical.em (n = n)
  omega

end SplitMod.PrivBase
end
